const std = @import("std");
const posix = std.posix;
const system = std.posix.system;
const linux = std.os.linux;

const Bytes = []align(std.heap.page_size_min) u8;

pub fn memfd(name: [:0]const u8) !posix.fd_t {
    return posix.memfd_create(name, posix.MFD.CLOEXEC | posix.MFD.ALLOW_SEALING);
}

pub const Mapping = struct {
    fd: posix.fd_t,
    bytes: Bytes,

    pub fn create(name: [:0]const u8, size: usize) !Mapping {
        const fd = try memfd(name);
        errdefer _ = system.close(fd);
        return .map(fd, size);
    }

    /// Owns `fd` on success.
    pub fn map(fd: posix.fd_t, size: usize) !Mapping {
        switch (posix.errno(system.ftruncate(fd, @intCast(size)))) {
            .SUCCESS => {},
            else => |e| return posix.unexpectedErrno(e),
        }
        const bytes = try posix.mmap(null, size, .{ .READ = true, .WRITE = true }, .{ .TYPE = .SHARED }, fd, 0);
        return .{ .fd = fd, .bytes = bytes };
    }

    pub fn deinit(m: *Mapping) void {
        posix.munmap(m.bytes);
        _ = system.close(m.fd);
        m.* = undefined;
    }

    pub fn words(m: Mapping) []u32 {
        return std.mem.bytesAsSlice(u32, m.bytes);
    }

    /// Fixes the size for good.
    pub fn sealSize(m: Mapping) !void {
        const seals = linux.F.SEAL_SHRINK | linux.F.SEAL_GROW | linux.F.SEAL_SEAL;
        if (linux.errno(linux.fcntl(m.fd, linux.F.ADD_SEALS, seals)) != .SUCCESS) return error.SealFailed;
    }
};

pub fn view(fd: posix.fd_t, size: usize) ![]align(std.heap.page_size_min) const u32 {
    const seals = linux.fcntl(fd, linux.F.GET_SEALS, 0);
    if (linux.errno(seals) != .SUCCESS or seals & linux.F.SEAL_SHRINK == 0) return error.NotSealed;
    const end = linux.lseek(fd, 0, linux.SEEK.END);
    if (linux.errno(end) != .SUCCESS or end < size) return error.TooSmall;
    const bytes = try posix.mmap(null, size, .{ .READ = true }, .{ .TYPE = .SHARED }, fd, 0);
    return std.mem.bytesAsSlice(u32, bytes);
}

test "Mapping: zero-filled, writable, word view covers it" {
    var m = try Mapping.create("levee-test", 64);
    defer m.deinit();
    try std.testing.expectEqual(@as(usize, 16), m.words().len);
    for (m.words()) |w| try std.testing.expectEqual(@as(u32, 0), w);
    m.words()[3] = 0xdeadbeef;
    try std.testing.expectEqual(@as(u8, 0xef), m.bytes[12]);
}

test "view: shows the other side's writes, only once the size is sealed" {
    var m = try Mapping.create("levee-test", 64);
    defer m.deinit();
    try std.testing.expectError(error.NotSealed, view(m.fd, 64));
    try m.sealSize();
    try std.testing.expectError(error.TooSmall, view(m.fd, 68));
    const words = try view(m.fd, 64);
    defer posix.munmap(std.mem.sliceAsBytes(words));
    m.words()[5] = 7;
    try std.testing.expectEqual(@as(u32, 7), words[5]);
}
