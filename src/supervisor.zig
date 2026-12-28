const std = @import("std");
const posix = std.posix;
const linux = std.os.linux;
const system = posix.system;

const proc = @import("proc.zig");

const log = std.log.scoped(.guard);

const restart_env = "LEVEE_RESTARTED";

pub const Exit = struct {
    pub const cannot_lock = 3;
    pub const denied = 4;
};

const max_failures = 5;

extern fn setenv(name: [*:0]const u8, value: [*:0]const u8, overwrite: c_int) c_int;

pub const Command = struct {
    argv: [*:null]const ?[*:0]const u8,
    cwd: [*:0]const u8,
};

pub const Links = struct {
    /// An eventfd that counts what happened, read by the guard.
    events: posix.fd_t,
    /// Lets the process that was started with -fork-on-lock exit.
    launcher: ?posix.fd_t = null,

    const locked: u64 = 1;
    const unlocked: u64 = 1 << 32;

    pub fn reportLocked(links: *Links) void {
        links.add(locked);
        const fd = links.launcher orelse return;
        _ = linux.write(fd, "\n", 1);
        _ = linux.close(fd);
        links.launcher = null;
        // don't keep some other filesystem busy, not worth aborting the lock over.
        _ = linux.chdir("/");
    }

    pub fn reportUnlocked(links: Links) void {
        links.add(unlocked);
    }

    fn add(links: Links, event: u64) void {
        _ = linux.write(links.events, std.mem.asBytes(&event), @sizeOf(u64));
    }
};

/// The links of a levee that its guard started, null for one that a user did.
pub fn inherited() ?Links {
    const value = std.c.getenv(restart_env) orelse return null;
    const count = std.fmt.parseUnsigned(u8, std.mem.span(value), 10) catch 0;
    if (count < 1 or count > 2) return null;
    // Not for what on_black and on_wake start. Never unsetenv(): it moves the
    // entries that std has a slice of, and the next log line panics.
    value[0] = '0';
    for (0..count) |i| proc.setCloexec(@intCast(3 + i), true);
    return .{ .events = 3, .launcher = if (count == 2) 4 else null };
}

/// Returns in the locker only, before it has a password. Null: it runs without a
/// guard, which is still better than not locking.
pub fn split(command: Command, background: bool) ?Links {
    const rc = linux.eventfd(0, linux.EFD.CLOEXEC | linux.EFD.NONBLOCK);
    if (linux.errno(rc) != .SUCCESS) return unguarded(linux.errno(rc));
    var links: Links = .{ .events = @intCast(rc) };

    if (background) {
        var pipe: [2]posix.fd_t = undefined;
        const made = linux.errno(linux.pipe2(&pipe, .{ .CLOEXEC = true }));
        if (made != .SUCCESS) return unguarded(made);
        const pid = system.fork();
        if (posix.errno(pid) != .SUCCESS) return unguarded(posix.errno(pid));
        if (pid != 0) waitLocked(pipe[0]);

        _ = system.close(pipe[0]);
        links.launcher = pipe[1];
        // can't fail: the child of a fork() is never a process group leader.
        _ = system.setsid();
    }

    const pid = system.fork();
    if (posix.errno(pid) != .SUCCESS) {
        _ = unguarded(posix.errno(pid));
        return links;
    }
    if (pid != 0) guard(command, @intCast(pid), links);
    return links;
}

fn unguarded(err: posix.E) ?Links {
    log.err("cannot start levee's guard: E{t}, a crash would leave the session locked", .{err});
    return null;
}

/// `swayidle -w` waits for this process.
fn waitLocked(fd: posix.fd_t) noreturn {
    proc.keepOnly(&.{fd});
    var byte: [1]u8 = undefined;
    while (true) {
        const rc = linux.read(3, &byte, 1);
        if (linux.errno(rc) == .INTR) continue;
        // Nothing to read: the guard gave up before the session was locked.
        std.c._exit(if (rc == 1) 0 else 1);
    }
}

fn guard(command: Command, first: posix.pid_t, links: Links) noreturn {
    proc.setName("levee-guard");
    if (links.launcher) |fd| proc.keepOnly(&.{ links.events, fd }) else proc.keepOnly(&.{links.events});
    _ = linux.chdir("/");

    var policy: Policy = .{};
    var launcher = links.launcher != null;
    var pid = first;
    while (true) {
        const status = wait(pid);
        const events = readEvents(3);
        const delay_ms = switch (policy.next(status, events)) {
            .exit => |code| std.c._exit(code),
            .restart => |ms| ms,
        };
        log.err("levee died (wait status 0x{x}), starting it again", .{status});
        // It read the news and exited: writing to it again is a SIGPIPE.
        if (policy.locked and launcher) {
            _ = linux.close(4);
            launcher = false;
        }
        _ = setenv(restart_env, if (launcher) "2" else "1", 1);

        sleepMs(delay_ms);
        pid = while (true) break spawn(command, launcher) orelse {
            sleepMs(1000);
            continue;
        };
    }
}

