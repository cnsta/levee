//! Iosevka Term Slab Medium, printable ASCII and Latin-1, drawn from its
//! outlines at any size. The outlines (font_data.zig) are under the SIL Open
//! Font License, see OFL.txt.
//!
//! A `size` is the em in pixels, a multiple of 4. A glyph's cell is
//! `advance(size)` by `lineHeight(size)`, and no ink leaves it.

const std = @import("std");
const data = @import("font_data.zig");

pub const max_size = 1024;

pub fn advance(size: u16) u16 {
    return size / 2;
}

/// Capitals sit in the middle of the line.
pub fn lineHeight(size: u16) u16 {
    return size + size / 4;
}

/// From the top of the cell.
pub fn baseline(size: u16) u16 {
    return size;
}

/// From the top of the cell to the top of the capitals.
pub fn capTop(size: u16) u16 {
    return size - @as(u16, @intCast(@as(u32, size) * 735 / 1000));
}

/// Whether the font has `ch`, a blank included.
pub fn has(ch: u21) bool {
    return switch (ch) {
        ' '...'~', 0xa0...0xac, 0xae...0xff => true,
        else => false,
    };
}

/// The characters of a UTF-8 text as Latin-1, with `?` for each one the font
/// lacks and for each invalid byte.
pub const Chars = struct {
    text: []const u8,

    pub fn next(chars: *Chars) ?u8 {
        if (chars.text.len == 0) return null;
        const ch, const len = decode(chars.text) orelse .{ '?', 1 };
        chars.text = chars.text[len..];
        return if (has(ch)) @intCast(ch) else '?';
    }

    fn decode(text: []const u8) ?struct { u21, usize } {
        const len = std.unicode.utf8ByteSequenceLength(text[0]) catch return null;
        if (len > text.len) return null;
        return .{ std.unicode.utf8Decode(text[0..len]) catch return null, len };
    }
};

