const Decoder = @This();

const std = @import("std");
const mem = std.mem;
const posix = std.posix;
const linux = std.os.linux;
const system = posix.system;

const background = @import("background.zig");
const image = @import("image.zig");
const proc = @import("proc.zig");
const shm = @import("shm.zig");

const log = std.log.scoped(.decoder);

const max_file_bytes: usize = 512 * 1024 * 1024;

fd: posix.fd_t,
memfd: posix.fd_t,
pid: posix.pid_t,

pub fn start(gpa: mem.Allocator, path: []const u8) !Decoder {
    const path_z = try gpa.dupeSentinel(u8, path, 0);
    defer gpa.free(path_z);
    const memfd = try shm.memfd("levee-background");
    errdefer _ = linux.close(memfd);
    var fds: [2]posix.fd_t = undefined;
    switch (linux.errno(linux.socketpair(linux.AF.UNIX, linux.SOCK.SEQPACKET | linux.SOCK.CLOEXEC, 0, &fds))) {
        .SUCCESS => {},
        else => |e| return posix.unexpectedErrno(e),
    }
    defer _ = linux.close(fds[1]);
    errdefer _ = linux.close(fds[0]);

    const parent = linux.getpid();
    const pid = system.fork();
    switch (posix.errno(pid)) {
        .SUCCESS => {},
        else => |e| return posix.unexpectedErrno(e),
    }
    if (pid == 0) {
        proc.setName("levee-decoder");
        proc.keepOnly(&.{ fds[1], memfd });
        run(gpa, path_z, parent);
    }
    return .{ .fd = fds[0], .memfd = memfd, .pid = @intCast(pid) };
}

/// Doesn't wait for a decoder that hangs.
pub fn stop(d: *Decoder) void {
    _ = system.kill(d.pid, posix.SIG.KILL);
    var status: c_int = undefined;
    while (posix.errno(system.waitpid(d.pid, &status, 0)) == .INTR) {}
    _ = linux.close(d.fd);
    _ = linux.close(d.memfd);
    d.* = undefined;
}

pub fn request(d: Decoder, frame: background.Frame) !void {
    try send(d.fd, frame, linux.MSG.DONTWAIT);
}

/// Null: nothing there yet.
pub fn receive(d: Decoder, comptime T: type) !?T {
    return recv(d.fd, T, linux.MSG.DONTWAIT);
}

fn send(fd: posix.fd_t, message: anytype, flags: u32) !void {
    const bytes = mem.asBytes(&message);
    const rc = linux.sendto(fd, bytes, bytes.len, flags | linux.MSG.NOSIGNAL, null, 0);
    if (linux.errno(rc) != .SUCCESS) return error.Gone;
}

fn recv(fd: posix.fd_t, comptime T: type, flags: u32) !?T {
    var message: T = undefined;
    // TRUNC: the length that was sent.
    const rc = linux.recvfrom(fd, mem.asBytes(&message), @sizeOf(T), flags | linux.MSG.TRUNC, null, null);
    switch (linux.errno(rc)) {
        .SUCCESS => {},
        .AGAIN, .INTR => return null,
        else => return error.Gone,
    }
    if (rc == 0) return error.Gone;
    if (rc != @sizeOf(T)) return error.BadDecoder;
    return message;
}

// --- in the decoder

const socket = 3;
const shared = 4;

fn run(gpa: mem.Allocator, path: [*:0]const u8, parent: posix.pid_t) noreturn {
    _ = linux.prctl(@backingInt(linux.PR.SET_PDEATHSIG), @backingInt(posix.SIG.KILL), 0, 0, 0);
    if (linux.getppid() != parent) std.c._exit(1); // it died before that

    serve(gpa, path) catch |err| {
        log.warn("cannot show {s}: {s}", .{ path, @errorName(err) });
        std.c._exit(1);
    };
    std.c._exit(0);
}