/// What to do about a levee that is gone.
const Policy = struct {
    /// The session has been locked, so somebody has to be able to unlock it.
    locked: bool = false,
    restarts: u32 = 0,
    failures: u32 = 0,

    const Action = union(enum) { exit: u8, restart: u32 };

    fn next(p: *Policy, status: u32, events: u64) Action {
        if (events >= Links.unlocked) return .{ .exit = 0 };
        if (events >= Links.locked) {
            p.locked = true;
            p.failures = 0;
        }

        const code: ?u8 = if (linux.W.IFEXITED(status)) linux.W.EXITSTATUS(status) else null;
        if (code == 0) return .{ .exit = 0 };
        if (code == Exit.cannot_lock) return .{ .exit = 1 };
        const denied = code == Exit.denied;
        if (denied and p.restarts == 0) return .{ .exit = 1 };
        if (denied or !p.locked) {
            p.failures += 1;
            if (p.failures > max_failures) return .{ .exit = 1 };
        }

        defer p.restarts +|= 1;
        // The compositor needs a moment to see that the old one is gone.
        return .{ .restart = if (p.restarts == 0) 100 else 1000 };
    }
};

fn wait(pid: posix.pid_t) u32 {
    var status: c_int = 0;
    while (true) {
        const rc = system.waitpid(pid, &status, 0);
        if (rc == pid) return @bitCast(status);
        if (posix.errno(rc) != .INTR) std.c._exit(1);
    }
}

fn readEvents(fd: posix.fd_t) u64 {
    var value: u64 = 0;
    const rc = linux.read(fd, std.mem.asBytes(&value), @sizeOf(u64));
    return if (linux.errno(rc) == .SUCCESS) value else 0;
}

fn spawn(command: Command, launcher: bool) ?posix.pid_t {
    const pid = system.fork();
    if (posix.errno(pid) != .SUCCESS) return null;
    if (pid != 0) return @intCast(pid);

    proc.setCloexec(3, false);
    if (launcher) proc.setCloexec(4, false);
    _ = linux.chdir(command.cwd);
    _ = std.c.execve("/proc/self/exe", command.argv, std.c.environ);
    std.c._exit(127);
}

fn sleepMs(ms: u32) void {
    _ = std.c.nanosleep(&.{ .sec = ms / 1000, .nsec = (ms % 1000) * std.time.ns_per_ms }, null);
}

const testing = std.testing;

const segv: u32 = @backingInt(posix.SIG.SEGV);

fn exited(code: u32) u32 {
    return code << 8;
}

test "Policy: a crash while locked is always restarted, a second apart" {
    var p: Policy = .{};
    try testing.expectEqual(Policy.Action{ .restart = 100 }, p.next(segv, Links.locked));
    for (0..50) |_| try testing.expectEqual(Policy.Action{ .restart = 1000 }, p.next(segv, 0));
    try testing.expectEqual(Policy.Action{ .restart = 1000 }, p.next(exited(1), 0));
    try testing.expectEqual(Policy.Action{ .restart = 1000 }, p.next(segv | 0x80, 0)); // dumped core
    try testing.expectEqual(Policy.Action{ .exit = 0 }, p.next(exited(0), Links.locked + Links.unlocked));
}

test "Policy: a crash after the unlock doesn't lock again" {
    var p: Policy = .{};
    try testing.expectEqual(Policy.Action{ .exit = 0 }, p.next(segv, Links.locked + Links.unlocked));
}

test "Policy: gives up without a session to lock, or on another locker" {
    var none: Policy = .{};
    try testing.expectEqual(Policy.Action{ .exit = 1 }, none.next(exited(Exit.cannot_lock), 0));
    var other: Policy = .{};
    try testing.expectEqual(Policy.Action{ .exit = 1 }, other.next(exited(Exit.denied), 0));

    var never: Policy = .{};
    for (0..max_failures) |_| try testing.expect(never.next(segv, 0) == .restart);
    try testing.expectEqual(Policy.Action{ .exit = 1 }, never.next(segv, 0));

    // The compositor may need longer to drop the dead one.
    var slow: Policy = .{};
    _ = slow.next(segv, Links.locked);
    for (0..max_failures) |_| try testing.expect(slow.next(exited(Exit.denied), 0) == .restart);
    try testing.expectEqual(Policy.Action{ .exit = 1 }, slow.next(exited(Exit.denied), 0));
}

test "Links: the guard sees what was reported before a crash" {
    var links: Links = .{ .events = @intCast(linux.eventfd(0, linux.EFD.CLOEXEC | linux.EFD.NONBLOCK)) };
    defer _ = linux.close(links.events);
    try testing.expectEqual(0, readEvents(links.events));
    links.reportLocked();
    links.reportUnlocked();
    try testing.expectEqual(Links.locked + Links.unlocked, readEvents(links.events));
}
