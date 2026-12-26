const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const scanner = @import("wayland").Scanner.create(b, .{});

    scanner.addCustomProtocol(b.path("protocol/ext-session-lock-v1.xml"));
    scanner.addSystemProtocol("staging/ext-idle-notify/ext-idle-notify-v1.xml");
    scanner.addSystemProtocol("staging/single-pixel-buffer/single-pixel-buffer-v1.xml");
    scanner.addSystemProtocol("stable/viewporter/viewporter.xml");

    scanner.generate("wl_compositor", 4);
    scanner.generate("wl_subcompositor", 1);
    scanner.generate("wl_shm", 1);
    scanner.generate("wl_seat", 7);
    scanner.generate("wl_output", 4);
    scanner.generate("ext_session_lock_manager_v1", 1);
    scanner.generate("ext_idle_notifier_v1", 1);
    scanner.generate("wp_single_pixel_buffer_manager_v1", 1);
    scanner.generate("wp_viewporter", 1);

    const wayland = b.createModule(.{ .root_source_file = scanner.result });
    const xkbcommon = b.dependency("xkbcommon", .{}).module("xkbcommon");
    const zigimg = b.dependency("zigimg", .{}).module("zigimg");

    const pam = b.addTranslateC(.{
        .root_source_file = b.path("src/pam.h"),
        .optimize = optimize,
        .target = target,
        .link_libc = true,
    });
    addNixIncludePaths(b, pam);

    const vpx = b.addTranslateC(.{
        .root_source_file = b.path("src/vpx.h"),
        .optimize = optimize,
        .target = target,
        .link_libc = true,
    });
    addNixIncludePaths(b, vpx);

    const ctime = b.addTranslateC(.{
        .root_source_file = b.path("src/time.h"),
        .optimize = optimize,
        .target = target,
        .link_libc = true,
    });
    addNixIncludePaths(b, ctime);

    const test_auth = b.option(
        bool,
        "test-auth",
        "Also build levee-test-auth, which accepts only the password 'levee-test' " ++
            "instead of asking PAM. For nested test sessions only, never install it.",
    ) orelse false;

    const deps: Deps = .{
        .wayland = wayland,
        .xkbcommon = xkbcommon,
        .zigimg = zigimg,
        .pam = pam.createModule(),
        .vpx = vpx.createModule(),
        .ctime = ctime.createModule(),
    };

    const exe = addLevee(b, "levee", target, optimize, deps, false);
    b.installArtifact(exe);
    if (test_auth) b.installArtifact(addLevee(b, "levee-test-auth", target, optimize, deps, true));

    b.installLibFile("pam.d/levee", "pam.d/levee");
    b.installFile("src/render/OFL.txt", "share/licenses/levee/OFL.txt");

    const test_step = b.step("test", "Run unit tests");
    const tests = b.addTest(.{ .root_module = exe.root_module });
    test_step.dependOn(&b.addRunArtifact(tests).step);
}

const Deps = struct {
    wayland: *std.Build.Module,
    xkbcommon: *std.Build.Module,
    zigimg: *std.Build.Module,
    pam: *std.Build.Module,
    vpx: *std.Build.Module,
    ctime: *std.Build.Module,
};

fn addLevee(
    b: *std.Build,
    name: []const u8,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    deps: Deps,
    test_auth: bool,
) *std.Build.Step.Compile {
    const options = b.addOptions();
    options.addOption(bool, "test_auth", test_auth);

    const exe = b.addExecutable(.{
        .name = name,
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
            .imports = &.{
                .{ .name = "wayland", .module = deps.wayland },
                .{ .name = "xkbcommon", .module = deps.xkbcommon },
                .{ .name = "zigimg", .module = deps.zigimg },
                .{ .name = "pam", .module = deps.pam },
                .{ .name = "vpx", .module = deps.vpx },
                .{ .name = "ctime", .module = deps.ctime },
                .{ .name = "build_options", .module = options.createModule() },
            },
        }),
    });

    exe.root_module.addAnonymousImport("example_config", .{ .root_source_file = b.path("example-config.zon") });

    exe.root_module.linkSystemLibrary("wayland-client", .{});
    exe.root_module.linkSystemLibrary("xkbcommon", .{});
    exe.root_module.linkSystemLibrary("pam", .{});
    exe.root_module.linkSystemLibrary("vpx", .{});
    return exe;
}

fn addNixIncludePaths(b: *std.Build, tc: *std.Build.Step.TranslateC) void {
    const cflags = b.graph.environ_map.get("NIX_CFLAGS_COMPILE") orelse return;
    var it = std.mem.tokenizeScalar(u8, cflags, ' ');
    while (it.next()) |tok| {
        if (std.mem.eql(u8, tok, "-isystem")) {
            if (it.next()) |path| tc.addSystemIncludePath(.{ .cwd_relative = path });
        }
    }
}
