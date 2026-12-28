const std = @import("std");
const mem = std.mem;
const math = std.math;
const posix = std.posix;

const zigimg = @import("zigimg");
const background = @import("background.zig");
const shm = @import("shm.zig");
const Video = @import("video.zig");
const mp4 = @import("video/mp4.zig");

const log = std.log.scoped(.background);

/// A frame's place in the shared buffer.
pub const Slot = struct {
    width: u32,
    height: u32,
    pixels: []u32,
};

pub const Decoded = struct {
    /// Null: every frame is in its slot already.
    video: ?*Video = null,
    info: background.Info,
    mapping: shm.Mapping,

    pub fn deinit(d: *Decoded) void {
        if (d.video) |v| v.destroy();
        d.mapping.deinit();
        d.* = undefined;
    }

    pub fn decode(d: Decoded, want: background.Frame) !void {
        const video = d.video orelse return error.NotAVideo;
        if (want.index >= d.info.frames or want.slot >= d.info.slots) return error.NoSuchFrame;
        try video.decode(want.index, slotOf(d.info, d.mapping, want.slot));
    }
};

fn slotOf(info: background.Info, mapping: shm.Mapping, slot: usize) Slot {
    const words = info.frameWords();
    return .{ .width = info.width, .height = info.height, .pixels = mapping.words()[slot * words ..][0..words] };
}

fn delaysOf(info: background.Info, mapping: shm.Mapping) []u32 {
    return mapping.words()[info.slots * info.frameWords() ..][0..info.frames];
}

const max_decoded_bytes: usize = 256 * 1024 * 1024;

const min_delay_ms: u32 = 20;
const fallback_delay_ms: u32 = 100;

fn clampDelay(seconds: f32) u32 {
    if (!(seconds > 0)) return fallback_delay_ms;
    const ms: u32 = @intFromFloat(@min(@round(seconds * 1000.0), 3_600_000.0));
    return if (ms < min_delay_ms) fallback_delay_ms else ms;
}

/// Decodes into the memfd `fd`, which the result owns. A video keeps reading
/// from `bytes`.
pub fn load(gpa: mem.Allocator, bytes: []const u8, fd: posix.fd_t) !Decoded {
    if (mp4.sniff(bytes)) return loadVideo(gpa, bytes, fd);
    return loadImage(gpa, bytes, fd);
}

fn loadVideo(gpa: mem.Allocator, bytes: []const u8, fd: posix.fd_t) !Decoded {
    const video = try Video.create(gpa, bytes);
    errdefer video.destroy();

    const info: background.Info = .{
        .width = video.width(),
        .height = video.height(),
        .slots = background.video_slots,
        .frames = math.cast(u32, video.frameCount()) orelse return error.TooManyFrames,
        .loop_count = -1,
        .is_opaque = 1,
        .is_video = 1,
    };
    var decoded: Decoded = .{ .video = video, .info = info, .mapping = try .map(fd, try info.size()) };
    errdefer posix.munmap(decoded.mapping.bytes);
    for (delaysOf(info, decoded.mapping), 0..) |*d, i| d.* = video.delayMs(i);
    try decoded.decode(.{ .index = 0, .slot = 0 });
    return decoded;
}

fn loadImage(gpa: mem.Allocator, bytes: []const u8, fd: posix.fd_t) !Decoded {
    var image = try zigimg.Image.fromMemory(gpa, bytes);
    defer image.deinit(gpa);

    var info: background.Info = .{
        .width = math.cast(u32, image.width) orelse return error.ImageTooLarge,
        .height = math.cast(u32, image.height) orelse return error.ImageTooLarge,
        .slots = 1,
        .frames = 1,
        .loop_count = image.animation.loop_count,
        .is_opaque = 1,
        .is_video = 0,
    };
    _ = try info.size();

    const count = if (image.isAnimation()) image.animation.frames.items.len else 1;
    if (count > 1 and count *| info.frameWords() *| 4 > max_decoded_bytes) {
        log.warn(
            "animation has {d} frames of {d}x{d}, over the {d} MiB decode budget; showing only the first frame",
            .{ count, info.width, info.height, max_decoded_bytes / (1024 * 1024) },
        );
    } else {
        info.slots = @intCast(count);
        info.frames = info.slots;
    }

    const mapping: shm.Mapping = try .map(fd, try info.size());
    errdefer posix.munmap(mapping.bytes);
    for (delaysOf(info, mapping), 0..) |*delay, i| {
        const pixels = slotOf(info, mapping, i).pixels;
        const all_opaque = if (image.isAnimation()) blk: {
            const frame = image.animation.frames.items[i];
            delay.* = clampDelay(frame.duration);
            break :blk try normalize(&frame.pixels, pixels);
        } else blk: {
            delay.* = fallback_delay_ms;
            break :blk try normalize(&image.pixels, pixels);
        };
        if (!all_opaque) info.is_opaque = 0;
    }
    return .{ .info = info, .mapping = mapping };
}

