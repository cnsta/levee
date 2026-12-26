const Lock = @This();

const std = @import("std");
const assert = std.debug.assert;
const log = std.log;
const mem = std.mem;
const posix = std.posix;
const system = std.posix.system;
const process = std.process;
const fatal = process.fatal;

const wayland = @import("wayland");
const wl = wayland.client.wl;
const ext = wayland.client.ext;
const wp = wayland.client.wp;

const xkb = @import("xkbcommon");

const auth = @import("auth.zig");
const Secret = @import("Secret.zig");
const Output = @import("Output.zig");
const Seat = @import("Seat.zig");
const Font = @import("render/font.zig");
const list = @import("util/list.zig");
const bgimg = @import("background.zig");
const shm_mem = @import("shm.zig");
const Fade = @import("fade.zig").Fade;
const command = @import("command.zig");
const spin = @import("spinner.zig");
const rej = @import("reject.zig");
const clock = @import("clock.zig");
const gfx = @import("render.zig");

pub const Color = enum { init, input, input_alt, verifying, fail };

pub const Options = struct {
    ready_fd: ?posix.fd_t = null,
    fork_on_lock: bool = false,
    ignore_empty_password: bool,
    init_color: u24,
    input_color: u24,
    input_alt_color: u24,
    verifying_color: u24,
    fail_color: u24,
    image_path: ?[]const u8,
    image_mode: bgimg.Mode,
    fade_end_s: u32,
    fade_duration_s: u32,
    on_black: []const []const u8,
    on_wake: []const []const u8,
    clock_time: []const u8,
    clock_date: []const u8,
    clock_color: u24,
};

gpa: mem.Allocator,
username: []const u8,
options: Options,

state: enum {
    initializing,
    locking,
    locked,
    unlocking,
    exiting,
} = .initializing,

color: Color = .init,
caps_lock: bool = false,
secret: Secret,
in_flight: ?auth.Attempt = null,
io: std.Io,
background: ?bgimg.Background = null,
playback: bgimg.Playback = .{},
bg_slot: usize = 0,
bg_pool: ?*wl.ShmPool = null,
bg_buffers: []BgBuffer = &.{},
fade: ?Fade = null,
blanked: bool = false,
spinner: spin.Spinner = .{},
spinner_buffers: [spin.frames.len]?*wl.Buffer = @splat(null),
spinner_count: u32 = 0,
reject: rej.Reject = .{},
reject_buffers: [rej.frame_count]?*wl.Buffer = @splat(null),

clock_timer: ?clock.Timer = null,
clock_buffer: ?*wl.Buffer = null,
clock_width: u31 = 0,
clock_center: i32 = 0,

pollfds: [3]posix.pollfd,

display: *wl.Display,
compositor: ?*wl.Compositor = null,
subcompositor: ?*wl.Subcompositor = null,
shm: ?*wl.Shm = null,
session_lock_manager: ?*ext.SessionLockManagerV1 = null,
session_lock: ?*ext.SessionLockV1 = null,
idle_notifier: ?*ext.IdleNotifierV1 = null,
single_pixel: ?*wp.SinglePixelBufferManagerV1 = null,
viewporter: ?*wp.Viewporter = null,

seats: wl.list.Head(Seat, .link),
outputs: wl.list.Head(Output, .link),

xkb_context: *xkb.Context,

