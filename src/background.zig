const std = @import("std");
const mem = std.mem;
const math = std.math;

const zigimg = @import("zigimg");
const gfx = @import("render.zig");
const shm = @import("shm.zig");
const Video = @import("video.zig");
const mp4 = @import("video/mp4.zig");

const log = std.log.scoped(.background);

pub const Mode = enum { fill, fit, stretch, center, tile };

pub const DecodedImage = struct {
    width: u32,
    height: u32,
    pixels: []u32,
    @"opaque": bool = false,
};

pub const Background = struct {
    source: Source,
    loop_count: i32,
    mapping: shm.Mapping,
    slots: []DecodedImage,

    pub const Source = union(enum) {
        frames: Frames,
        video: *Video,
    };

    pub const Frames = struct {
        delays_ms: []u32,
    };

    pub fn deinit(bg: *Background, gpa: mem.Allocator) void {
        switch (bg.source) {
            .frames => |f| gpa.free(f.delays_ms),
            .video => |v| v.destroy(),
        }
        gpa.free(bg.slots);
        bg.mapping.deinit();
        bg.* = undefined;
    }

    pub fn frameCount(bg: Background) usize {
        return switch (bg.source) {
            .frames => |f| f.delays_ms.len,
            .video => |v| v.frameCount(),
        };
    }

    pub fn delayMs(bg: Background, index: usize) u32 {
        return switch (bg.source) {
            .frames => |f| f.delays_ms[index],
            .video => |v| v.delayMs(index),
        };
    }

    pub fn isAnimated(bg: Background) bool {
        return bg.frameCount() > 1;
    }

    pub fn slotOffset(bg: Background, slot: usize) usize {
        return @intFromPtr(bg.slots[slot].pixels.ptr) - @intFromPtr(bg.mapping.bytes.ptr);
    }

    pub fn decodeInto(bg: Background, index: usize, slot: usize) !void {
        try bg.source.video.decode(index, bg.slots[slot]);
    }
};

pub const video_slots = 3;

pub const max_decoded_bytes: usize = 256 * 1024 * 1024;

const min_delay_ms: u32 = 20;
const fallback_delay_ms: u32 = 100;

pub fn clampDelay(seconds: f32) u32 {
    if (!(seconds > 0)) return fallback_delay_ms;
    const ms: u32 = @intFromFloat(@min(@round(seconds * 1000.0), 3_600_000.0));
    return if (ms < min_delay_ms) fallback_delay_ms else ms;
}

pub const Playback = struct {
    index: usize = 0,
    loops_done: u32 = 0,
    due_ms: i64 = 0,
    finished: bool = true,

    pub fn init(bg: Background, now_ms: i64) Playback {
        return .{
            .due_ms = now_ms + bg.delayMs(0),
            .finished = !bg.isAnimated(),
        };
    }

    pub fn timeoutMs(p: Playback, now_ms: i64) ?i32 {
        if (p.finished) return null;
        return @intCast(math.clamp(p.due_ms - now_ms, 0, math.maxInt(i32)));
    }

    pub fn advance(p: *Playback, bg: Background, now_ms: i64) bool {
        if (p.finished or now_ms < p.due_ms) return false;

        var next = p.index + 1;
        if (next == bg.frameCount()) {
            if (bg.loop_count >= 0 and p.loops_done >= bg.loop_count) {
                p.finished = true;
                return false;
            }
            p.loops_done += 1;
            next = 0;
        }

        p.index = next;
        p.due_ms = now_ms + bg.delayMs(next);
        return true;
    }
};

pub const max_file_bytes: usize = 512 * 1024 * 1024;

pub fn load(gpa: mem.Allocator, io: std.Io, path: []const u8) !Background {
    const bytes = try std.Io.Dir.cwd().readFileAlloc(io, path, gpa, .limited(max_file_bytes));
    // the video owns the bytes (it decodes samples from them on demand).
    if (mp4.sniff(bytes)) return loadVideo(gpa, bytes);
    defer gpa.free(bytes);
    return loadImage(gpa, bytes);
}

