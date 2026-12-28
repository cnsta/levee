const Output = @This();

const std = @import("std");
const log = std.log.scoped(.output);
const math = std.math;

const wayland = @import("wayland");
const wl = wayland.client.wl;
const ext = wayland.client.ext;
const wp = wayland.client.wp;

const Lock = @import("Lock.zig");
const gfx = @import("render.zig");
const Font = @import("render/font.zig");
const background = @import("background.zig");
const shm = @import("shm.zig");
const spinner = @import("spinner.zig");

// The lock surface is a solid single-pixel buffer scaled to the output.
// The rest are desync subsurfaces stacked in creation order:
//   background  shared wl_shm frame scaled by the compositor (wp_viewporter)
//   row         caps label + asterisks: the only CPU-drawn part per keystroke
//   clock       one buffer shared by every output, redrawn once a minute
//   spinner     prerendered spinner/reject strips
//   fade        single-pixel black, alpha = fade

lock: *Lock,
name: u32,
wl_output: *wl.Output,
surface: ?*wl.Surface = null,
lock_surface: ?*ext.SessionLockSurfaceV1 = null,
viewport: ?*wp.Viewport = null,

bg: ?Child = null,
bg_viewport: ?*wp.Viewport = null,
bg_tiles: ?*ShmDoubleBuffer = null,
frame_cb: ?*wl.Callback = null,
stale: bool = false,

row: ?Child = null,
row_buffers: ?*ShmDoubleBuffer = null,
row_dirty: bool = true,

clock: ?Child = null,
clock_pos: ?[2]i32 = null,

spin: ?Child = null,
spin_pos: ?[2]i32 = null,
mark: ?Mark = null,

fade: ?Child = null,
fade_viewport: ?*wp.Viewport = null,
fade_alpha: u32 = 0,

configured: bool = false,
width: u31 = undefined,
height: u31 = undefined,

link: wl.list.Link,

const Child = struct {
    surface: *wl.Surface,
    subsurface: *wl.Subsurface,

    fn destroy(c: Child) void {
        c.subsurface.destroy();
        c.surface.destroy();
    }
};

pub fn createSurface(output: *Output) !void {
    const lock = output.lock;
    const surface = try lock.compositor.?.createSurface();
    output.surface = surface;
    output.viewport = try lock.viewporter.?.getViewport(surface);

    const lock_surface = try lock.session_lock.?.getLockSurface(surface, output.wl_output);
    lock_surface.setListener(*Output, lockSurfaceListener, output);
    output.lock_surface = lock_surface;

    // The picture may still come, and stacking follows creation.
    if (lock.background != null or lock.decoder != null) {
        output.bg = output.createChild(surface) catch null;
        if (output.bg) |c| {
            if (lock.options.image_mode != .tile) output.bg_viewport = lock.viewporter.?.getViewport(c.surface) catch null;
        }
        if (output.bg == null or (lock.options.image_mode != .tile and output.bg_viewport == null)) {
            log.err("out of memory creating the background surface, not showing it on this output", .{});
        }
    }

    output.row = output.createChild(surface) catch blk: {
        log.err("out of memory creating the password surface, not showing it on this output", .{});
        break :blk null;
    };

    if (lock.clock_timer != null) output.clock = output.createChild(surface) catch blk: {
        log.err("out of memory creating the clock surface, not showing it on this output", .{});
        break :blk null;
    };

    output.spin = output.createChild(surface) catch blk: {
        log.err("out of memory creating the spinner surface, not showing it on this output", .{});
        break :blk null;
    };

    if (lock.fade != null) {
        output.fade = output.createChild(surface) catch null;
        if (output.fade) |c| output.fade_viewport = lock.viewporter.?.getViewport(c.surface) catch null;
        if (output.fade_viewport == null) log.err("out of memory creating the fade surface, not fading on this output", .{});
    }
}

/// A desync subsurface that never takes input.
fn createChild(output: *Output, parent: *wl.Surface) !Child {
    const compositor = output.lock.compositor.?;
    const surface = try compositor.createSurface();
    errdefer surface.destroy();

    const region = try compositor.createRegion();
    surface.setInputRegion(region);
    region.destroy();

    const subsurface = try output.lock.subcompositor.?.getSubsurface(surface, parent);
    subsurface.setDesync();
    return .{ .surface = surface, .subsurface = subsurface };
}