pub fn run(gpa: mem.Allocator, io: std.Io, username: []const u8, options: Options) !void {
    var background_image: ?bgimg.Background = null;
    if (options.image_path) |path| {
        background_image = bgimg.load(gpa, io, path) catch |err| blk: {
            log.warn(
                "failed to load background image '{s}': {s} (using the solid background color instead)",
                .{ path, @errorName(err) },
            );
            break :blk null;
        };
    }

    var lock: Lock = .{
        .gpa = gpa,
        .username = username,
        .options = options,
        .secret = .{},
        .pollfds = undefined,
        .display = wl.Display.connect(null) catch |err| {
            fatal("failed to connect to a wayland compositor: {s}", .{@errorName(err)});
        },
        .seats = undefined,
        .outputs = undefined,
        .xkb_context = xkb.Context.new(.no_flags) orelse fatalOom(),
        .io = io,
        .background = background_image,
    };
    defer lock.deinit();
    lock.secret.protect();

    if (lock.background) |bg| lock.playback = .init(bg, lock.nowMs());

    lock.seats.init();
    lock.outputs.init();

    const poll_wayland = 0;
    const poll_auth = 1;
    const poll_clock = 2;

    lock.pollfds[poll_wayland] = .{ .fd = lock.display.getFd(), .events = posix.POLL.IN, .revents = 0 };
    lock.pollfds[poll_auth] = .{ .fd = -1, .events = 0, .revents = 0 };
    lock.pollfds[poll_clock] = .{ .fd = -1, .events = 0, .revents = 0 };

    const registry = lock.display.getRegistry() catch fatalOom();
    defer registry.destroy();
    registry.setListener(*Lock, registryListener, &lock);

    {
        const errno = lock.display.roundtrip();
        if (errno != .SUCCESS) fatal("initial roundtrip failed: {s}", .{@tagName(errno)});
    }

    if (lock.compositor == null) fatalNotAdvertised(wl.Compositor);
    if (lock.shm == null) fatalNotAdvertised(wl.Shm);
    if (lock.subcompositor == null) fatalNotAdvertised(wl.Subcompositor);
    if (lock.viewporter == null) fatalNotAdvertised(wp.Viewporter);
    if (lock.single_pixel == null) fatalNotAdvertised(wp.SinglePixelBufferManagerV1);
    if (lock.session_lock_manager == null) fatalNotAdvertised(ext.SessionLockManagerV1);

    lock.createBackgroundBuffers();
    lock.startClock();
    if (lock.clock_timer) |t| lock.pollfds[poll_clock] = .{ .fd = t.fd, .events = posix.POLL.IN, .revents = 0 };

    if (lock.idle_notifier == null) {
        log.info("compositor lacks ext-idle-notify-v1, not fading", .{});
    } else {
        lock.fade = .init(options.fade_duration_s, options.fade_end_s, options.on_black.len > 0);
    }

    lock.session_lock = lock.session_lock_manager.?.lock() catch fatalOom();
    lock.session_lock.?.setListener(*Lock, sessionLockListener, &lock);

    lock.session_lock_manager.?.destroy();
    lock.session_lock_manager = null;

    assert(lock.state == .initializing);
    lock.state = .locking;

    {
        var it = list.safeIterator(Output, .link, &lock.outputs);
        while (it.next()) |output| {
            output.createSurface() catch {
                log.err("out of memory creating lock surface, dropping output", .{});
                output.destroy();
            };
        }
    }

    while (lock.state != .exiting) {
        lock.flushWaylandAndPrepareRead();

        lock.pollfds[poll_auth] = if (lock.in_flight) |a|
            .{ .fd = a.fd, .events = posix.POLL.IN, .revents = 0 }
        else
            .{ .fd = -1, .events = 0, .revents = 0 };

        _ = posix.poll(&lock.pollfds, lock.pollTimeoutMs()) catch |err| {
            fatal("poll() failed: {s}", .{@errorName(err)});
        };

        if (lock.pollfds[poll_wayland].revents & posix.POLL.IN != 0) {
            const errno = lock.display.readEvents();
            if (errno != .SUCCESS) fatal("error reading wayland events: {s}", .{@tagName(errno)});
        } else {
            lock.display.cancelRead();
        }

        if (lock.pollfds[poll_clock].revents & posix.POLL.IN != 0) {
            lock.clock_timer.?.acknowledge();
            lock.updateClock();
        }

        if (lock.in_flight != null and lock.pollfds[poll_auth].revents & posix.POLL.IN != 0) {
            const attempt = lock.in_flight.?;
            lock.in_flight = null;
            if (auth.finish(attempt)) {
                lock.state = .unlocking;
            } else {
                lock.rejectPassword();
            }
        }

        if (lock.state == .unlocking and lock.nowMs() >= (lock.spinner.cycleEndMs() orelse 0)) {
            lock.session_lock.?.unlockAndDestroy();
            lock.session_lock = null;
            lock.wake();
            lock.state = .exiting;
            break;
        }

        lock.tickAnimation();
        lock.tickFade();
        lock.tickSpinner();
        lock.tickReject();
        lock.tickRepeat();
    }

    const errno = lock.display.roundtrip();
    if (errno != .SUCCESS) fatal("final roundtrip failed: {s}", .{@tagName(errno)});
}

