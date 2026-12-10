const std = @import("std");
const posix = std.posix;
const system = std.posix.system;

pub const Mapping = struct {
    fd: posix.fd_t,
    bytes: []align(std.heap.page_size_min) u8,

    pub fn create(name: [:0]const u8, size: usize) !Mapping {
        const fd = try posix.memfd_create(name, posix.MFD.CLOEXEC);
        errdefer _ = system.close(fd);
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
};

test "Mapping: zero-filled, writable, word view covers it" {
    var m = try Mapping.create("levee-test", 64);
    defer m.deinit();
    try std.testing.expectEqual(@as(usize, 16), m.words().len);
    for (m.words()) |w| try std.testing.expectEqual(@as(u32, 0), w);
    m.words()[3] = 0xdeadbeef;
    try std.testing.expectEqual(@as(u8, 0xef), m.bytes[12]);
}
