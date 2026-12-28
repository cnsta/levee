const std = @import("std");
const posix = std.posix;
const linux = std.os.linux;
const c = @import("ctime");

const log = std.log.scoped(.clock);

pub fn format(out: []u8, fmt: []const u8, t: i64) []const u8 {
    if (fmt.len == 0) return out[0..0];
    var fmt_buf: [256:0]u8 = undefined;
    const fmt_z = std.fmt.bufPrintSentinel(&fmt_buf, "{s}", .{fmt}, 0) catch return out[0..0];
    const tt: c.time_t = @intCast(t);
    var tm: c.struct_tm = undefined;
    if (c.localtime_r(&tt, &tm) == null) return out[0..0];
    return out[0..c.strftime(out.ptr, out.len, fmt_z.ptr, &tm)];
}

pub fn init() void {
    c.tzset();
}

pub fn perSecond(fmt: []const u8) bool {
    var i: usize = 0;
    while (i < fmt.len) : (i += 1) {
        if (fmt[i] != '%') continue;
        i += 1;
        while (i < fmt.len and std.mem.indexOfScalar(u8, "_-0^#EO123456789", fmt[i]) != null) i += 1;
        if (i < fmt.len and std.mem.indexOfScalar(u8, "STsrcX+", fmt[i]) != null) return true;
    }
    return false;
}

pub fn nextBoundary(t: i64, per_second: bool) i64 {
    if (per_second) return t + 1;
    return (@divFloor(t, 60) + 1) * 60;
}

pub fn now() i64 {
    var ts: linux.timespec = undefined;
    return if (linux.errno(linux.clock_gettime(.REALTIME, &ts)) == .SUCCESS) @intCast(ts.sec) else @intCast(c.time(null));
}

pub const Timer = struct {
    fd: posix.fd_t,

    pub fn init() !Timer {
        const rc = linux.timerfd_create(.REALTIME, .{ .CLOEXEC = true, .NONBLOCK = true });
        switch (linux.errno(rc)) {
            .SUCCESS => return .{ .fd = @intCast(rc) },
            else => |e| return posix.unexpectedErrno(e),
        }
    }

    pub fn deinit(t: Timer) void {
        _ = linux.close(t.fd);
    }

    pub fn arm(t: Timer, at: i64) void {
        const spec: linux.itimerspec = .{
            .it_interval = .{ .sec = 0, .nsec = 0 },
            .it_value = .{ .sec = @intCast(at), .nsec = 0 },
        };
        switch (linux.errno(linux.timerfd_settime(t.fd, .{ .ABSTIME = true, .CANCEL_ON_SET = true }, &spec, null))) {
            .SUCCESS => {},
            else => |e| log.err("failed to arm the clock timer: E{s}", .{@tagName(e)}),
        }
    }

    pub fn acknowledge(t: Timer) void {
        var expirations: u64 = undefined;
        _ = linux.read(t.fd, @ptrCast(&expirations), @sizeOf(u64));
    }
};

const testing = std.testing;

test "format: strftime in the local zone, empty format gives nothing" {
    init();
    var buf: [64]u8 = undefined;
    // 2001-09-09 01:46:40 UTC: the year and the seconds hold in every zone.
    try testing.expectEqualStrings("2001", format(&buf, "%Y", 1_000_000_000));
    try testing.expectEqualStrings("40", format(&buf, "%S", 1_000_000_000));
    try testing.expectEqualStrings("", format(&buf, "", 1_000_000_000));
    try testing.expectEqualStrings("", format(buf[0..2], "%Y", 1_000_000_000));
}

test "perSecond: only formats that show seconds tick every second" {
    try testing.expect(!perSecond("%H:%M"));
    try testing.expect(!perSecond("%A %d %B"));
    try testing.expect(!perSecond("100%% %M"));
    try testing.expect(perSecond("%H:%M:%S"));
    try testing.expect(perSecond("%T"));
    try testing.expect(perSecond("%-S"));
    try testing.expect(perSecond("%OS"));
}

test "nextBoundary: next minute, or next second" {
    try testing.expectEqual(@as(i64, 120), nextBoundary(60, false));
    try testing.expectEqual(@as(i64, 120), nextBoundary(119, false));
    try testing.expectEqual(@as(i64, 61), nextBoundary(60, true));
    try testing.expectEqual(@as(i64, 0), nextBoundary(-1, false));
}

test "Timer: arms in the past and fires at once" {
    const t = try Timer.init();
    defer t.deinit();
    t.arm(1);
    var fds = [_]posix.pollfd{.{ .fd = t.fd, .events = posix.POLL.IN, .revents = 0 }};
    try testing.expectEqual(@as(usize, 1), try posix.poll(&fds, 1000));
    t.acknowledge();
}

test "now is never behind the timer that just fired" {
    const t = try Timer.init();
    defer t.deinit();
    const at = now() + 1;
    t.arm(at);
    var fds = [_]posix.pollfd{.{ .fd = t.fd, .events = posix.POLL.IN, .revents = 0 }};
    try testing.expectEqual(@as(usize, 1), try posix.poll(&fds, 2000));
    try testing.expect(now() >= at);
}