fn flushWaylandAndPrepareRead(lock: *Lock) void {
    while (!lock.display.prepareRead()) {
        const errno = lock.display.dispatchPending();
        if (errno != .SUCCESS) {
            fatal("failed to dispatch pending wayland events: {s}", .{@tagName(errno)});
        }
    }

    var it = list.safeIterator(Output, .link, &lock.outputs);
    while (it.next()) |output| output.renderRow();

    while (true) {
        const errno = lock.display.flush();
        switch (errno) {
            .SUCCESS => return,
            .PIPE => {
                _ = lock.display.readEvents();
                fatal("connection to wayland server unexpectedly terminated", .{});
            },
            .AGAIN => {
                var wayland_out = [_]posix.pollfd{.{
                    .fd = lock.display.getFd(),
                    .events = posix.POLL.OUT,
                    .revents = 0,
                }};
                _ = posix.poll(&wayland_out, -1) catch |err| {
                    fatal("poll() failed: {s}", .{@errorName(err)});
                };
            },
            else => fatal("failed to flush wayland requests: {s}", .{@tagName(errno)}),
        }
    }
}

fn deinit(lock: *Lock) void {
    if (lock.clock_buffer) |b| b.destroy();
    if (lock.clock_timer) |t| t.deinit();
    for (lock.bg_buffers) |b| b.wl_buffer.destroy();
    if (lock.bg_buffers.len > 0) lock.gpa.free(lock.bg_buffers);
    if (lock.bg_pool) |p| p.destroy();
    if (lock.background) |*bg| bg.deinit(lock.gpa);
    if (lock.compositor) |c| c.destroy();
    if (lock.subcompositor) |s| s.destroy();
    if (lock.shm) |s| s.destroy();
    if (lock.idle_notifier) |n| n.destroy();
    if (lock.single_pixel) |s| s.destroy();
    if (lock.viewporter) |v| v.destroy();
    for (lock.spinner_buffers) |b| if (b) |buffer| buffer.destroy();
    lock.freeRejectBuffers();

    assert(lock.session_lock_manager == null);
    assert(lock.session_lock == null);

    while (lock.seats.first()) |seat| seat.destroy();
    while (lock.outputs.first()) |output| output.destroy();

    lock.display.disconnect();
    lock.xkb_context.unref();

    lock.secret.clear();

    lock.* = undefined;
}

fn registryListener(registry: *wl.Registry, event: wl.Registry.Event, lock: *Lock) void {
    lock.handleRegistryEvent(registry, event) catch |err| switch (err) {
        error.OutOfMemory => log.err("out of memory handling a registry event", .{}),
    };
}

