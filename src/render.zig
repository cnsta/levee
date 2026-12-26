const std = @import("std");
const math = std.math;

const Font = @import("render/font.zig");

pub const Color = u24;

pub const Canvas = struct {
    pixels: []u32,
    width: u31,
    height: u31,

    pub fn fill(canvas: Canvas, color: Color) void {
        @memset(canvas.pixels, opaque_alpha | color);
    }

    pub fn clear(canvas: Canvas) void {
        @memset(canvas.pixels, 0);
    }

    fn set(canvas: Canvas, x: i32, y: i32, color: Color) void {
        if (x < 0 or y < 0 or x >= canvas.width or y >= canvas.height) return;
        canvas.pixels[@as(usize, @intCast(y)) * canvas.width + @as(usize, @intCast(x))] = opaque_alpha | color;
    }

    pub fn fillRect(canvas: Canvas, x0: i32, y0: i32, w: i32, h: i32, color: Color) void {
        var y = y0;
        while (y < y0 + h) : (y += 1) {
            var x = x0;
            while (x < x0 + w) : (x += 1) canvas.set(x, y, color);
        }
    }

    pub fn drawDisk(canvas: Canvas, cx: f32, cy: f32, radius: f32, color: Color, bg: Color) void {
        canvas.drawAnnulus(cx, cy, 0, radius, 0, math.tau, color, bg);
    }

    fn drawAnnulus(
        canvas: Canvas,
        cx: f32,
        cy: f32,
        inner: f32,
        outer: f32,
        start_rad: f32,
        sweep_rad: f32,
        color: Color,
        bg: Color,
    ) void {
        const full_circle = sweep_rad >= math.tau;
        const start = normalizeAngle(start_rad);

        const bound: i32 = @intFromFloat(@ceil(outer) + 1);
        const cxi: i32 = @intFromFloat(@floor(cx));
        const cyi: i32 = @intFromFloat(@floor(cy));

        var y = cyi - bound;
        while (y <= cyi + bound) : (y += 1) {
            var x = cxi - bound;
            while (x <= cxi + bound) : (x += 1) {
                const dx = @as(f32, @floatFromInt(x)) + 0.5 - cx;
                const dy = @as(f32, @floatFromInt(y)) + 0.5 - cy;
                const dist = @sqrt(dx * dx + dy * dy);

                var coverage = math.clamp(outer - dist + 0.5, 0.0, 1.0);
                if (inner > 0) coverage = @min(coverage, math.clamp(dist - inner + 0.5, 0.0, 1.0));
                if (coverage <= 0) continue;

                if (!full_circle) {
                    const angle = normalizeAngle(math.atan2(dy, dx));
                    const rel = normalizeAngle(angle - start);
                    if (rel > sweep_rad) continue;
                }

                canvas.set(x, y, blend(color, bg, coverage));
            }
        }
    }

    /// Antialiased against transparency, for a cleared canvas.
    pub fn drawGlyph(canvas: Canvas, x0: i32, y0: i32, ch: u8, color: Color, size: u16) void {
        const glyph: Font.Glyph = .init(ch, size);
        var buf: [Font.advance(Font.max_size)]u8 = undefined;
        const coverage = buf[0..glyph.width];
        for (glyph.top..glyph.bottom) |row| {
            const y = y0 + @as(i32, @intCast(row));
            if (y < 0 or y >= canvas.height) continue;
            const line = canvas.pixels[@as(usize, @intCast(y)) * canvas.width ..][0..canvas.width];
            glyph.row(row, coverage);
            for (coverage, 0..) |alpha, col| {
                const x = x0 + @as(i32, @intCast(col));
                if (alpha == 0 or x < 0 or x >= canvas.width) continue;
                line[@intCast(x)] = premultiplied(color, alpha);
            }
        }
    }

    pub fn drawText(canvas: Canvas, x0: i32, y0: i32, text: []const u8, color: Color, size: u16) void {
        var x = x0;
        var chars: Font.Chars = .{ .text = text };
        while (chars.next()) |ch| : (x += Font.advance(size)) canvas.drawGlyph(x, y0, ch, color, size);
    }
};