/// One glyph's outline as straight lines, in pixels from the top left corner of
/// its cell.
pub const Glyph = struct {
    edges: [max_edges]Edge = undefined,
    len: usize = 0,
    width: u16,
    /// The rows with ink are `top..bottom`.
    top: u16 = 0,
    bottom: u16 = 0,

    const max_steps = 8;
    const max_edges = data.max_points * max_steps;

    /// Always points down, `winding` has the original direction.
    const Edge = struct {
        x0: f32,
        y0: f32,
        x1: f32,
        y1: f32,
        winding: f32,
    };

    pub fn init(ch: u8, size: u16) Glyph {
        std.debug.assert(size <= max_size and size % 4 == 0);
        var glyph: Glyph = .{ .width = advance(size) };
        if (!has(ch)) return glyph;

        const scale = @as(f32, @floatFromInt(size)) / 1000;
        const base: f32 = @floatFromInt(baseline(size));
        const first = data.glyphs[ch - data.first_char];
        const last = data.glyphs[ch - data.first_char + 1];
        for (first..last) |i| {
            const start = if (i == 0) 0 else data.contours[i - 1];
            glyph.addContour(start, data.contours[i], scale, base);
        }

        var top: f32 = @floatFromInt(lineHeight(size));
        var bottom: f32 = 0;
        for (glyph.edges[0..glyph.len]) |edge| {
            top = @min(top, edge.y0);
            bottom = @max(bottom, edge.y1);
        }
        if (glyph.len > 0) {
            glyph.top = @intFromFloat(@floor(top));
            glyph.bottom = @intFromFloat(@ceil(bottom));
        }
        return glyph;
    }

    /// Two neighboring points off the curve have an implied one on it halfway.
    fn addContour(glyph: *Glyph, start: usize, end: usize, scale: f32, base: f32) void {
        const last = Point.at(end - 1, scale, base);
        const first = Point.at(start, scale, base);
        const origin = if (first.on) first else if (last.on) last else first.middle(last);

        var pen = origin;
        var control: ?Point = null;
        for (start..end) |i| {
            const point = Point.at(i, scale, base);
            if (point.on) {
                glyph.addCurve(pen, control, point);
                pen = point;
                control = null;
            } else {
                if (control) |c| {
                    const middle = c.middle(point);
                    glyph.addCurve(pen, c, middle);
                    pen = middle;
                }
                control = point;
            }
        }
        glyph.addCurve(pen, control, origin);
    }

    fn addCurve(glyph: *Glyph, from: Point, control: ?Point, to: Point) void {
        const c = control orelse return glyph.addLine(from, to);

        // The lines stay within a tenth of a pixel of the curve.
        const bend = std.math.hypot(from.x - 2 * c.x + to.x, from.y - 2 * c.y + to.y) / 4;
        const steps = std.math.clamp(@ceil(@sqrt(bend / 0.1)), 1, max_steps);

        var pen = from;
        var step: f32 = 1;
        while (step < steps) : (step += 1) {
            const t = step / steps;
            const u = 1 - t;
            const point: Point = .{
                .x = u * u * from.x + 2 * u * t * c.x + t * t * to.x,
                .y = u * u * from.y + 2 * u * t * c.y + t * t * to.y,
            };
            glyph.addLine(pen, point);
            pen = point;
        }
        glyph.addLine(pen, to);
    }

    fn addLine(glyph: *Glyph, from: Point, to: Point) void {
        if (from.y == to.y) return;
        const down = from.y < to.y;
        const a = if (down) from else to;
        const b = if (down) to else from;
        glyph.edges[glyph.len] = .{
            .x0 = a.x,
            .y0 = a.y,
            .x1 = b.x,
            .y1 = b.y,
            .winding = if (down) 1 else -1,
        };
        glyph.len += 1;
    }

    /// How much of each pixel in row `y` is covered, 0 to 255. `out` is as wide
    /// as the cell.
    pub fn row(glyph: *const Glyph, y: usize, out: []u8) void {
        std.debug.assert(out.len == glyph.width);

        // Each edge adds its height to the pixel it crosses and thereby, in
        // the running sum below, to everything on its right.
        var buf: [advance(max_size) + 2]f32 = undefined;
        const sums = buf[0 .. out.len + 2];
        @memset(sums, 0);

        const row_top: f32 = @floatFromInt(y);
        const row_bottom = row_top + 1;
        for (glyph.edges[0..glyph.len]) |edge| {
            if (edge.y1 <= row_top or edge.y0 >= row_bottom) continue;
            const slope = (edge.x1 - edge.x0) / (edge.y1 - edge.y0);
            const y0 = @max(edge.y0, row_top);
            const y1 = @min(edge.y1, row_bottom);
            const right: f32 = @floatFromInt(out.len);
            const xa = std.math.clamp(edge.x0 + (y0 - edge.y0) * slope, 0, right);
            const xb = std.math.clamp(edge.x0 + (y1 - edge.y0) * slope, 0, right);
            accumulate(sums, @min(xa, xb), @max(xa, xb), (y1 - y0) * edge.winding);
        }

        var sum: f32 = 0;
        for (out, sums[0..out.len]) |*pixel, s| {
            sum += s;
            pixel.* = @intFromFloat(@min(@abs(sum), 1) * 255 + 0.5);
        }
    }

    /// A line `height` tall from `x0` to `x1` within one row.
    fn accumulate(sums: []f32, x0: f32, x1: f32, height: f32) void {
        const first: usize = @intFromFloat(@floor(x0));
        const last: usize = @intFromFloat(@floor(x1));
        if (first == last) {
            const inside = (x0 + x1) / 2 - @floor(x0);
            sums[first] += height * (1 - inside);
            sums[first + 1] += height * inside;
            return;
        }

        const per_pixel = height / (x1 - x0);
        for (first..last + 1) |i| {
            const left: f32 = @floatFromInt(i);
            const a = @max(x0, left);
            const b = @min(x1, left + 1);
            const part = per_pixel * (b - a);
            const inside = (a + b) / 2 - left;
            sums[i] += part * (1 - inside);
            sums[i + 1] += part * inside;
        }
    }
};

