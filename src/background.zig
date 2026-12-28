const std = @import("std");
const mem = std.mem;
const math = std.math;
const posix = std.posix;

const gfx = @import("render.zig");
const shm = @import("shm.zig");

pub const Mode = enum { fill, fit, stretch, center, tile };

/// A video has one slot on the screen, one for the next frame and one that the
/// compositor may still hold.
pub const video_slots = 3;

/// What the decoder found. Its memfd holds the pixels of every slot, then a
/// delay per frame in ms, all as u32.
pub const Info = extern struct {
    width: u32,
    height: u32,
    slots: u32,
    frames: u32,
    /// Below 0 = forever.
    loop_count: i32,
    is_opaque: u32,
    is_video: u32,

    pub fn frameWords(info: Info) usize {
        return @as(usize, info.width) * info.height;
    }

    /// wl_shm counts in i32.
    pub fn size(info: Info) !usize {
        if (info.width == 0 or info.height == 0 or info.slots == 0 or info.frames == 0) return error.EmptyImage;
        const words = @as(u64, info.width) *| info.height *| info.slots +| info.frames;
        if (words > math.maxInt(i32) / 4) return error.ImageTooLarge;
        return @intCast(words * 4);
    }
};

/// Asks the decoder for a video frame, and answers that it is there.
pub const Frame = extern struct {
    index: u32,
    slot: u32,
};

pub const Picture = struct {
    width: u32,
    height: u32,
    pixels: []const u32,
};

pub const Background = struct {
    info: Info,
    words: []align(std.heap.page_size_min) const u32,
    delays_ms: []const u32,

    /// Trusts nothing in `info` or the memfd: a broken file may have taken over
    /// the decoder.
    pub fn open(gpa: mem.Allocator, info: Info, memfd: posix.fd_t) !Background {
        const size = try info.size();
        if (info.slots != if (info.is_video != 0) video_slots else info.frames) return error.BadDecoder;
        const words = try shm.view(memfd, size);
        errdefer posix.munmap(mem.sliceAsBytes(words));
        // A copy, the decoder can still write to the original.
        const delays = try gpa.dupe(u32, words[info.slots * info.frameWords() ..][0..info.frames]);
        for (delays) |*d| d.* = math.clamp(d.*, 1, 3_600_000);
        return .{ .info = info, .words = words, .delays_ms = delays };
    }

    pub fn deinit(bg: *Background, gpa: mem.Allocator) void {
        gpa.free(bg.delays_ms);
        posix.munmap(mem.sliceAsBytes(bg.words));
        bg.* = undefined;
    }

    pub fn isAnimated(bg: Background) bool {
        return bg.info.frames > 1;
    }

    pub fn isVideo(bg: Background) bool {
        return bg.info.is_video != 0;
    }

    pub fn slotOffset(bg: Background, slot: usize) usize {
        return slot * bg.info.frameWords() * 4;
    }

    pub fn picture(bg: Background, slot: usize) Picture {
        const n = bg.info.frameWords();
        return .{ .width = bg.info.width, .height = bg.info.height, .pixels = bg.words[slot * n ..][0..n] };
    }
};

pub const Playback = struct {
    index: usize = 0,
    loops_done: u32 = 0,
    due_ms: i64 = 0,
    finished: bool = true,

    pub fn init(bg: Background, now_ms: i64) Playback {
        return .{
            .due_ms = now_ms + bg.delays_ms[0],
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
        if (next == bg.info.frames) {
            if (bg.info.loop_count >= 0 and p.loops_done >= bg.info.loop_count) {
                p.finished = true;
                return false;
            }
            p.loops_done += 1;
            next = 0;
        }

        p.index = next;
        p.due_ms = now_ms + bg.delays_ms[next];
        return true;
    }
};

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
pub fn tile(canvas: gfx.Canvas, image: Picture) void {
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

fn testInfo(slots: u32, frames: u32) Info {
    return .{ .width = 4, .height = 2, .slots = slots, .frames = frames, .loop_count = -1, .is_opaque = 1, .is_video = 0 };
}

test "Info.size: pixels and delays, never more than a wl_shm pool takes" {
    try testing.expectEqual((4 * 2 * 3 + 3) * 4, try testInfo(3, 3).size());
    var info = testInfo(1, 1);
    info.width = 0;
    try testing.expectError(error.EmptyImage, info.size());
    info.width = 30_000;
    info.height = 30_000;
    try testing.expectError(error.ImageTooLarge, info.size());
    info.width = math.maxInt(u32);
    info.height = math.maxInt(u32);
    info.slots = math.maxInt(u32);
    try testing.expectError(error.ImageTooLarge, info.size());
}

test "Background.open: checks what the decoder says" {
    const info = testInfo(2, 2);
    var m = try shm.Mapping.create("levee-test", try info.size());
    defer m.deinit();
    m.words()[8] = 0xff00_0001;
    m.words()[16] = 0;
    m.words()[17] = math.maxInt(u32);
    try testing.expectError(error.NotSealed, Background.open(testing.allocator, info, m.fd));
    try m.sealSize();

    var bg = try Background.open(testing.allocator, info, m.fd);
    defer bg.deinit(testing.allocator);
    try testing.expectEqualSlices(u32, &.{ 1, 3_600_000 }, bg.delays_ms);
    try testing.expectEqual(0xff00_0001, bg.picture(1).pixels[0]);
    try testing.expectEqual(4 * 2 * 4, bg.slotOffset(1));

    try testing.expectError(error.TooSmall, Background.open(testing.allocator, testInfo(3, 3), m.fd));
    try testing.expectError(error.BadDecoder, Background.open(testing.allocator, testInfo(1, 2), m.fd));
}

fn testBackground(delays: []const u32, loop_count: i32) Background {
    var info = testInfo(@intCast(delays.len), @intCast(delays.len));
    info.loop_count = loop_count;
    return .{ .info = info, .words = undefined, .delays_ms = delays };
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

test "tile repeats the image, clipping the last column and row" {
    var src = [_]u32{ 1, 2, 3, 4 };
    var buf: [5 * 3]u32 = undefined;
    tile(.{ .pixels = &buf, .width = 5, .height = 3 }, .{ .width = 2, .height = 2, .pixels = &src });
    try testing.expectEqualSlices(u32, &.{ 1, 2, 1, 2, 1, 3, 4, 3, 4, 3, 1, 2, 1, 2, 1 }, &buf);
}