fn serve(gpa: mem.Allocator, path: [*:0]const u8) !void {
    const bytes = try openFile(path);
    try confine();

    const decoded = try image.load(gpa, bytes, shared);
    try decoded.mapping.sealSize();
    try send(socket, decoded.info, 0);
    if (decoded.video == null) return;

    while (true) {
        const want = recv(socket, background.Frame, 0) catch |err| switch (err) {
            error.Gone => return,
            else => |e| return e,
        } orelse continue;
        try decoded.decode(want);
        try send(socket, want, 0);
    }
}

fn openFile(path: [*:0]const u8) ![]const u8 {
    // NONBLOCK: a FIFO would wait for a writer.
    const rc = linux.open(path, .{ .ACCMODE = .RDONLY, .CLOEXEC = true, .NONBLOCK = true }, 0);
    switch (linux.errno(rc)) {
        .SUCCESS => {},
        .NOENT => return error.FileNotFound,
        .ACCES => return error.AccessDenied,
        else => |e| return posix.unexpectedErrno(e),
    }
    const fd: posix.fd_t = @intCast(rc);
    const size = linux.lseek(fd, 0, linux.SEEK.END);
    if (linux.errno(size) != .SUCCESS) return error.NotAFile;
    if (size == 0) return error.EmptyFile;
    if (size > max_file_bytes) return error.FileTooBig;
    // Private and never written: pages of a video come and go with the cache.
    return posix.mmap(null, size, .{ .READ = true }, .{ .TYPE = .PRIVATE }, fd, 0) catch error.NotAFile;
}

/// Whatever a broken file makes of this process, it can't open a file or a
/// socket, start a program or leave a core dump.
fn confine() !void {
    _ = try posix.prctl(.SET_NO_NEW_PRIVS, .{ 1, 0, 0, 0 });
    _ = try posix.prctl(.SET_DUMPABLE, .{0});
    try posix.setrlimit(.NOFILE, .{ .cur = 0, .max = 0 });
    try posix.setrlimit(.NPROC, .{ .cur = 0, .max = 0 });
}

const testing = std.testing;

/// Waits for an answer, which a fuzzed file may take a while for.
fn await(d: Decoder, comptime T: type) !T {
    while (true) {
        var fds = [_]posix.pollfd{.{ .fd = d.fd, .events = posix.POLL.IN, .revents = 0 }};
        if (try posix.poll(&fds, 10_000) == 0) return error.Timeout;
        if (try d.receive(T)) |message| return message;
    }
}

const TestFile = struct {
    tmp: testing.TmpDir,
    path: [std.fs.max_path_bytes]u8 = undefined,

    fn init() TestFile {
        return .{ .tmp = testing.tmpDir(.{}) };
    }

    fn start(f: *TestFile, bytes: []const u8) !Decoder {
        try f.tmp.dir.writeFile(testing.io, .{ .sub_path = "picture", .data = bytes });
        const n = try f.tmp.dir.realPathFile(testing.io, "picture", &f.path);
        return Decoder.start(testing.allocator, f.path[0..n]);
    }
};

test "a gif arrives whole, a video one frame at a time" {
    var file: TestFile = .init();
    defer file.tmp.cleanup();
    {
        var d = try file.start(@embedFile("assets/test.gif"));
        defer d.stop();
        var bg = try background.Background.open(testing.allocator, try await(d, background.Info), d.memfd);
        defer bg.deinit(testing.allocator);
        try testing.expect(bg.isAnimated() and !bg.isVideo());
        try testing.expect(!mem.eql(u32, bg.picture(0).pixels, bg.picture(1).pixels));
        try testing.expectError(error.Gone, await(d, background.Frame));
    }
    var d = try file.start(@embedFile("assets/test.mp4"));
    defer d.stop();
    var bg = try background.Background.open(testing.allocator, try await(d, background.Info), d.memfd);
    defer bg.deinit(testing.allocator);
    try testing.expect(bg.isVideo());
    try testing.expectEqual(null, try d.receive(background.Frame));

    const want: background.Frame = .{ .index = 3, .slot = 1 };
    try d.request(want);
    try testing.expectEqual(want, try await(d, background.Frame));
    try testing.expect(!mem.eql(u32, bg.picture(0).pixels, bg.picture(1).pixels));
}