fn handleRegistryEvent(lock: *Lock, registry: *wl.Registry, event: wl.Registry.Event) !void {
    switch (event) {
        .global => |ev| {
            if (mem.orderZ(u8, ev.interface, wl.Compositor.interface.name) == .eq) {
                if (ev.version < 4) fatal("advertised wl_compositor version too old, need >= 4", .{});
                lock.compositor = try registry.bind(ev.name, wl.Compositor, 4);
            } else if (mem.orderZ(u8, ev.interface, wl.Subcompositor.interface.name) == .eq) {
                lock.subcompositor = try registry.bind(ev.name, wl.Subcompositor, 1);
            } else if (mem.orderZ(u8, ev.interface, ext.IdleNotifierV1.interface.name) == .eq) {
                lock.idle_notifier = try registry.bind(ev.name, ext.IdleNotifierV1, 1);
            } else if (mem.orderZ(u8, ev.interface, wp.SinglePixelBufferManagerV1.interface.name) == .eq) {
                lock.single_pixel = try registry.bind(ev.name, wp.SinglePixelBufferManagerV1, 1);
            } else if (mem.orderZ(u8, ev.interface, wp.Viewporter.interface.name) == .eq) {
                lock.viewporter = try registry.bind(ev.name, wp.Viewporter, 1);
            } else if (mem.orderZ(u8, ev.interface, wl.Shm.interface.name) == .eq) {
                lock.shm = try registry.bind(ev.name, wl.Shm, 1);
            } else if (mem.orderZ(u8, ev.interface, ext.SessionLockManagerV1.interface.name) == .eq) {
                lock.session_lock_manager = try registry.bind(ev.name, ext.SessionLockManagerV1, 1);
            } else if (mem.orderZ(u8, ev.interface, wl.Output.interface.name) == .eq) {
                if (ev.version < 4) fatal("advertised wl_output version too old, need >= 4", .{});
                const wl_output = try registry.bind(ev.name, wl.Output, 4);
                errdefer wl_output.release();

                const output = try lock.gpa.create(Output);
                errdefer lock.gpa.destroy(output);

                output.* = .{ .lock = lock, .name = ev.name, .wl_output = wl_output, .link = undefined };
                lock.outputs.prepend(output);

                switch (lock.state) {
                    .initializing, .exiting => {},
                    .locking, .locked, .unlocking => try output.createSurface(),
                }
            } else if (mem.orderZ(u8, ev.interface, wl.Seat.interface.name) == .eq) {
                if (ev.version < 5) fatal("advertised wl_seat version too old, need >= 5", .{});
                const wl_seat = try registry.bind(ev.name, wl.Seat, 5);
                errdefer wl_seat.release();
                try Seat.create(lock, ev.name, wl_seat);
            }
        },
        .global_remove => |ev| {
            var out_it = list.safeIterator(Output, .link, &lock.outputs);
            while (out_it.next()) |output| {
                if (output.name == ev.name) {
                    output.destroy();
                    break;
                }
            }
            var seat_it = list.safeIterator(Seat, .link, &lock.seats);
            while (seat_it.next()) |seat| {
                if (seat.name == ev.name) {
                    seat.destroy();
                    lock.updateIdle();
                    break;
                }
            }
        },
    }
}

fn sessionLockListener(_: *ext.SessionLockV1, event: ext.SessionLockV1.Event, lock: *Lock) void {
    switch (event) {
        .locked => {
            assert(lock.state == .locking);
            lock.state = .locked;
            if (lock.options.ready_fd) |fd| {
                const newline: [1]u8 = .{'\n'};
                if (system.write(fd, &newline, 1) < 0) {
                    log.err("failed to send readiness notification on -ready-fd", .{});
                }
                _ = system.close(fd);
                lock.options.ready_fd = null;
            }
            if (lock.options.fork_on_lock) {
                forkToBackground();
                lock.secret.protect();
            }
            var it = lock.seats.iterator(.forward);
            while (it.next()) |seat| seat.watchIdle();
        },
        .finished => {
            switch (lock.state) {
                .initializing => unreachable,
                .locking => {
                    log.err("the compositor denied our session lock request " ++
                        "(is another ext-session-lock client already running?)", .{});
                    process.exit(1);
                },
                .locked, .unlocking => {
                    log.info("the compositor unlocked the session, exiting", .{});
                    lock.wake();
                    process.exit(0);
                },
                .exiting => {},
            }
        },
    }
}

pub fn submitPassword(lock: *Lock) void {
    assert(lock.state == .locked);
    if (lock.in_flight != null) return;

    if (lock.options.ignore_empty_password and lock.secret.isEmpty()) {
        log.info("ignoring submission of empty password", .{});
        return;
    }

    const stars = spin.starCount(lock.secret.slice());
    lock.in_flight = auth.begin(lock.username, lock.secret.slice()) catch |err| {
        log.err("failed to start authentication attempt: {s}", .{@errorName(err)});
        lock.prepareSpinner(stars);
        lock.rejectPassword();
        lock.secret.clear();
        return;
    };
    lock.prepareSpinner(stars);
    lock.setColor(.verifying);
    lock.secret.clear();
}