fn loadVideo(gpa: mem.Allocator, bytes: []const u8) !Background {
    const video = try Video.create(gpa, bytes, true);
    errdefer video.destroy();

    const frame_words = @as(usize, video.width()) * video.height();
    var mapping = try shm.Mapping.create("levee-video", frame_words * 4 * video_slots);
    errdefer mapping.deinit();

    const slots = try gpa.alloc(DecodedImage, video_slots);
    errdefer gpa.free(slots);
    for (slots, 0..) |*slot, i| slot.* = .{
        .width = video.width(),
        .height = video.height(),
        .pixels = mapping.words()[i * frame_words ..][0..frame_words],
        .@"opaque" = true,
    };
    try video.decode(0, slots[0]);

    return .{ .source = .{ .video = video }, .loop_count = -1, .mapping = mapping, .slots = slots };
}

fn loadImage(gpa: mem.Allocator, bytes: []const u8) !Background {
    var image = try zigimg.Image.fromMemory(gpa, bytes);
    defer image.deinit(gpa);
    return fromImage(gpa, image);
}

fn fromImage(gpa: mem.Allocator, image: zigimg.Image) !Background {
    if (image.width == 0 or image.height == 0) return error.EmptyImage;
    if (image.width > math.maxInt(u31) or image.height > math.maxInt(u31)) {
        return error.ImageTooLarge;
    }

    const w: u32 = @intCast(image.width);
    const h: u32 = @intCast(image.height);

    var count: usize = if (image.isAnimation()) image.animation.frames.items.len else 1;
    const frame_words = @as(usize, w) * @as(usize, h);
    if (count > 1 and count *| frame_words *| 4 > max_decoded_bytes) {
        log.warn(
            "animation has {d} frames of {d}x{d}, over the {d} MiB decode budget; showing only the first frame",
            .{ count, w, h, max_decoded_bytes / (1024 * 1024) },
        );
        count = 1;
    }

    var mapping = try shm.Mapping.create("levee-image", count * frame_words * 4);
    errdefer mapping.deinit();
    const slots = try gpa.alloc(DecodedImage, count);
    errdefer gpa.free(slots);
    const delays = try gpa.alloc(u32, count);
    errdefer gpa.free(delays);

    for (slots, 0..) |*slot, i| {
        const pixels = mapping.words()[i * frame_words ..][0..frame_words];
        if (image.isAnimation()) {
            const frame = image.animation.frames.items[i];
            slot.* = try normalize(w, h, &frame.pixels, pixels);
            delays[i] = clampDelay(frame.duration);
        } else {
            slot.* = try normalize(w, h, &image.pixels, pixels);
            delays[i] = fallback_delay_ms;
        }
    }

    return .{
        .source = .{ .frames = .{ .delays_ms = delays } },
        .loop_count = image.animation.loop_count,
        .mapping = mapping,
        .slots = slots,
    };
}

fn normalize(w: u32, h: u32, storage: *const zigimg.color.PixelStorage, pixels: []u32) !DecodedImage {
    const total = @as(usize, w) * @as(usize, h);
    if (storage.len() < total) return error.TruncatedFrame;

    var it = zigimg.color.PixelStorageIterator.init(storage);
    var i: usize = 0;
    var all_opaque = true;
    while (it.next()) |c| : (i += 1) {
        if (i == total) break;
        pixels[i] = premultiply(to8(c.r), to8(c.g), to8(c.b), to8(c.a));
        all_opaque = all_opaque and pixels[i] >> 24 == 255;
    }

    return .{ .width = w, .height = h, .pixels = pixels, .@"opaque" = all_opaque };
}

fn to8(v: f32) u8 {
    return @intFromFloat(math.clamp(v, 0.0, 1.0) * 255.0 + 0.5);
}