pub fn destroy(output: *Output) void {
    output.wl_output.release();
    if (output.frame_cb) |cb| cb.destroy();
    if (output.fade_viewport) |v| v.destroy();
    if (output.fade) |c| c.destroy();
    if (output.spin) |c| c.destroy();
    if (output.clock) |c| c.destroy();
    if (output.row) |c| c.destroy();
    if (output.bg_viewport) |v| v.destroy();
    if (output.bg) |c| c.destroy();
    if (output.viewport) |v| v.destroy();
    if (output.lock_surface) |s| s.destroy();
    if (output.surface) |s| s.destroy();
    if (output.row_buffers) |sb| sb.deinit();
    if (output.bg_tiles) |sb| sb.deinit();

    output.link.remove();
    output.lock.gpa.destroy(output);
}

fn lockSurfaceListener(
    _: *ext.SessionLockSurfaceV1,
    event: ext.SessionLockSurfaceV1.Event,
    output: *Output,
) void {
    switch (event) {
        .configure => |ev| {
            output.configured = true;
            output.width = @intCast(@min(math.maxInt(u31), @max(1, ev.width)));
            output.height = @intCast(@min(math.maxInt(u31), @max(1, ev.height)));
            output.lock_surface.?.ackConfigure(ev.serial);
            output.configureSurfaces();
        },
    }
}

fn configureSurfaces(output: *Output) void {
    const lock = output.lock;
    const surface = output.surface.?;

    const c = lock.options.init_color;
    const solid = lock.single_pixel.?.createU32RgbaBuffer(
        channel32(c, 16),
        channel32(c, 8),
        channel32(c, 0),
        math.maxInt(u32),
    ) catch {
        log.err("out of memory creating the lock surface buffer", .{});
        return;
    };
    // wlroots resolves an attach at commit: destroy the buffer only after it.
    defer solid.destroy();
    surface.attach(solid, 0, 0);
    output.viewport.?.setDestination(output.width, output.height);
    surface.damageBuffer(0, 0, math.maxInt(i32), math.maxInt(i32));

    output.placeBackground();
    output.showBackground();

    output.placeRow() catch |err| log.err("failed to allocate the password row buffers: {s}", .{@errorName(err)});
    output.row_dirty = true;
    output.renderRow();
    output.clock_pos = null;
    output.showClock();
    output.spin_pos = null;
    output.placeSpinner(false);
    output.setMark(lock, lock.mark(lock.nowMs()));

    if (output.fade_alpha != 0) {
        output.fade_viewport.?.setDestination(output.width, output.height);
        output.fade.?.surface.commit();
    }

    surface.commit();
}

fn channel32(c: u24, shift: u5) u32 {
    return @as(u32, @as(u8, @truncate(c >> shift))) * 0x0101_0101;
}

// --- background

fn placeBackground(output: *Output) void {
    const lock = output.lock;
    const bg = lock.background orelse return;
    const child = output.bg orelse return;

    if (lock.options.image_mode == .tile) {
        child.subsurface.setPosition(0, 0);
        if (output.bg_tiles) |sb| {
            if (sb.width == output.width and sb.height == output.height) return;
            sb.deinit();
            output.bg_tiles = null;
        }
        output.bg_tiles = ShmDoubleBuffer.create(lock.gpa, lock.shm.?, output.width, output.height, .argb8888) catch |err| {
            log.err("failed to allocate the tiled background: {s}", .{@errorName(err)});
            return;
        };
        return;
    }

    const viewport = output.bg_viewport orelse return;
    const v = background.viewportFor(lock.options.image_mode, bg.info.width, bg.info.height, output.width, output.height);
    viewport.setSource(.fromDouble(v.src_x), .fromDouble(v.src_y), .fromDouble(v.src_w), .fromDouble(v.src_h));
    viewport.setDestination(v.dst_w, v.dst_h);
    child.subsurface.setPosition(v.dst_x, v.dst_y);
}