pub fn rgb(lock: *const Lock, color: Color) u24 {
    return switch (color) {
        .init => lock.options.init_color,
        .input => lock.options.input_color,
        .input_alt => lock.options.input_alt_color,
        .verifying => lock.options.verifying_color,
        .fail => lock.options.fail_color,
    };
}

pub fn setColor(lock: *Lock, color: Color) void {
    if (lock.color == color) return;
    lock.color = color;
    if (color == .verifying) lock.spinner.start(lock.nowMs()) else lock.spinner.stop();
    if (color == .fail and lock.reject_buffers[0] != null) lock.reject.start(lock.nowMs()) else lock.reject.stop();
    lock.redrawAll();
    if (color != .fail) lock.freeRejectBuffers();
}

fn rejectPassword(lock: *Lock) void {
    log.info("authentication failed", .{});
    const start = lock.spinner.frame(lock.nowMs()) orelse 0;
    lock.freeRejectBuffers();
    if (lock.spinner_count > 0) {
        lock.createRejectBuffers(lock.spinner_count, start) catch |err| {
            log.err("failed to create the reject animation: {s} (not showing it)", .{@errorName(err)});
            lock.freeRejectBuffers();
        };
    }
    lock.setColor(.fail);
}

fn tickReject(lock: *Lock) void {
    const now = lock.nowMs();
    if (lock.reject.done(now)) {
        lock.setColor(.init);
        return;
    }
    const frame = lock.reject.frame(now) orelse return;
    var it = list.safeIterator(Output, .link, &lock.outputs);
    while (it.next()) |output| output.setMark(lock, .{ .reject = frame });
}

fn freeRejectBuffers(lock: *Lock) void {
    for (&lock.reject_buffers) |*b| {
        if (b.*) |buffer| buffer.destroy();
        b.* = null;
    }
}

pub fn mark(lock: *const Lock, now: i64) ?Output.Mark {
    if (lock.spinner.frame(now)) |f| return .{ .spin = f };
    if (lock.reject.frame(now)) |k| return .{ .reject = k };
    return null;
}

pub fn markBuffer(lock: *const Lock, m: Output.Mark) ?*wl.Buffer {
    return switch (m) {
        .spin => |f| lock.spinner_buffers[f],
        .reject => |k| lock.reject_buffers[k],
    };
}

pub fn setCapsLock(lock: *Lock, active: bool) void {
    if (lock.caps_lock == active) return;
    lock.caps_lock = active;
    lock.redrawAll();
}

pub fn redrawAll(lock: *Lock) void {
    const mark_now = lock.mark(lock.nowMs());
    var it = list.safeIterator(Output, .link, &lock.outputs);
    while (it.next()) |output| {
        output.row_dirty = true;
        output.placeSpinner(true);
        output.setMark(lock, mark_now);
    }
}

pub fn nowMs(lock: *const Lock) i64 {
    return std.Io.Clock.now(.awake, lock.io).toMilliseconds();
}

fn pollTimeoutMs(lock: *Lock) i32 {
    const now = lock.nowMs();
    const timeouts = [_]?i32{
        lock.animationTimeoutMs(now),
        if (lock.fade) |f| f.timeoutMs(now) else null,
        lock.spinner.timeoutMs(now),
        lock.reject.timeoutMs(now),
    };
    var min: ?i32 = null;
    for (timeouts) |t| {
        if (t) |ms| min = @min(min orelse ms, ms);
    }
    var it = lock.seats.iterator(.forward);
    while (it.next()) |seat| {
        if (seat.repeat.timeoutMs(now)) |ms| min = @min(min orelse ms, ms);
    }
    return min orelse -1;
}

fn tickRepeat(lock: *Lock) void {
    const now = lock.nowMs();
    var it = list.safeIterator(Seat, .link, &lock.seats);
    while (it.next()) |seat| seat.tickRepeat(now);
}

