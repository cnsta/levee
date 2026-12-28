const std = @import("std");
const posix = std.posix;
const linux = std.os.linux;

/// The name in `ps` and `pgrep -x`, cut to 15 bytes.
pub fn setName(name: [*:0]const u8) void {
    _ = linux.prctl(@backingInt(linux.PR.SET_NAME), @intFromPtr(name), 0, 0, 0);
}

/// The name that exec() gives a program at `path`.
pub fn setNameAfter(path: [:0]const u8) void {
    setName(path[path.len - std.fs.path.basename(path).len ..].ptr);
}

/// Closes everything but stdin, stdout, stderr and `keep`, which become 3, 4 and so on.
pub fn keepOnly(keep: []const posix.fd_t) void {
    var high: [4]posix.fd_t = undefined;
    // Out of the way first, so no target is still a source.
    for (keep, high[0..keep.len]) |fd, *h| h.* = @intCast(@as(isize, @bitCast(linux.fcntl(fd, linux.F.DUPFD_CLOEXEC, 64))));
    for (high[0..keep.len], 3..) |h, fd| _ = linux.dup3(h, @intCast(fd), @bitCast(linux.O{ .CLOEXEC = true }));
    _ = linux.close_range(@intCast(3 + keep.len), std.math.maxInt(linux.fd_t), .{ .UNSHARE = false, .CLOEXEC = false });
}

pub fn dieSoon() void {
    _ = std.c.alarm(5);
}

pub fn setCloexec(fd: posix.fd_t, on: bool) void {
    _ = linux.fcntl(fd, linux.F.SETFD, @intFromBool(on)); // FD_CLOEXEC = 1
}

test "keepOnly: moves the fds to 3 and up, closes the rest" {
    var fds: [2]posix.fd_t = undefined;
    var extra: [2]posix.fd_t = undefined;
    try std.testing.expectEqual(.SUCCESS, linux.errno(linux.pipe2(&extra, .{})));
    try std.testing.expectEqual(.SUCCESS, linux.errno(linux.pipe2(&fds, .{})));

    const rc = std.c.fork();
    if (rc == 0) {
        // Swapped: 3 may be a source of the other one.
        keepOnly(&.{ fds[1], fds[0] });
        _ = linux.write(3, "x", 1);
        var byte: [1]u8 = undefined;
        const ok = linux.read(4, &byte, 1) == 1 and byte[0] == 'x' and
            linux.errno(linux.fcntl(5, linux.F.GETFD, 0)) == .BADF and
            linux.fcntl(3, linux.F.GETFD, 0) == linux.FD_CLOEXEC;
        std.c._exit(if (ok) 0 else 1);
    }
    var status: c_int = undefined;
    _ = std.c.waitpid(rc, &status, 0);
    try std.testing.expectEqual(0, status);
    for (fds ++ extra) |fd| _ = linux.close(fd);
}