/// The first picture came after the lock surface.
pub fn addBackground(output: *Output) void {
    if (!output.configured) return;
    output.placeBackground();
    output.surface.?.commit(); // applies the position
    output.showBackground();
}

/// Attach the background's current frame, or mark this output stale while
/// it still waits for the frame callback of the last one.
pub fn showBackground(output: *Output) void {
    if (!output.configured) return;
    const lock = output.lock;
    const bg = lock.background orelse return;
    const child = output.bg orelse return;
    if (output.frame_cb != null) {
        output.stale = true;
        return;
    }

    const buffer = if (lock.options.image_mode == .tile)
        output.tileBuffer(bg.picture(lock.bg_slot)) orelse return
    else
        lock.bgBuffer() orelse return;

    output.stale = false;
    child.surface.attach(buffer, 0, 0);
    child.surface.damageBuffer(0, 0, math.maxInt(i32), math.maxInt(i32));
    if (bg.isAnimated()) output.requestFrame(child.surface);
    child.surface.commit();
}

fn tileBuffer(output: *Output, image: background.Picture) ?*wl.Buffer {
    const sb = output.bg_tiles orelse return null;
    const buffer = sb.pickFree() orelse {
        output.stale = true;
        return null;
    };
    background.tile(.{ .pixels = buffer.pixels, .width = sb.width, .height = sb.height }, image);
    buffer.busy = true;
    return buffer.wl_buffer;
}

fn requestFrame(output: *Output, surface: *wl.Surface) void {
    const cb = surface.frame() catch {
        log.warn("out of memory requesting a frame callback, animation will pace itself", .{});
        return;
    };
    cb.setListener(*Output, frameListener, output);
    output.frame_cb = cb;
}

fn frameListener(cb: *wl.Callback, event: wl.Callback.Event, output: *Output) void {
    switch (event) {
        .done => {
            cb.destroy();
            output.frame_cb = null;
            if (output.stale) output.showBackground();
        },
    }
}

pub fn canAnimate(output: *const Output) bool {
    return output.configured and output.frame_cb == null;
}

// --- password row

const text_size = 48;
const advance: f32 = Font.advance(text_size);
/// From the top of an asterisk's cell to the middle of its ink. Across, the ink
/// is centered.
const asterisk_center_y: f32 = 18.5;

comptime {
    std.debug.assert(spinner.cell == advance);
}

/// Where the asterisks and the caps label sit: the asterisks are centered just
/// above 60% of the height, the label a gap above them.
const RowLayout = struct {
    /// top of the row subsurface (= top of the caps label), output coords.
    top: i32,
    height: u31,
    /// top of the asterisks, relative to `top`.
    stars_y: i32,
    /// top of the asterisks, output coords.
    stars_y_abs: f32,

    fn of(width: u31, height: u31) RowLayout {
        const h: f32 = @floatFromInt(height);
        const min_dim: f32 = @floatFromInt(@min(width, height));
        const stars = h * 0.6 - 6 - asterisk_center_y;
        const caps = stars - min_dim * 0.05 - Font.baseline(text_size);
        const top: i32 = @intFromFloat(@floor(caps));
        const stars_y: i32 = @as(i32, @intFromFloat(@floor(stars))) - top;
        return .{
            .top = top,
            .height = @intCast(stars_y + Font.lineHeight(text_size)),
            .stars_y = stars_y,
            .stars_y_abs = stars,
        };
    }
};

fn placeRow(output: *Output) !void {
    const child = output.row orelse return;
    const layout = RowLayout.of(output.width, output.height);
    child.subsurface.setPosition(0, layout.top);
    if (output.row_buffers) |sb| {
        if (sb.width == output.width and sb.height == layout.height) return;
        sb.deinit();
        output.row_buffers = null;
    }
    output.row_buffers = try ShmDoubleBuffer.create(output.lock.gpa, output.lock.shm.?, output.width, layout.height, .argb8888);
}