fn animationTimeoutMs(lock: *Lock, now: i64) ?i32 {
    if (lock.background == null) return null;
    if (lock.isBlack(now)) return null;

    var ready = false;
    var it = list.safeIterator(Output, .link, &lock.outputs);
    while (it.next()) |output| {
        if (output.canAnimate()) ready = true;
    }
    if (!ready) return null;

    return lock.playback.timeoutMs(now);
}

fn tickAnimation(lock: *Lock) void {
    const bg = lock.background orelse return;
    const now = lock.nowMs();
    if (lock.isBlack(now)) return;
    if (!lock.playback.advance(bg, now)) return;
    switch (bg.source) {
        .frames => lock.bg_slot = lock.playback.index,
        .video => {
            // Every slot still held by the compositor: drop this frame.
            const slot = lock.freeVideoSlot() orelse return;
            bg.decodeInto(lock.playback.index, slot) catch |err| {
                log.warn("background playback stopped: {s}", .{@errorName(err)});
                lock.playback.finished = true;
                return;
            };
            lock.bg_slot = slot;
        },
    }

    var it = list.safeIterator(Output, .link, &lock.outputs);
    while (it.next()) |output| output.showBackground();
}

const BgBuffer = struct {
    wl_buffer: *wl.Buffer,
    busy: bool = false,

    fn listener(_: *wl.Buffer, event: wl.Buffer.Event, b: *BgBuffer) void {
        switch (event) {
            .release => b.busy = false,
        }
    }
};

fn createBackgroundBuffers(lock: *Lock) void {
    const bg = lock.background orelse return;
    if (lock.options.image_mode == .tile) return;
    lock.createBackgroundBuffersOrFail(bg) catch |err| {
        log.warn("failed to share the background with the compositor: {s} (using the solid background color instead)", .{@errorName(err)});
        for (lock.bg_buffers) |b| b.wl_buffer.destroy();
        if (lock.bg_buffers.len > 0) lock.gpa.free(lock.bg_buffers);
        lock.bg_buffers = &.{};
        if (lock.bg_pool) |p| p.destroy();
        lock.bg_pool = null;
        lock.background.?.deinit(lock.gpa);
        lock.background = null;
    };
}

fn createBackgroundBuffersOrFail(lock: *Lock, bg: bgimg.Background) !void {
    lock.bg_pool = try lock.shm.?.createPool(bg.mapping.fd, @intCast(bg.mapping.bytes.len));
    const buffers = try lock.gpa.alloc(BgBuffer, bg.slots.len);
    var made: usize = 0;
    errdefer {
        for (buffers[0..made]) |b| b.wl_buffer.destroy();
        lock.gpa.free(buffers);
    }
    for (bg.slots, buffers, 0..) |slot, *b, i| {
        b.* = .{ .wl_buffer = try lock.bg_pool.?.createBuffer(
            @intCast(bg.slotOffset(i)),
            @intCast(slot.width),
            @intCast(slot.height),
            @intCast(slot.width * 4),
            if (slot.@"opaque") .xrgb8888 else .argb8888,
        ) };
        made += 1;
    }
    // Only now: the listeners point into the final slice.
    for (buffers) |*b| b.wl_buffer.setListener(*BgBuffer, BgBuffer.listener, b);
    lock.bg_buffers = buffers;
}

/// The buffer of the current slot, now held by the compositor until its
/// release (one release for all the surfaces it is attached to).
pub fn bgBuffer(lock: *Lock) ?*wl.Buffer {
    if (lock.bg_slot >= lock.bg_buffers.len) return null;
    const b = &lock.bg_buffers[lock.bg_slot];
    b.busy = true;
    return b.wl_buffer;
}

fn freeVideoSlot(lock: *const Lock) ?usize {
    for (lock.bg_buffers, 0..) |b, i| {
        if (i != lock.bg_slot and !b.busy) return i;
    }
    // `.tile` has no shared buffers: any other slot (the outputs copy it).
    if (lock.bg_buffers.len == 0) return (lock.bg_slot + 1) % bgimg.video_slots;
    return null;
}