pub fn premultiply(r: u8, g: u8, b: u8, a: u8) u32 {
    const pm = struct {
        fn f(c: u8, alpha: u8) u32 {
            return (@as(u32, c) * alpha + 127) / 255;
        }
    }.f;
    return @as(u32, a) << 24 | pm(r, a) << 16 | pm(g, a) << 8 | pm(b, a);
}

pub const Viewport = struct {
    src_x: f64,
    src_y: f64,
    src_w: f64,
    src_h: f64,
    dst_x: i32,
    dst_y: i32,
    dst_w: i32,
    dst_h: i32,
};

pub fn viewportFor(mode: Mode, img_w: u32, img_h: u32, out_w: u32, out_h: u32) Viewport {
    const iw: f64 = @floatFromInt(img_w);
    const ih: f64 = @floatFromInt(img_h);
    const ow: f64 = @floatFromInt(out_w);
    const oh: f64 = @floatFromInt(out_h);
    const full: Viewport = .{
        .src_x = 0,
        .src_y = 0,
        .src_w = iw,
        .src_h = ih,
        .dst_x = 0,
        .dst_y = 0,
        .dst_w = @intCast(out_w),
        .dst_h = @intCast(out_h),
    };

    return switch (mode) {
        .stretch => full,
        .fill => blk: {
            const scale = @max(ow / iw, oh / ih);
            const sw = @min(iw, ow / scale);
            const sh = @min(ih, oh / scale);
            var v = full;
            v.src_x = (iw - sw) / 2;
            v.src_y = (ih - sh) / 2;
            v.src_w = sw;
            v.src_h = sh;
            break :blk v;
        },
        .fit => blk: {
            const scale = @min(ow / iw, oh / ih);
            const dw: i32 = @max(1, @as(i32, @intFromFloat(@round(iw * scale))));
            const dh: i32 = @max(1, @as(i32, @intFromFloat(@round(ih * scale))));
            var v = full;
            v.dst_w = dw;
            v.dst_h = dh;
            v.dst_x = @divTrunc(@as(i32, @intCast(out_w)) - dw, 2);
            v.dst_y = @divTrunc(@as(i32, @intCast(out_h)) - dh, 2);
            break :blk v;
        },
        .center => blk: {
            const x = centerAxis(img_w, out_w);
            const y = centerAxis(img_h, out_h);
            break :blk .{
                .src_x = @floatFromInt(x.src),
                .src_y = @floatFromInt(y.src),
                .src_w = @floatFromInt(x.len),
                .src_h = @floatFromInt(y.len),
                .dst_x = x.dst,
                .dst_y = y.dst,
                .dst_w = @intCast(x.len),
                .dst_h = @intCast(y.len),
            };
        },
        .tile => unreachable,
    };
}

/// Native size on one axis: centered if it fits, else cropped to the middle.
fn centerAxis(img: u32, out: u32) struct { src: u32, len: u32, dst: i32 } {
    if (img <= out) return .{ .src = 0, .len = img, .dst = @intCast((out - img) / 2) };
    return .{ .src = (img - out) / 2, .len = out, .dst = 0 };
}

/// `.tile` (no viewporter equivalent): repeat the image over the whole
/// canvas, pixels copied as they are (premultiplied argb8888).
pub fn tile(canvas: gfx.Canvas, image: DecodedImage) void {
    if (image.width == 0 or image.height == 0) return;
    for (0..canvas.height) |y| {
        const src = image.pixels[(y % image.height) * image.width ..][0..image.width];
        const row = canvas.pixels[y * canvas.width ..][0..canvas.width];
        var x: usize = 0;
        while (x < row.len) : (x += image.width) {
            const n = @min(image.width, row.len - x);
            @memcpy(row[x..][0..n], src[0..n]);
        }
    }
}

const testing = std.testing;