/// Redraw the row if it changed. With both buffers still held by the
/// compositor it stays dirty, and `Lock` retries after the next events.
pub fn renderRow(output: *Output) void {
    if (!output.configured or !output.row_dirty) return;
    const child = output.row orelse return;
    const sb = output.row_buffers orelse return;
    const buffer = sb.pickFree() orelse return;
    output.row_dirty = false;

    const lock = output.lock;
    const layout = RowLayout.of(output.width, output.height);
    const canvas: gfx.Canvas = .{ .pixels = buffer.pixels, .width = sb.width, .height = sb.height };
    canvas.clear();

    const cx: f32 = @as(f32, @floatFromInt(output.width)) / 2.0;

    const dot_count = std.unicode.utf8CountCodepoints(lock.secret.slice()) catch lock.secret.len;
    const start_x = rowStartX(cx, dot_count);
    for (0..dot_count) |i| {
        const x = start_x + advance * @as(f32, @floatFromInt(i));
        if (x > @as(f32, @floatFromInt(output.width))) break;
        canvas.drawGlyph(@intFromFloat(x), layout.stars_y, '*', lock.rgb(lock.color), text_size);
    }

    if (lock.caps_lock) {
        const label = "CAPS LOCK";
        const w = gfx.textWidth(label, text_size);
        canvas.drawText(@as(i32, @intFromFloat(cx)) - @divTrunc(w, 2), 0, label, label_color, text_size);
    }

    buffer.busy = true;
    child.surface.attach(buffer.wl_buffer, 0, 0);
    child.surface.damageBuffer(0, 0, math.maxInt(i32), math.maxInt(i32));
    child.surface.commit();
}

const label_color: gfx.Color = 0x93a1a1;

fn rowStartX(cx: f32, count: usize) f32 {
    return cx - @as(f32, @floatFromInt(count)) * advance / 2.0;
}

// --- clock

/// Show the lock's current clock buffer, its text centered at 30% of the height.
pub fn showClock(output: *Output) void {
    if (!output.configured) return;
    const child = output.clock orelse return;
    const lock = output.lock;
    const pos: [2]i32 = .{
        @divTrunc(@as(i32, output.width) - lock.clock_width, 2),
        @as(i32, @intFromFloat(@as(f32, @floatFromInt(output.height)) * 0.3)) - lock.clock_center,
    };
    if (output.clock_pos == null or output.clock_pos.?[0] != pos[0] or output.clock_pos.?[1] != pos[1]) {
        output.clock_pos = pos;
        child.subsurface.setPosition(pos[0], pos[1]);
        output.surface.?.commit();
    }
    child.surface.attach(lock.clock_buffer, 0, 0);
    child.surface.damageBuffer(0, 0, math.maxInt(i32), math.maxInt(i32));
    child.surface.commit();
}

// --- spinner / reject marks

pub const Mark = union(enum) {
    spin: spinner.Frame,
    reject: u8,
};

/// Keep the spinner strip over the asterisks it replaces (its width follows
/// `spinner_count`). A subsurface position applies on the parent's commit.
pub fn placeSpinner(output: *Output, commit_parent: bool) void {
    if (!output.configured) return;
    const child = output.spin orelse return;
    const layout = RowLayout.of(output.width, output.height);
    const cx: f32 = @as(f32, @floatFromInt(output.width)) / 2.0;
    const pos: [2]i32 = .{
        @intFromFloat(@floor(rowStartX(cx, output.lock.spinner_count))),
        @intFromFloat(@floor(layout.stars_y_abs + asterisk_center_y - spinner.cell / 2)),
    };
    if (output.spin_pos) |old| if (old[0] == pos[0] and old[1] == pos[1]) return;
    output.spin_pos = pos;
    child.subsurface.setPosition(pos[0], pos[1]);
    if (commit_parent) output.surface.?.commit();
}

pub fn setMark(output: *Output, lock: *const Lock, mark: ?Mark) void {
    if (!output.configured) return;
    const child = output.spin orelse return;
    if (std.meta.eql(mark, output.mark)) return;

    var buffer: ?*wl.Buffer = null;
    if (mark) |m| {
        buffer = lock.markBuffer(m) orelse return;
        child.surface.damageBuffer(0, 0, @intCast(spinner.stripWidth(lock.spinner_count)), spinner.cell);
    }
    child.surface.attach(buffer, 0, 0);
    child.surface.commit();
    output.mark = mark;
}

// --- fade