fn tickSpinner(lock: *Lock) void {
    const frame = lock.spinner.frame(lock.nowMs()) orelse return;
    var it = list.safeIterator(Output, .link, &lock.outputs);
    while (it.next()) |output| output.setMark(lock, .{ .spin = frame });
}

fn prepareSpinner(lock: *Lock, count: u32) void {
    if (lock.spinner_count == count) return;

    for (&lock.spinner_buffers) |*b| {
        if (b.*) |buffer| buffer.destroy();
        b.* = null;
    }
    lock.spinner_count = 0;

    lock.createSpinnerBuffers(count) catch |err| {
        log.err("failed to create the spinner buffers: {s} (not showing it)", .{@errorName(err)});
        return;
    };
    lock.spinner_count = count;
}

fn createSpinnerBuffers(lock: *Lock, count: u32) !void {
    const tiles = try lock.gpa.create([spin.frames.len][spin.tile_pixels]u32);
    defer lock.gpa.destroy(tiles);
    spin.renderTiles(tiles, lock.options.verifying_color);
    try lock.createStrips(&lock.spinner_buffers, count, struct {
        tiles: *const [spin.frames.len][spin.tile_pixels]u32,
        fn render(r: @This(), strip: []u32, n: u32, k: usize) void {
            spin.renderStrip(strip, n, @intCast(k), r.tiles);
        }
    }{ .tiles = tiles });
}

fn createRejectBuffers(lock: *Lock, count: u32, start: spin.Frame) !void {
    const coverage = try lock.gpa.create(rej.Coverage);
    defer lock.gpa.destroy(coverage);
    rej.renderCoverage(coverage);
    try lock.createStrips(&lock.reject_buffers, count, struct {
        coverage: *const rej.Coverage,
        start: spin.Frame,
        verifying: u24,
        fail: u24,
        fn render(r: @This(), strip: []u32, n: u32, k: usize) void {
            rej.renderStrip(strip, n, k, r.start, r.verifying, r.fail, r.coverage);
        }
    }{
        .coverage = coverage,
        .start = start,
        .verifying = lock.options.verifying_color,
        .fail = lock.options.fail_color,
    });
}

fn createStrips(lock: *Lock, buffers: []?*wl.Buffer, count: u32, renderer: anytype) !void {
    const strip_pixels = spin.stripWidth(count) * spin.cell;

    var mapping = try shm_mem.Mapping.create("levee-strips", strip_pixels * 4 * buffers.len);
    defer mapping.deinit();
    const pixels = mapping.words();
    for (0..buffers.len) |k| renderer.render(pixels[k * strip_pixels ..][0..strip_pixels], count, k);

    const pool = try lock.shm.?.createPool(mapping.fd, @intCast(mapping.bytes.len));
    defer pool.destroy();
    for (buffers, 0..) |*b, i| {
        const offset = i * strip_pixels * 4;
        const width: i32 = @intCast(spin.stripWidth(count));
        b.* = try pool.createBuffer(@intCast(offset), width, spin.cell, width * 4, .argb8888);
    }
}

fn isBlack(lock: *const Lock, now: i64) bool {
    const fade = lock.fade orelse return false;
    return fade.alpha(now) >= 1;
}

pub fn updateIdle(lock: *Lock) void {
    const fade = if (lock.fade) |*f| f else return;

    var watched = false;
    var all_idle = true;
    var it = lock.seats.iterator(.forward);
    while (it.next()) |seat| {
        if (seat.idle_notification == null) continue;
        watched = true;
        if (!seat.idle) all_idle = false;
    }

    if (watched and all_idle) {
        if (fade.start_ms == null) fade.start_ms = lock.nowMs();
    } else if (fade.start_ms != null) {
        fade.start_ms = null;
        lock.wake();
        lock.tickFade();
    }
}

fn tickFade(lock: *Lock) void {
    const fade = lock.fade orelse return;
    const alpha = fade.alpha(lock.nowMs());

    var it = list.safeIterator(Output, .link, &lock.outputs);
    while (it.next()) |output| output.setFade(lock, alpha);

    if (alpha >= 1 and !lock.blanked and lock.options.on_black.len > 0) {
        lock.blanked = true;
        command.run(lock.gpa, lock.options.on_black);
    }
}