const opaque_alpha: u32 = 0xff00_0000;

fn premultiplied(color: Color, alpha: u8) u32 {
    const a: u32 = alpha;
    const r = (channel(color, 16) * a + 127) / 255;
    const g = (channel(color, 8) * a + 127) / 255;
    const b = (channel(color, 0) * a + 127) / 255;
    return a << 24 | r << 16 | g << 8 | b;
}

pub fn textWidth(text: []const u8, size: u16) i32 {
    var width: i32 = 0;
    var chars: Font.Chars = .{ .text = text };
    while (chars.next()) |_| width += Font.advance(size);
    return width;
}

fn normalizeAngle(a: f32) f32 {
    var r = @mod(a, math.tau);
    if (r < 0) r += math.tau;
    return r;
}

fn channel(c: Color, shift: u5) u8 {
    return @truncate(c >> shift);
}

fn lerp8(a: u8, b: u8, t: f32) u8 {
    const fa: f32 = @floatFromInt(a);
    const fb: f32 = @floatFromInt(b);
    return @intFromFloat(fa + (fb - fa) * t);
}

pub fn blend(fg: Color, bg: Color, coverage: f32) Color {
    const t = math.clamp(coverage, 0.0, 1.0);
    const r = lerp8(channel(bg, 16), channel(fg, 16), t);
    const g = lerp8(channel(bg, 8), channel(fg, 8), t);
    const b = lerp8(channel(bg, 0), channel(fg, 0), t);
    return (@as(Color, r) << 16) | (@as(Color, g) << 8) | b;
}

const testing = std.testing;

test "blend at zero coverage returns the background untouched" {
    try testing.expectEqual(@as(Color, 0x123456), blend(0xffffff, 0x123456, 0.0));
}

test "blend at full coverage returns the foreground untouched" {
    try testing.expectEqual(@as(Color, 0xabcdef), blend(0xabcdef, 0x000000, 1.0));
}

test "blend clamps coverage outside [0, 1]" {
    try testing.expectEqual(blend(0xffffff, 0x000000, 1.0), blend(0xffffff, 0x000000, 5.0));
    try testing.expectEqual(blend(0xffffff, 0x000000, 0.0), blend(0xffffff, 0x000000, -5.0));
}

test "glyphs are premultiplied: solid inside, blended at the edges" {
    const size = 48;
    var buf: [Font.advance(size) * Font.lineHeight(size)]u32 = undefined;
    const canvas: Canvas = .{ .pixels = &buf, .width = Font.advance(size), .height = Font.lineHeight(size) };
    canvas.clear();
    canvas.drawGlyph(0, 0, '*', 0xff0000, size);
    var solid: usize = 0;
    var blended: usize = 0;
    for (buf) |px| {
        if (px == 0) continue;
        try testing.expectEqual(px >> 24, (px >> 16) & 0xff);
        try testing.expectEqual(@as(u32, 0), px & 0xffff);
        if (px == 0xffff0000) solid += 1 else blended += 1;
    }
    try testing.expect(solid > 0 and blended > 0);
}

test "text is clipped to the canvas" {
    var buf: [40 * 20]u32 = undefined;
    const canvas: Canvas = .{ .pixels = &buf, .width = 40, .height = 20 };
    canvas.clear();
    canvas.drawText(-30, -20, "W@g#W@g#", 0xffffff, 48);
    try testing.expect(std.mem.indexOfNone(u32, &buf, &.{0}) != null);
}

test "textWidth is one advance per character, not per byte" {
    try testing.expectEqual(@as(i32, 0), textWidth("", 48));
    try testing.expectEqual(@as(i32, 24), textWidth("A", 48));
    try testing.expectEqual(@as(i32, 72), textWidth("l\u{f6}r", 48));
}