test "the test GIF decodes into sane RGBA8 frames" {
    var bg = try loadImage(testing.allocator, @embedFile("assets/test.gif"));
    defer bg.deinit(testing.allocator);

    try testing.expect(bg.isAnimated());
    const f = bg.source.frames;
    try testing.expectEqual(bg.slots.len, f.delays_ms.len);

    const first = bg.slots[0];
    try testing.expect(first.width > 0);
    try testing.expect(first.height > 0);

    for (bg.slots, f.delays_ms) |frame, delay| {
        try testing.expectEqual(first.width, frame.width);
        try testing.expectEqual(first.height, frame.height);
        try testing.expectEqual(@as(usize, frame.width) * frame.height, frame.pixels.len);
        try testing.expect(delay >= min_delay_ms);
    }

    try testing.expect(!mem.eql(u32, bg.slots[0].pixels, bg.slots[1].pixels));
    try testing.expectEqual(bg.slotOffset(1), first.pixels.len * 4);
}

test "clampDelay treats zero and tiny GIF delays as 100ms" {
    try testing.expectEqual(@as(u32, 100), clampDelay(0.0));
    try testing.expectEqual(@as(u32, 100), clampDelay(0.01));
    try testing.expectEqual(@as(u32, 100), clampDelay(-1.0));
    try testing.expectEqual(@as(u32, 100), clampDelay(std.math.nan(f32)));
    try testing.expectEqual(@as(u32, 20), clampDelay(0.02));
    try testing.expectEqual(@as(u32, 600), clampDelay(0.6));
}

fn testBackground(delays: []u32, loop_count: i32) Background {
    return .{
        .source = .{ .frames = .{ .delays_ms = delays } },
        .loop_count = loop_count,
        .mapping = undefined,
        .slots = &.{},
    };
}

test "Playback: a single frame never schedules anything" {
    var delays = [_]u32{100};
    const bg = testBackground(&delays, -1);

    var p = Playback.init(bg, 0);
    try testing.expectEqual(@as(?i32, null), p.timeoutMs(0));
    try testing.expect(!p.advance(bg, 10_000));
    try testing.expectEqual(@as(usize, 0), p.index);
}

test "Playback: advances only once the delay has elapsed, then wraps forever" {
    var delays = [_]u32{ 100, 300 };
    const bg = testBackground(&delays, -1);

    var p = Playback.init(bg, 1000);
    try testing.expectEqual(@as(?i32, 100), p.timeoutMs(1000));
    try testing.expectEqual(@as(?i32, 40), p.timeoutMs(1060));
    try testing.expect(!p.advance(bg, 1099));

    try testing.expect(p.advance(bg, 1100));
    try testing.expectEqual(@as(usize, 1), p.index);
    try testing.expectEqual(@as(?i32, 300), p.timeoutMs(1100));

    try testing.expect(p.advance(bg, 1400));
    try testing.expectEqual(@as(usize, 0), p.index);
    try testing.expect(!p.finished);
}

test "Playback: a late wakeup shows one new frame, not the whole backlog" {
    var delays = [_]u32{ 100, 100, 100 };
    const bg = testBackground(&delays, -1);

    var p = Playback.init(bg, 0);
    try testing.expect(p.advance(bg, 60_000));
    try testing.expectEqual(@as(usize, 1), p.index);
    try testing.expectEqual(@as(?i32, 100), p.timeoutMs(60_000));
}

test "Playback: a finite loop count holds the last frame" {
    var delays = [_]u32{ 100, 100 };

    // 0 = play once.
    var once = Playback.init(testBackground(&delays, 0), 0);
    const bg_once = testBackground(&delays, 0);
    try testing.expect(once.advance(bg_once, 100));
    try testing.expect(!once.advance(bg_once, 200));
    try testing.expect(once.finished);
    try testing.expectEqual(@as(usize, 1), once.index);
    try testing.expectEqual(@as(?i32, null), once.timeoutMs(200));

    // 1 = one repeat, two plays in total.
    const bg_twice = testBackground(&delays, 1);
    var twice = Playback.init(bg_twice, 0);
    try testing.expect(twice.advance(bg_twice, 100)); // -> frame 1
    try testing.expect(twice.advance(bg_twice, 200)); // wraps to frame 0
    try testing.expectEqual(@as(usize, 0), twice.index);
    try testing.expect(twice.advance(bg_twice, 300)); // -> frame 1
    try testing.expect(!twice.advance(bg_twice, 400)); // out of loops
    try testing.expect(twice.finished);
}