const Point = struct {
    x: f32,
    y: f32,
    on: bool = true,

    fn at(i: usize, scale: f32, base: f32) Point {
        const x = data.points[2 * i];
        const y = data.points[2 * i + 1];
        return .{
            .x = @as(f32, @floatFromInt(x >> 1)) * scale,
            .y = base - @as(f32, @floatFromInt(y)) * scale,
            .on = x & 1 != 0,
        };
    }

    fn middle(a: Point, b: Point) Point {
        return .{ .x = (a.x + b.x) / 2, .y = (a.y + b.y) / 2 };
    }
};

const testing = std.testing;

/// The covered area in pixels.
fn inkOf(ch: u8, size: u16) f32 {
    const glyph: Glyph = .init(ch, size);
    var buf: [advance(max_size)]u8 = undefined;
    const out = buf[0..advance(size)];
    var ink: f32 = 0;
    for (0..lineHeight(size)) |y| {
        glyph.row(y, out);
        for (out) |c| ink += @as(f32, @floatFromInt(c)) / 255;
    }
    return ink;
}

fn coverageAt(ch: u8, size: u16, x: usize, y: usize) u8 {
    var buf: [advance(max_size)]u8 = undefined;
    const out = buf[0..advance(size)];
    const glyph: Glyph = .init(ch, size);
    glyph.row(y, out);
    return out[x];
}

test "every character has ink inside its cell, except the blanks" {
    for (0..256) |c| {
        const ch: u8 = @intCast(c);
        for ([_]u16{ 16, 48, 192, max_size }) |size| {
            const glyph: Glyph = .init(ch, size);
            const blank = !has(ch) or ch == ' ' or ch == 0xa0;
            try testing.expectEqual(blank, glyph.len == 0);
            try testing.expect(glyph.bottom <= lineHeight(size));
            for (glyph.edges[0..glyph.len]) |edge| {
                try testing.expect(@min(edge.x0, edge.x1) >= 0);
                try testing.expect(@max(edge.x0, edge.x1) <= @as(f32, @floatFromInt(advance(size))));
            }
        }
    }
}

test "the ink scales with the size" {
    for ([_]u8{ '!', '*', '8', 'W', 'g', '@', 0xe5, 0xf8 }) |ch| {
        const large = inkOf(ch, 512) / (512 * 512);
        for ([_]u16{ 16, 32, 48, 192 }) |size| {
            const area: f32 = @floatFromInt(@as(u32, size) * size);
            try testing.expectApproxEqRel(large, inkOf(ch, size) / area, 0.02);
        }
    }
}

test "shapes: a stem is solid, a counter is open" {
    // 'l' and 'o' at 200 px: 100 px wide, the baseline at 200.
    try testing.expectEqual(@as(u8, 0), coverageAt('o', 200, 50, 148));
    try testing.expectEqual(@as(u8, 0), coverageAt('o', 200, 1, 148));
    try testing.expectEqual(@as(u8, 255), coverageAt('H', 200, 50, 126));
    try testing.expectEqual(@as(u8, 0), coverageAt('H', 200, 50, 180));
}

test "only descenders reach below the baseline" {
    for ("gjpqy") |ch| try testing.expect(Glyph.init(ch, 48).bottom > baseline(48) + 4);
    for ("abdxAHX") |ch| try testing.expect(Glyph.init(ch, 48).bottom <= baseline(48) + 1);
}

test "UTF-8 becomes Latin-1, with ? for the rest" {
    const cases = [_][2][]const u8{
        .{ "abc", "abc" },
        .{ "bl\u{e5}b\u{e4}r", "bl\xe5b\xe4r" },
        .{ "\u{1f600}x\u{ad}\u{7f}\n", "?x???" },
        .{ "\xffa\xc3", "?a?" },
        .{ "\xe2\x82", "??" },
    };
    for (cases) |case| {
        var chars: Chars = .{ .text = case[0] };
        for (case[1]) |want| try testing.expectEqual(want, chars.next().?);
        try testing.expectEqual(null, chars.next());
    }
}