test "no picture: the decoder is gone, levee isn't" {
    var file: TestFile = .init();
    defer file.tmp.cleanup();
    for ([_][]const u8{ "", "not a picture", "\x00\x00\x00\x08ftyp" }) |bytes| {
        var d = try file.start(bytes);
        defer d.stop();
        try testing.expectError(error.Gone, await(d, background.Info));
    }
    var missing = try Decoder.start(testing.allocator, "/nonexistent/picture");
    defer missing.stop();
    try testing.expectError(error.Gone, await(missing, background.Info));
}

test "stop doesn't wait for a decoder that is stuck" {
    var file: TestFile = .init();
    defer file.tmp.cleanup();
    var d = try file.start(@embedFile("assets/test.mp4"));
    _ = try await(d, background.Info);
    _ = system.kill(d.pid, posix.SIG.STOP);
    d.stop();
}

test "a decoder can't open anything" {
    const pid = system.fork();
    if (pid == 0) {
        confine() catch std.c._exit(2);
        const opened = linux.errno(linux.open("/dev/null", .{}, 0)) == .SUCCESS or
            linux.errno(linux.socket(linux.AF.UNIX, linux.SOCK.STREAM, 0)) == .SUCCESS;
        std.c._exit(@intFromBool(opened));
    }
    var status: c_int = undefined;
    _ = system.waitpid(pid, &status, 0);
    try testing.expectEqual(0, status);
}

test "broken files: a checked picture or none, never more" {
    var file: TestFile = .init();
    defer file.tmp.cleanup();

    // A decoder that panics says so.
    const stderr = linux.dup(2);
    const null_fd = linux.open("/dev/null", .{ .ACCMODE = .WRONLY }, 0);
    _ = linux.dup2(@intCast(null_fd), 2);
    defer {
        _ = linux.dup2(@intCast(stderr), 2);
        _ = linux.close(@intCast(stderr));
        _ = linux.close(@intCast(null_fd));
    }

    var prng: std.Random.DefaultPrng = .init(0x1eee);
    const random = prng.random();
    for ([_][]const u8{ @embedFile("assets/test.gif"), @embedFile("assets/test.mp4") }) |original| {
        const bytes = try testing.allocator.dupe(u8, original);
        defer testing.allocator.free(bytes);
        for (0..150) |_| {
            @memcpy(bytes, original);
            // Mostly in the headers, where the sizes are.
            for (0..random.intRangeAtMost(usize, 1, 6)) |_| {
                const end = if (random.boolean()) @min(bytes.len, 1024) else bytes.len;
                bytes[random.uintLessThan(usize, end)] = random.int(u8);
            }
            const len = if (random.uintLessThan(u8, 8) == 0) random.uintAtMost(usize, bytes.len) else bytes.len;

            var d = try file.start(bytes[0..len]);
            defer d.stop();
            const info = await(d, background.Info) catch |err| switch (err) {
                error.Gone => continue,
                else => |e| return e,
            };
            var bg = try background.Background.open(testing.allocator, info, d.memfd);
            defer bg.deinit(testing.allocator);
            var sum: u32 = 0;
            for (0..info.slots) |slot| for (bg.picture(slot).pixels) |px| {
                sum +%= px;
            };
            mem.doNotOptimizeAway(sum);
            if (!bg.isVideo()) continue;
            for (1..@min(info.frames, 8)) |i| {
                const want: background.Frame = .{ .index = @intCast(i), .slot = @intCast(i % info.slots) };
                d.request(want) catch break;
                try testing.expectEqual(want, await(d, background.Frame) catch |err| switch (err) {
                    error.Gone => break,
                    else => |e| return e,
                });
            }
        }
    }
}