test "viewportFor: stretch maps the whole buffer onto the whole output" {
    const v = viewportFor(.stretch, 100, 50, 800, 600);
    try testing.expectEqual(Viewport{ .src_x = 0, .src_y = 0, .src_w = 100, .src_h = 50, .dst_x = 0, .dst_y = 0, .dst_w = 800, .dst_h = 600 }, v);
}

test "viewportFor: fill crops the overflow from the middle and covers the output" {
    const v = viewportFor(.fill, 100, 100, 800, 600);
    try testing.expectEqual(Viewport{ .src_x = 0, .src_y = 12.5, .src_w = 100, .src_h = 75, .dst_x = 0, .dst_y = 0, .dst_w = 800, .dst_h = 600 }, v);
}

test "viewportFor: fit letterboxes the whole image" {
    const v = viewportFor(.fit, 100, 100, 800, 600);
    try testing.expectEqual(Viewport{ .src_x = 0, .src_y = 0, .src_w = 100, .src_h = 100, .dst_x = 100, .dst_y = 0, .dst_w = 600, .dst_h = 600 }, v);
}

test "viewportFor: center keeps native size, cropping only what doesn't fit" {
    const small = viewportFor(.center, 100, 100, 800, 600);
    try testing.expectEqual(Viewport{ .src_x = 0, .src_y = 0, .src_w = 100, .src_h = 100, .dst_x = 350, .dst_y = 250, .dst_w = 100, .dst_h = 100 }, small);
    const wide = viewportFor(.center, 1000, 100, 800, 600);
    try testing.expectEqual(Viewport{ .src_x = 100, .src_y = 0, .src_w = 800, .src_h = 100, .dst_x = 0, .dst_y = 250, .dst_w = 800, .dst_h = 100 }, wide);
}

test "viewportFor: the source rect never leaves the buffer" {
    const sizes = [_][2]u32{ .{ 1, 1 }, .{ 3, 2 }, .{ 1920, 1080 }, .{ 7, 3000 }, .{ 3840, 2160 } };
    for ([_]Mode{ .fill, .fit, .stretch, .center }) |mode| for (sizes) |img| for (sizes) |out| {
        const v = viewportFor(mode, img[0], img[1], out[0], out[1]);
        try testing.expect(v.src_x >= 0 and v.src_y >= 0 and v.src_w > 0 and v.src_h > 0);
        try testing.expect(v.src_x + v.src_w <= @as(f64, @floatFromInt(img[0])) + 1e-9);
        try testing.expect(v.src_y + v.src_h <= @as(f64, @floatFromInt(img[1])) + 1e-9);
        try testing.expect(v.dst_w > 0 and v.dst_h > 0);
    };
}

test "premultiply: opaque passes through, alpha scales the channels" {
    try testing.expectEqual(@as(u32, 0xff112233), premultiply(0x11, 0x22, 0x33, 255));
    try testing.expectEqual(@as(u32, 0x00000000), premultiply(0xff, 0xff, 0xff, 0));
    try testing.expectEqual(@as(u32, 0x80808080), premultiply(0xff, 0xff, 0xff, 128));
}

test "tile repeats the image, clipping the last column and row" {
    var src = [_]u32{ 1, 2, 3, 4 };
    var buf: [5 * 3]u32 = undefined;
    tile(.{ .pixels = &buf, .width = 5, .height = 3 }, .{ .width = 2, .height = 2, .pixels = &src });
    try testing.expectEqualSlices(u32, &.{ 1, 2, 1, 2, 1, 3, 4, 3, 4, 3, 1, 2, 1, 2, 1 }, &buf);
}