fn wake(lock: *Lock) void {
    if (!lock.blanked) return;
    lock.blanked = false;
    command.run(lock.gpa, lock.options.on_wake);
}

const clock_time_size = 160;
const clock_date_size = 48;
const clock_gap = 32;

fn startClock(lock: *Lock) void {
    if (lock.options.clock_time.len == 0 and lock.options.clock_date.len == 0) return;
    clock.init();
    lock.clock_timer = clock.Timer.init() catch |err| {
        log.err("failed to create the clock timer: {s} (not showing the clock)", .{@errorName(err)});
        return;
    };
    lock.updateClock();
}

fn updateClock(lock: *Lock) void {
    const timer = lock.clock_timer orelse return;
    const t = clock.now();
    var time_buf: [128]u8 = undefined;
    var date_buf: [128]u8 = undefined;
    const time = clock.format(&time_buf, lock.options.clock_time, t);
    const date = clock.format(&date_buf, lock.options.clock_date, t);

    const old = lock.clock_buffer;
    lock.clock_buffer = null;
    lock.renderClock(time, date) catch |err| log.err("failed to draw the clock: {s}", .{@errorName(err)});
    var it = list.safeIterator(Output, .link, &lock.outputs);
    while (it.next()) |output| output.showClock();
    if (old) |b| b.destroy();

    timer.arm(clock.nextBoundary(t, clock.perSecond(lock.options.clock_time) or clock.perSecond(lock.options.clock_date)));
}

fn renderClock(lock: *Lock, time: []const u8, date: []const u8) !void {
    const time_w = gfx.textWidth(time, clock_time_size);
    const date_w = gfx.textWidth(date, clock_date_size);
    const date_y: u16 = if (time.len > 0) Font.baseline(clock_time_size) + clock_gap else 0;
    const width: u31 = @intCast(@max(1, time_w, date_w));
    const height: u31 = if (date.len > 0) date_y + Font.lineHeight(clock_date_size) else Font.lineHeight(clock_time_size);
    const top = Font.capTop(if (time.len > 0) clock_time_size else clock_date_size);
    const bottom = if (date.len > 0) date_y + Font.baseline(clock_date_size) else Font.baseline(clock_time_size);

    var mapping = try shm_mem.Mapping.create("levee-clock", @as(usize, width) * height * 4);
    defer mapping.deinit();
    const canvas: gfx.Canvas = .{ .pixels = mapping.words(), .width = width, .height = height };
    canvas.clear();
    const color = lock.options.clock_color;
    canvas.drawText(@divTrunc(width - time_w, 2), 0, time, color, clock_time_size);
    canvas.drawText(@divTrunc(width - date_w, 2), date_y, date, color, clock_date_size);

    const pool = try lock.shm.?.createPool(mapping.fd, @intCast(mapping.bytes.len));
    defer pool.destroy();
    lock.clock_buffer = try pool.createBuffer(0, width, height, @as(i32, width) * 4, .argb8888);
    lock.clock_width = width;
    lock.clock_center = (top + bottom) / 2;
}

fn fatalOom() noreturn {
    fatal("out of memory during initialization", .{});
}

fn fatalNotAdvertised(comptime Global: type) noreturn {
    fatal("{s} not advertised by the compositor", .{Global.interface.name});
}

fn forkToBackground() void {
    const rc = system.fork();
    switch (posix.errno(rc)) {
        .SUCCESS => {},
        else => |err| fatal("fork() failed: E{s}", .{@tagName(err)}),
    }
    if (rc != 0) process.exit(0);

    // can't fail: the child of a fork() is never a process group leader.
    _ = system.setsid();
    // don't keep some other filesystem busy, not worth aborting the lock over.
    switch (posix.errno(system.chdir("/"))) {
        .SUCCESS => {},
        else => |err| log.warn("failed to change working directory to / after fork: E{s}", .{@tagName(err)}),
    }
}