/// To premultiplied argb8888. Returns whether every pixel is opaque.
fn normalize(storage: *const zigimg.color.PixelStorage, out: []u32) !bool {
    if (storage.len() < out.len) return error.TruncatedFrame;

    // What a png or jpeg nearly always is. The iterator below goes through
    // floats and takes 45 ms for a 4K picture.
    var alphas: u8 = 255;
    switch (storage.*) {
        .rgb24 => |in| for (in[0..out.len], out) |c, *px| {
            px.* = 0xff00_0000 | @as(u32, c.r) << 16 | @as(u32, c.g) << 8 | c.b;
        },
        .rgba32 => |in| for (in[0..out.len], out) |c, *px| {
            px.* = premultiply(c.r, c.g, c.b, c.a);
            alphas &= c.a;
        },
        else => {
            var it = zigimg.color.PixelStorageIterator.init(storage);
            for (out) |*px| {
                const c = it.next() orelse return error.TruncatedFrame;
                const a = to8(c.a);
                px.* = premultiply(to8(c.r), to8(c.g), to8(c.b), a);
                alphas &= a;
            }
        },
    }
    return alphas == 255;
}

fn to8(v: f32) u8 {
    return @intFromFloat(math.clamp(v, 0.0, 1.0) * 255.0 + 0.5);
}

fn premultiply(r: u8, g: u8, b: u8, a: u8) u32 {
    const pm = struct {
        fn f(c: u8, alpha: u8) u32 {
            return (@as(u32, c) * alpha + 127) / 255;
        }
    }.f;
    return @as(u32, a) << 24 | pm(r, a) << 16 | pm(g, a) << 8 | pm(b, a);
}

const testing = std.testing;

test "the test GIF decodes into frames that differ" {
    var gif = try load(testing.allocator, @embedFile("assets/test.gif"), try shm.memfd("levee-test"));
    defer gif.deinit();

    const info = gif.info;
    try testing.expect(info.frames > 1);
    try testing.expectEqual(info.frames, info.slots);
    for (delaysOf(info, gif.mapping)) |delay| try testing.expect(delay >= min_delay_ms);
    try testing.expect(!mem.eql(u32, slotOf(info, gif.mapping, 0).pixels, slotOf(info, gif.mapping, 1).pixels));
    try testing.expectError(error.NotAVideo, gif.decode(.{ .index = 0, .slot = 0 }));
}

test "a video fills only the slot it is asked to" {
    var video = try load(testing.allocator, @embedFile("assets/test.mp4"), try shm.memfd("levee-test"));
    defer video.deinit();

    const info = video.info;
    try testing.expectEqual(background.video_slots, info.slots);
    try video.decode(.{ .index = 3, .slot = 2 });
    try testing.expect(!mem.eql(u32, slotOf(info, video.mapping, 0).pixels, slotOf(info, video.mapping, 2).pixels));
    for (slotOf(info, video.mapping, 1).pixels) |px| try testing.expectEqual(0, px);
    try testing.expectError(error.NoSuchFrame, video.decode(.{ .index = info.frames, .slot = 0 }));
    try testing.expectError(error.NoSuchFrame, video.decode(.{ .index = 0, .slot = info.slots }));
}

test "clampDelay treats zero and tiny GIF delays as 100ms" {
    try testing.expectEqual(@as(u32, 100), clampDelay(0.0));
    try testing.expectEqual(@as(u32, 100), clampDelay(0.01));
    try testing.expectEqual(@as(u32, 100), clampDelay(-1.0));
    try testing.expectEqual(@as(u32, 100), clampDelay(std.math.nan(f32)));
    try testing.expectEqual(@as(u32, 20), clampDelay(0.02));
    try testing.expectEqual(@as(u32, 600), clampDelay(0.6));
}

test "normalize: the direct paths give what the iterator gives" {
    var rgb: [256]zigimg.color.Rgb24 = undefined;
    var rgba: [256]zigimg.color.Rgba32 = undefined;
    for (&rgb, &rgba, 0..) |*a, *b, n| {
        const i: u8 = @intCast(n);
        a.* = .{ .r = i, .g = 255 - i, .b = i ^ 0x5a };
        b.* = .{ .r = i, .g = 255 - i, .b = i ^ 0x5a, .a = i *% 7 };
    }
    var out: [256]u32 = undefined;
    for ([_]zigimg.color.PixelStorage{ .{ .rgb24 = &rgb }, .{ .rgba32 = &rgba } }) |storage| {
        try testing.expectEqual(storage == .rgb24, try normalize(&storage, &out));
        var it = zigimg.color.PixelStorageIterator.init(&storage);
        for (out) |px| {
            const c = it.next().?;
            try testing.expectEqual(premultiply(to8(c.r), to8(c.g), to8(c.b), to8(c.a)), px);
        }
        var more: [257]u32 = undefined;
        try testing.expectError(error.TruncatedFrame, normalize(&storage, &more));
    }
}

test "premultiply: opaque passes through, alpha scales the channels" {
    try testing.expectEqual(@as(u32, 0xff112233), premultiply(0x11, 0x22, 0x33, 255));
    try testing.expectEqual(@as(u32, 0x00000000), premultiply(0xff, 0xff, 0xff, 0));
    try testing.expectEqual(@as(u32, 0x80808080), premultiply(0xff, 0xff, 0xff, 128));
}