pub fn setFade(output: *Output, lock: *const Lock, alpha: f32) void {
    if (!output.configured) return;
    const child = output.fade orelse return;
    const viewport = output.fade_viewport orelse return;

    const value: u32 = @intFromFloat(@round(@as(f64, math.clamp(alpha, 0, 1)) * math.maxInt(u32)));
    if (value == output.fade_alpha) return;

    var buffer: ?*wl.Buffer = null;
    if (value != 0) {
        buffer = lock.single_pixel.?.createU32RgbaBuffer(0, 0, 0, value) catch {
            log.warn("out of memory stepping the fade", .{});
            return;
        };
        viewport.setDestination(output.width, output.height);
        child.surface.damageBuffer(0, 0, math.maxInt(i32), math.maxInt(i32));
    }
    child.surface.attach(buffer, 0, 0);
    child.surface.commit();
    // only after commit(): wlroots resolves an attach at commit.
    if (buffer) |b| b.destroy();
    output.fade_alpha = value;
}

/// Two wl_shm buffers of one size in one memfd.
const ShmDoubleBuffer = struct {
    gpa: std.mem.Allocator,
    mapping: shm.Mapping,
    pool: *wl.ShmPool,
    buffers: [2]Buffer,
    width: u31,
    height: u31,

    const Buffer = struct {
        wl_buffer: *wl.Buffer,
        pixels: []u32,
        busy: bool = false,
    };

    fn create(gpa: std.mem.Allocator, wl_shm: *wl.Shm, width: u31, height: u31, format: wl.Shm.Format) !*ShmDoubleBuffer {
        const words: usize = @as(usize, width) * height;

        var mapping = try shm.Mapping.create("levee-output", words * 4 * 2);
        errdefer mapping.deinit();

        const pool = try wl_shm.createPool(mapping.fd, @intCast(mapping.bytes.len));
        errdefer pool.destroy();

        const sb = try gpa.create(ShmDoubleBuffer);
        errdefer gpa.destroy(sb);
        sb.* = .{
            .gpa = gpa,
            .mapping = mapping,
            .pool = pool,
            .buffers = undefined,
            .width = width,
            .height = height,
        };

        for (&sb.buffers, 0..) |*b, i| {
            const wl_buffer = try pool.createBuffer(@intCast(words * 4 * i), width, height, @as(i32, width) * 4, format);
            b.* = .{ .wl_buffer = wl_buffer, .pixels = mapping.words()[words * i ..][0..words] };
            wl_buffer.setListener(*Buffer, bufferListener, b);
        }
        return sb;
    }

    fn pickFree(sb: *ShmDoubleBuffer) ?*Buffer {
        for (&sb.buffers) |*b| {
            if (!b.busy) return b;
        }
        return null;
    }

    // Safe while the compositor still holds a buffer: wl_shm lets clients
    // destroy busy buffers and pools (the compositor keeps its own mapping).
    fn deinit(sb: *ShmDoubleBuffer) void {
        for (sb.buffers) |b| b.wl_buffer.destroy();
        sb.pool.destroy();
        sb.mapping.deinit();
        sb.gpa.destroy(sb);
    }

    fn bufferListener(_: *wl.Buffer, event: wl.Buffer.Event, buffer: *Buffer) void {
        switch (event) {
            .release => buffer.busy = false,
        }
    }
};

test "RowLayout: the label sits above the asterisks, all inside the row" {
    for ([_][2]u31{ .{ 1280, 720 }, .{ 3840, 2160 }, .{ 1080, 1920 }, .{ 200, 100 } }) |size| {
        const l = RowLayout.of(size[0], size[1]);
        try std.testing.expect(l.stars_y >= Font.baseline(text_size));
        try std.testing.expectEqual(@as(i32, l.height), l.stars_y + Font.lineHeight(text_size));
        try std.testing.expectEqual(@as(i32, @intFromFloat(@floor(l.stars_y_abs))), l.top + l.stars_y);
    }
}

test "asterisk_center_y is the middle of the asterisk's ink" {
    const glyph: Font.Glyph = .init('*', text_size);
    const middle = @as(f32, @floatFromInt(glyph.top + glyph.bottom)) / 2;
    try std.testing.expectApproxEqAbs(asterisk_center_y, middle, 0.5);
}
