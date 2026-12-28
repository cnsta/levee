const Lock = @This();

const std = @import("std");
const assert = std.debug.assert;
const log = std.log;
const mem = std.mem;
const posix = std.posix;
const system = std.posix.system;
const process = std.process;
const fatal = process.fatal;

const build_options = @import("build_options");
const wayland = @import("wayland");
const wl = wayland.client.wl;
const ext = wayland.client.ext;
const wp = wayland.client.wp;

const xkb = @import("xkbcommon");

const auth = @import("auth.zig");
const Secret = @import("Secret.zig");
const Output = @import("Output.zig");
const Seat = @import("Seat.zig");
const Font = @import("render/font.zig");
const list = @import("util/list.zig");
const bgimg = @import("background.zig");
const shm_mem = @import("shm.zig");
const Fade = @import("fade.zig").Fade;
const command = @import("command.zig");
const Decoder = @import("decoder.zig");
const supervisor = @import("supervisor.zig");
const spin = @import("spinner.zig");
const rej = @import("reject.zig");
const clock = @import("clock.zig");
const gfx = @import("render.zig");

pub const Color = enum { init, input, input_alt, verifying, fail };

pub const Options = struct {
    ready_fd: ?posix.fd_t = null,
    guard: ?supervisor.Links = null,
    restarted: bool = false,
    ignore_empty_password: bool,
    init_color: u24,
    input_color: u24,
    input_alt_color: u24,
    verifying_color: u24,
    fail_color: u24,
    image_path: ?[]const u8,
    image_mode: bgimg.Mode,
    fade_end_s: u32,
    fade_duration_s: u32,
    on_black: []const []const u8,
    on_wake: []const []const u8,
    clock_time: []const u8,
    clock_date: []const u8,
    clock_color: u24,
};

gpa: mem.Allocator,
username: []const u8,
options: Options,

state: enum {
    initializing,
    locking,
    locked,
    unlocking,
    exiting,
} = .initializing,

color: Color = .init,
caps_lock: bool = false,
secret: Secret,
in_flight: ?auth.Attempt = null,
submit_queued: bool = false,
last_key_ms: i64 = 0,
io: std.Io,
decoder: ?Decoder = null,
background: ?bgimg.Background = null,
playback: bgimg.Playback = .{},
bg_slot: usize = 0,
ahead: ?struct { frame: bgimg.Frame, ready: bool = false } = null,
bg_pool: ?*wl.ShmPool = null,
bg_buffers: []BgBuffer = &.{},
fade: ?Fade = null,
blanked: bool = false,
spinner: spin.Spinner = .{},
spinner_buffers: [spin.frames.len]?*wl.Buffer = @splat(null),
spinner_count: u32 = 0,
reject: rej.Reject = .{},
reject_buffers: [rej.frame_count]?*wl.Buffer = @splat(null),

clock_timer: ?clock.Timer = null,
clock_buffer: ?*wl.Buffer = null,
clock_width: u31 = 0,
clock_center: i32 = 0,

pollfds: [4]posix.pollfd,

display: *wl.Display,
compositor: ?*wl.Compositor = null,
subcompositor: ?*wl.Subcompositor = null,
shm: ?*wl.Shm = null,
session_lock_manager: ?*ext.SessionLockManagerV1 = null,
session_lock: ?*ext.SessionLockV1 = null,
idle_notifier: ?*ext.IdleNotifierV1 = null,
single_pixel: ?*wp.SinglePixelBufferManagerV1 = null,
viewporter: ?*wp.Viewporter = null,

seats: wl.list.Head(Seat, .link),
outputs: wl.list.Head(Output, .link),

xkb_context: *xkb.Context,

pub fn run(gpa: mem.Allocator, io: std.Io, username: []const u8, options: Options) !void {
    // Before there is a password or a Wayland connection to inherit.
    const decoder: ?Decoder = if (options.image_path) |path| Decoder.start(gpa, path) catch |err| blk: {
        log.err("failed to start the background decoder: {s} (using the solid background color instead)", .{@errorName(err)});
        break :blk null;
    } else null;

    var lock: Lock = .{
        .gpa = gpa,
        .username = username,
        .options = options,
        .secret = .{},
        .pollfds = undefined,
        .display = wl.Display.connect(null) catch |err| {
            cannotLock("failed to connect to a wayland compositor: {s}", .{@errorName(err)});
        },
        .seats = undefined,
        .outputs = undefined,
        .xkb_context = xkb.Context.new(.no_flags) orelse fatalOom(),
        .io = io,
        .decoder = decoder,
    };
    const started_ms = lock.nowMs();
    defer lock.deinit();
    lock.secret.protect();

    lock.seats.init();
    lock.outputs.init();

    const poll_wayland = 0;
    const poll_auth = 1;
    const poll_clock = 2;
    const poll_decoder = 3;

    lock.pollfds[poll_wayland] = .{ .fd = lock.display.getFd(), .events = posix.POLL.IN, .revents = 0 };
    lock.pollfds[poll_auth] = .{ .fd = -1, .events = 0, .revents = 0 };
    lock.pollfds[poll_clock] = .{ .fd = -1, .events = 0, .revents = 0 };

    const registry = lock.display.getRegistry() catch fatalOom();
    defer registry.destroy();
    registry.setListener(*Lock, registryListener, &lock);

    {
        const errno = lock.display.roundtrip();
        if (errno != .SUCCESS) fatal("initial roundtrip failed: {s}", .{@tagName(errno)});
    }

    if (lock.compositor == null) fatalNotAdvertised(wl.Compositor);
    if (lock.shm == null) fatalNotAdvertised(wl.Shm);
    if (lock.subcompositor == null) fatalNotAdvertised(wl.Subcompositor);
    if (lock.viewporter == null) fatalNotAdvertised(wp.Viewporter);
    if (lock.single_pixel == null) fatalNotAdvertised(wp.SinglePixelBufferManagerV1);
    if (lock.session_lock_manager == null) fatalNotAdvertised(ext.SessionLockManagerV1);

    lock.awaitBackground(started_ms + 100);
    lock.startClock();
    if (lock.clock_timer) |t| lock.pollfds[poll_clock] = .{ .fd = t.fd, .events = posix.POLL.IN, .revents = 0 };

    if (lock.idle_notifier == null) {
        log.info("compositor lacks ext-idle-notify-v1, not fading", .{});
    } else {
        lock.fade = .init(options.fade_duration_s, options.fade_end_s, options.on_black.len > 0);
    }

    lock.session_lock = lock.session_lock_manager.?.lock() catch fatalOom();
    lock.session_lock.?.setListener(*Lock, sessionLockListener, &lock);

    lock.session_lock_manager.?.destroy();
    lock.session_lock_manager = null;

    assert(lock.state == .initializing);
    lock.state = .locking;

    {
        var it = list.safeIterator(Output, .link, &lock.outputs);
        while (it.next()) |output| {
            output.createSurface() catch {
                log.err("out of memory creating lock surface, dropping output", .{});
                output.destroy();
            };
        }
    }

    while (lock.state != .exiting) {
        lock.flushWaylandAndPrepareRead();

        lock.pollfds[poll_auth] = if (lock.in_flight) |a|
            .{ .fd = a.fd, .events = posix.POLL.IN, .revents = 0 }
        else
            .{ .fd = -1, .events = 0, .revents = 0 };

        lock.pollfds[poll_decoder] = if (lock.decoder) |d|
            .{ .fd = d.fd, .events = posix.POLL.IN, .revents = 0 }
        else
            .{ .fd = -1, .events = 0, .revents = 0 };

        _ = posix.poll(&lock.pollfds, lock.pollTimeoutMs()) catch |err| {
            fatal("poll() failed: {s}", .{@errorName(err)});
        };

        if (lock.pollfds[poll_wayland].revents & posix.POLL.IN != 0) {
            const errno = lock.display.readEvents();
            if (errno != .SUCCESS) fatal("error reading wayland events: {s}", .{@tagName(errno)});
            // Now, so that the ticks below see it: the next poll() may not end.
            lock.dispatchPending();
        } else {
            lock.display.cancelRead();
        }

        if (lock.pollfds[poll_clock].revents & posix.POLL.IN != 0) {
            lock.clock_timer.?.acknowledge();
            lock.updateClock();
        }

        if (lock.pollfds[poll_decoder].revents != 0) lock.readDecoder();

        // Any event: a child that died without an answer is only a HUP.
        if (lock.in_flight != null and lock.pollfds[poll_auth].revents != 0) {
            const attempt = lock.in_flight.?;
            lock.in_flight = null;
            if (auth.finish(attempt)) {
                lock.state = .unlocking;
            } else if (lock.submit_queued) {
                log.info("authentication failed, trying the next password", .{});
                lock.submitPassword();
            } else {
                lock.rejectPassword();
            }
        }

        if (lock.state == .unlocking and lock.nowMs() >= (lock.spinner.cycleEndMs() orelse 0)) {
            lock.session_lock.?.unlockAndDestroy();
            lock.session_lock = null;
            lock.wake();
            lock.state = .exiting;
            break;
        }

        lock.tickAnimation();
        lock.tickFade();
        lock.tickSpinner();
        lock.tickReject();
        lock.tickRepeat();
        lock.tickForget();
    }

    const errno = lock.display.roundtrip();
    if (errno != .SUCCESS) fatal("final roundtrip failed: {s}", .{@tagName(errno)});
    if (lock.options.guard) |links| links.reportUnlocked();
}

fn dispatchPending(lock: *Lock) void {
    const errno = lock.display.dispatchPending();
    if (errno != .SUCCESS) fatal("failed to dispatch pending wayland events: {s}", .{@tagName(errno)});
}

fn flushWaylandAndPrepareRead(lock: *Lock) void {
    while (!lock.display.prepareRead()) lock.dispatchPending();

    var it = list.safeIterator(Output, .link, &lock.outputs);
    while (it.next()) |output| output.renderRow();

    while (true) {
        const errno = lock.display.flush();
        switch (errno) {
            .SUCCESS => return,
            .PIPE => {
                _ = lock.display.readEvents();
                fatal("connection to wayland server unexpectedly terminated", .{});
            },
            .AGAIN => {
                var wayland_out = [_]posix.pollfd{.{
                    .fd = lock.display.getFd(),
                    .events = posix.POLL.OUT,
                    .revents = 0,
                }};
                _ = posix.poll(&wayland_out, -1) catch |err| {
                    fatal("poll() failed: {s}", .{@errorName(err)});
                };
            },
            else => fatal("failed to flush wayland requests: {s}", .{@tagName(errno)}),
        }
    }
}

fn deinit(lock: *Lock) void {
    if (lock.clock_buffer) |b| b.destroy();
    if (lock.clock_timer) |t| t.deinit();
    if (lock.decoder) |*d| d.stop();
    lock.dropBackground();
    if (lock.compositor) |c| c.destroy();
    if (lock.subcompositor) |s| s.destroy();
    if (lock.shm) |s| s.destroy();
    if (lock.idle_notifier) |n| n.destroy();
    if (lock.single_pixel) |s| s.destroy();
    if (lock.viewporter) |v| v.destroy();
    for (lock.spinner_buffers) |b| if (b) |buffer| buffer.destroy();
    lock.freeRejectBuffers();

    assert(lock.session_lock_manager == null);
    assert(lock.session_lock == null);

    while (lock.seats.first()) |seat| seat.destroy();
    while (lock.outputs.first()) |output| output.destroy();

    lock.display.disconnect();
    lock.xkb_context.unref();

    lock.secret.clear();

    lock.* = undefined;
}

fn registryListener(registry: *wl.Registry, event: wl.Registry.Event, lock: *Lock) void {
    lock.handleRegistryEvent(registry, event) catch |err| switch (err) {
        error.OutOfMemory => log.err("out of memory handling a registry event", .{}),
    };
}

fn handleRegistryEvent(lock: *Lock, registry: *wl.Registry, event: wl.Registry.Event) !void {
    switch (event) {
        .global => |ev| {
            if (mem.orderZ(u8, ev.interface, wl.Compositor.interface.name) == .eq) {
                if (ev.version < 4) cannotLock("advertised wl_compositor version too old, need >= 4", .{});
                lock.compositor = try registry.bind(ev.name, wl.Compositor, 4);
            } else if (mem.orderZ(u8, ev.interface, wl.Subcompositor.interface.name) == .eq) {
                lock.subcompositor = try registry.bind(ev.name, wl.Subcompositor, 1);
            } else if (mem.orderZ(u8, ev.interface, ext.IdleNotifierV1.interface.name) == .eq) {
                lock.idle_notifier = try registry.bind(ev.name, ext.IdleNotifierV1, 1);
            } else if (mem.orderZ(u8, ev.interface, wp.SinglePixelBufferManagerV1.interface.name) == .eq) {
                lock.single_pixel = try registry.bind(ev.name, wp.SinglePixelBufferManagerV1, 1);
            } else if (mem.orderZ(u8, ev.interface, wp.Viewporter.interface.name) == .eq) {
                lock.viewporter = try registry.bind(ev.name, wp.Viewporter, 1);
            } else if (mem.orderZ(u8, ev.interface, wl.Shm.interface.name) == .eq) {
                lock.shm = try registry.bind(ev.name, wl.Shm, 1);
            } else if (mem.orderZ(u8, ev.interface, ext.SessionLockManagerV1.interface.name) == .eq) {
                lock.session_lock_manager = try registry.bind(ev.name, ext.SessionLockManagerV1, 1);
            } else if (mem.orderZ(u8, ev.interface, wl.Output.interface.name) == .eq) {
                if (ev.version < 4) cannotLock("advertised wl_output version too old, need >= 4", .{});
                const wl_output = try registry.bind(ev.name, wl.Output, 4);
                errdefer wl_output.release();

                const output = try lock.gpa.create(Output);
                errdefer lock.gpa.destroy(output);

                output.* = .{ .lock = lock, .name = ev.name, .wl_output = wl_output, .link = undefined };
                lock.outputs.prepend(output);

                switch (lock.state) {
                    .initializing, .exiting => {},
                    .locking, .locked, .unlocking => try output.createSurface(),
                }
            } else if (mem.orderZ(u8, ev.interface, wl.Seat.interface.name) == .eq) {
                if (ev.version < 5) cannotLock("advertised wl_seat version too old, need >= 5", .{});
                const wl_seat = try registry.bind(ev.name, wl.Seat, 5);
                errdefer wl_seat.release();
                try Seat.create(lock, ev.name, wl_seat);
            }
        },
        .global_remove => |ev| {
            var out_it = list.safeIterator(Output, .link, &lock.outputs);
            while (out_it.next()) |output| {
                if (output.name == ev.name) {
                    output.destroy();
                    break;
                }
            }
            var seat_it = list.safeIterator(Seat, .link, &lock.seats);
            while (seat_it.next()) |seat| {
                if (seat.name == ev.name) {
                    seat.destroy();
                    lock.updateIdle();
                    break;
                }
            }
        },
    }
}

fn sessionLockListener(_: *ext.SessionLockV1, event: ext.SessionLockV1.Event, lock: *Lock) void {
    switch (event) {
        .locked => {
            assert(lock.state == .locking);
            lock.state = .locked;
            if (lock.options.guard) |*links| links.reportLocked();
            if (lock.options.ready_fd) |fd| {
                const newline: [1]u8 = .{'\n'};
                if (system.write(fd, &newline, 1) < 0) {
                    log.err("failed to send readiness notification on -ready-fd", .{});
                }
                _ = system.close(fd);
                lock.options.ready_fd = null;
            }
            // The one that died may have turned the outputs off.
            if (lock.options.restarted) command.run(lock.gpa, lock.options.on_wake);
            var it = lock.seats.iterator(.forward);
            while (it.next()) |seat| seat.watchIdle();
        },
        .finished => {
            switch (lock.state) {
                .initializing => unreachable,
                .locking => {
                    log.err("the compositor denied our session lock request " ++
                        "(is another ext-session-lock client already running?)", .{});
                    process.exit(supervisor.Exit.denied);
                },
                .locked, .unlocking => {
                    log.info("the compositor unlocked the session, exiting", .{});
                    lock.wake();
                    process.exit(0);
                },
                .exiting => {},
            }
        },
    }
}

pub fn submitPassword(lock: *Lock) void {
    assert(lock.state == .locked);
    if (lock.in_flight != null) {
        lock.submit_queued = !lock.secret.isEmpty();
        return;
    }
    lock.submit_queued = false;

    if (lock.options.ignore_empty_password and lock.secret.isEmpty()) {
        log.info("ignoring submission of empty password", .{});
        return;
    }

    const stars = spin.starCount(lock.secret.slice());
    lock.in_flight = auth.begin(lock.username, &lock.secret) catch |err| {
        log.err("failed to start authentication attempt: {s}", .{@errorName(err)});
        lock.secret.clear();
        lock.prepareSpinner(stars);
        lock.rejectPassword();
        return;
    };
    lock.prepareSpinner(stars);
    lock.setColor(.verifying);
    lock.secret.clear();
}

/// The typed password changed, so an enter pressed before no longer counts.
pub fn passwordEdited(lock: *Lock) void {
    lock.submit_queued = false;
}

pub fn clearPassword(lock: *Lock) void {
    lock.secret.clear();
    lock.passwordEdited();
    lock.setColor(.init);
}

pub fn rgb(lock: *const Lock, color: Color) u24 {
    return switch (color) {
        .init => lock.options.init_color,
        .input => lock.options.input_color,
        .input_alt => lock.options.input_alt_color,
        .verifying => lock.options.verifying_color,
        .fail => lock.options.fail_color,
    };
}

pub fn setColor(lock: *Lock, color: Color) void {
    if (lock.color == color) return;
    lock.color = color;
    if (color == .verifying) lock.spinner.start(lock.nowMs()) else lock.spinner.stop();
    if (color == .fail) lock.reject.start(lock.nowMs()) else lock.reject.stop();
    lock.redrawAll();
    if (color != .fail) lock.freeRejectBuffers();
}

fn rejectPassword(lock: *Lock) void {
    log.info("authentication failed", .{});
    const start = lock.spinner.frame(lock.nowMs()) orelse 0;
    lock.freeRejectBuffers();
    // Typed while verifying: its asterisks turn the fail color instead.
    if (lock.spinner_count > 0 and lock.secret.isEmpty()) {
        lock.createRejectBuffers(lock.spinner_count, start) catch |err| {
            log.err("failed to create the reject animation: {s} (not showing it)", .{@errorName(err)});
            lock.freeRejectBuffers();
        };
    }
    lock.setColor(.fail);
}

fn tickReject(lock: *Lock) void {
    const now = lock.nowMs();
    if (lock.reject.done(now)) {
        lock.setColor(if (lock.secret.isEmpty()) .init else .input);
        return;
    }
    const frame = lock.reject.frame(now) orelse return;
    var it = list.safeIterator(Output, .link, &lock.outputs);
    while (it.next()) |output| output.setMark(lock, .{ .reject = frame });
}

fn freeRejectBuffers(lock: *Lock) void {
    for (&lock.reject_buffers) |*b| {
        if (b.*) |buffer| buffer.destroy();
        b.* = null;
    }
}

pub fn mark(lock: *const Lock, now: i64) ?Output.Mark {
    if (lock.spinner.frame(now)) |f| return .{ .spin = f };
    if (lock.reject.frame(now)) |k| return .{ .reject = k };
    return null;
}

pub fn markBuffer(lock: *const Lock, m: Output.Mark) ?*wl.Buffer {
    return switch (m) {
        .spin => |f| lock.spinner_buffers[f],
        .reject => |k| lock.reject_buffers[k],
    };
}

pub fn setCapsLock(lock: *Lock, active: bool) void {
    if (lock.caps_lock == active) return;
    lock.caps_lock = active;
    lock.redrawAll();
}

pub fn redrawAll(lock: *Lock) void {
    const mark_now = lock.mark(lock.nowMs());
    var it = list.safeIterator(Output, .link, &lock.outputs);
    while (it.next()) |output| {
        output.row_dirty = true;
        output.placeSpinner(true);
        output.setMark(lock, mark_now);
    }
}

pub fn nowMs(lock: *const Lock) i64 {
    return std.Io.Clock.now(.awake, lock.io).toMilliseconds();
}

fn pollTimeoutMs(lock: *Lock) i32 {
    const now = lock.nowMs();
    const timeouts = [_]?i32{
        lock.animationTimeoutMs(now),
        if (lock.fade) |f| f.timeoutMs(now) else null,
        lock.spinner.timeoutMs(now),
        lock.reject.timeoutMs(now),
        lock.forgetTimeoutMs(now),
    };
    var min: ?i32 = null;
    for (timeouts) |t| {
        if (t) |ms| min = @min(min orelse ms, ms);
    }
    var it = lock.seats.iterator(.forward);
    while (it.next()) |seat| {
        if (seat.repeat.timeoutMs(now)) |ms| min = @min(min orelse ms, ms);
    }
    return min orelse -1;
}

fn tickRepeat(lock: *Lock) void {
    const now = lock.nowMs();
    var it = list.safeIterator(Seat, .link, &lock.seats);
    while (it.next()) |seat| seat.tickRepeat(now);
}

/// A password typed and left for this long is cleared.
const forget_after_ms = if (build_options.test_auth) 4_000 else 30_000;

fn forgetTimeoutMs(lock: *const Lock, now: i64) ?i32 {
    if (lock.secret.isEmpty() or lock.in_flight != null) return null;
    return @intCast(std.math.clamp(lock.last_key_ms + forget_after_ms - now, 0, forget_after_ms));
}

fn tickForget(lock: *Lock) void {
    if (lock.forgetTimeoutMs(lock.nowMs()) == 0) lock.clearPassword();
}

fn animationTimeoutMs(lock: *Lock, now: i64) ?i32 {
    const bg = lock.background orelse return null;
    if (lock.isBlack(now)) return null;
    // The decoder's answer or a released buffer wakes the loop.
    if (bg.isVideo() and (lock.ahead == null or !lock.ahead.?.ready)) return null;

    var ready = false;
    var it = list.safeIterator(Output, .link, &lock.outputs);
    while (it.next()) |output| {
        if (output.canAnimate()) ready = true;
    }
    if (!ready) return null;

    return lock.playback.timeoutMs(now);
}

fn tickAnimation(lock: *Lock) void {
    const bg = lock.background orelse return;
    const now = lock.nowMs();
    if (lock.isBlack(now)) return;
    if (bg.isVideo()) {
        lock.requestFrame();
        const next = lock.ahead orelse return;
        if (!next.ready or !lock.playback.advance(bg, now)) return;
        lock.bg_slot = next.frame.slot;
        lock.ahead = null;
        lock.requestFrame();
    } else {
        if (!lock.playback.advance(bg, now)) return;
        lock.bg_slot = lock.playback.index;
    }

    var it = list.safeIterator(Output, .link, &lock.outputs);
    while (it.next()) |output| output.showBackground();
}

/// Ask for the frame after the current one, if there is a free slot for it.
fn requestFrame(lock: *Lock) void {
    if (lock.ahead != null) return;
    const decoder = lock.decoder orelse return;
    const slot = lock.freeVideoSlot() orelse return;
    const frame: bgimg.Frame = .{
        .index = @intCast((lock.playback.index + 1) % lock.background.?.info.frames),
        .slot = @intCast(slot),
    };
    decoder.request(frame) catch |err| return lock.dropDecoder(err);
    lock.ahead = .{ .frame = frame };
}

/// Lock with the picture if it is ready by `deadline_ms`, else without.
fn awaitBackground(lock: *Lock, deadline_ms: i64) void {
    while (lock.background == null) {
        const decoder = lock.decoder orelse return;
        const left = deadline_ms - lock.nowMs();
        if (left <= 0) return;
        var fds = [_]posix.pollfd{.{ .fd = decoder.fd, .events = posix.POLL.IN, .revents = 0 }};
        const n = posix.poll(&fds, @intCast(left)) catch return;
        if (n > 0) lock.readDecoder();
    }
}

fn readDecoder(lock: *Lock) void {
    lock.readDecoderOrFail() catch |err| lock.dropDecoder(err);
}

fn readDecoderOrFail(lock: *Lock) !void {
    const decoder = &lock.decoder.?;
    if (lock.background != null) {
        const frame = try decoder.receive(bgimg.Frame) orelse return;
        if (lock.ahead == null or !std.meta.eql(frame, lock.ahead.?.frame)) return error.BadDecoder;
        lock.ahead.?.ready = true;
        return;
    }

    const info = try decoder.receive(bgimg.Info) orelse return;
    lock.background = try .open(lock.gpa, info, decoder.memfd);
    const bg = lock.background.?;
    if (lock.options.image_mode != .tile) lock.createBackgroundBuffers(bg, decoder.memfd) catch |err| {
        lock.dropBackground();
        return err;
    };
    lock.playback = .init(bg, lock.nowMs());
    var it = list.safeIterator(Output, .link, &lock.outputs);
    while (it.next()) |output| output.addBackground();

    if (!bg.isVideo() or !bg.isAnimated()) {
        decoder.stop();
        lock.decoder = null;
    }
}

/// The last picture stays.
fn dropDecoder(lock: *Lock, reason: anyerror) void {
    log.warn("the background decoder stopped: {s} ({s})", .{
        @errorName(reason),
        if (lock.background == null) "using the solid background color instead" else "keeping the last picture",
    });
    lock.decoder.?.stop();
    lock.decoder = null;
    lock.ahead = null;
    lock.playback.finished = true;
}

fn dropBackground(lock: *Lock) void {
    for (lock.bg_buffers) |b| b.wl_buffer.destroy();
    if (lock.bg_buffers.len > 0) lock.gpa.free(lock.bg_buffers);
    lock.bg_buffers = &.{};
    if (lock.bg_pool) |p| p.destroy();
    lock.bg_pool = null;
    if (lock.background) |*bg| bg.deinit(lock.gpa);
    lock.background = null;
}

const BgBuffer = struct {
    wl_buffer: *wl.Buffer,
    busy: bool = false,

    fn listener(_: *wl.Buffer, event: wl.Buffer.Event, b: *BgBuffer) void {
        switch (event) {
            .release => b.busy = false,
        }
    }
};

/// The pool outlives the memfd.
fn createBackgroundBuffers(lock: *Lock, bg: bgimg.Background, memfd: posix.fd_t) !void {
    const width: i32 = @intCast(bg.info.width);
    lock.bg_pool = try lock.shm.?.createPool(memfd, @intCast(bg.words.len * 4));
    const buffers = try lock.gpa.alloc(BgBuffer, bg.info.slots);
    var made: usize = 0;
    errdefer {
        for (buffers[0..made]) |b| b.wl_buffer.destroy();
        lock.gpa.free(buffers);
    }
    for (buffers, 0..) |*b, i| {
        b.* = .{ .wl_buffer = try lock.bg_pool.?.createBuffer(
            @intCast(bg.slotOffset(i)),
            width,
            @intCast(bg.info.height),
            width * 4,
            if (bg.info.is_opaque != 0) .xrgb8888 else .argb8888,
        ) };
        made += 1;
    }
    // Only now: the listeners point into the final slice.
    for (buffers) |*b| b.wl_buffer.setListener(*BgBuffer, BgBuffer.listener, b);
    lock.bg_buffers = buffers;
}

/// The buffer of the current slot, now held by the compositor until its
/// release (one release for all the surfaces it is attached to).
pub fn bgBuffer(lock: *Lock) ?*wl.Buffer {
    if (lock.bg_slot >= lock.bg_buffers.len) return null;
    const b = &lock.bg_buffers[lock.bg_slot];
    b.busy = true;
    return b.wl_buffer;
}

fn freeVideoSlot(lock: *const Lock) ?usize {
    for (lock.bg_buffers, 0..) |b, i| {
        if (i != lock.bg_slot and !b.busy) return i;
    }
    // `.tile` has no shared buffers: any other slot (the outputs copy it).
    if (lock.bg_buffers.len == 0) return (lock.bg_slot + 1) % bgimg.video_slots;
    return null;
}

fn tickSpinner(lock: *Lock) void {
    const frame = lock.spinner.frame(lock.nowMs()) orelse return;
    var it = list.safeIterator(Output, .link, &lock.outputs);
    while (it.next()) |output| output.setMark(lock, .{ .spin = frame });
}

fn prepareSpinner(lock: *Lock, count: u32) void {
    if (lock.spinner_count == count) return;

    for (&lock.spinner_buffers) |*b| {
        if (b.*) |buffer| buffer.destroy();
        b.* = null;
    }
    lock.spinner_count = 0;

    lock.createSpinnerBuffers(count) catch |err| {
        log.err("failed to create the spinner buffers: {s} (not showing it)", .{@errorName(err)});
        return;
    };
    lock.spinner_count = count;
}

fn createSpinnerBuffers(lock: *Lock, count: u32) !void {
    const tiles = try lock.gpa.create([spin.frames.len][spin.tile_pixels]u32);
    defer lock.gpa.destroy(tiles);
    spin.renderTiles(tiles, lock.options.verifying_color);
    try lock.createStrips(&lock.spinner_buffers, count, struct {
        tiles: *const [spin.frames.len][spin.tile_pixels]u32,
        fn render(r: @This(), strip: []u32, n: u32, k: usize) void {
            spin.renderStrip(strip, n, @intCast(k), r.tiles);
        }
    }{ .tiles = tiles });
}

fn createRejectBuffers(lock: *Lock, count: u32, start: spin.Frame) !void {
    const coverage = try lock.gpa.create(rej.Coverage);
    defer lock.gpa.destroy(coverage);
    rej.renderCoverage(coverage);
    try lock.createStrips(&lock.reject_buffers, count, struct {
        coverage: *const rej.Coverage,
        start: spin.Frame,
        verifying: u24,
        fail: u24,
        fn render(r: @This(), strip: []u32, n: u32, k: usize) void {
            rej.renderStrip(strip, n, k, r.start, r.verifying, r.fail, r.coverage);
        }
    }{
        .coverage = coverage,
        .start = start,
        .verifying = lock.options.verifying_color,
        .fail = lock.options.fail_color,
    });
}

fn createStrips(lock: *Lock, buffers: []?*wl.Buffer, count: u32, renderer: anytype) !void {
    const strip_pixels = spin.stripWidth(count) * spin.cell;

    var mapping = try shm_mem.Mapping.create("levee-strips", strip_pixels * 4 * buffers.len);
    defer mapping.deinit();
    const pixels = mapping.words();
    for (0..buffers.len) |k| renderer.render(pixels[k * strip_pixels ..][0..strip_pixels], count, k);

    const pool = try lock.shm.?.createPool(mapping.fd, @intCast(mapping.bytes.len));
    defer pool.destroy();
    for (buffers, 0..) |*b, i| {
        const offset = i * strip_pixels * 4;
        const width: i32 = @intCast(spin.stripWidth(count));
        b.* = try pool.createBuffer(@intCast(offset), width, spin.cell, width * 4, .argb8888);
    }
}

fn isBlack(lock: *const Lock, now: i64) bool {
    const fade = lock.fade orelse return false;
    return fade.alpha(now) >= 1;
}

pub fn updateIdle(lock: *Lock) void {
    const fade = if (lock.fade) |*f| f else return;

    var watched = false;
    var all_idle = true;
    var it = lock.seats.iterator(.forward);
    while (it.next()) |seat| {
        if (seat.idle_notification == null) continue;
        watched = true;
        if (!seat.idle) all_idle = false;
    }

    if (watched and all_idle) {
        if (fade.start_ms == null) fade.start_ms = lock.nowMs();
    } else if (fade.start_ms != null) {
        fade.start_ms = null;
        lock.wake();
        lock.tickFade();
    }
}

fn tickFade(lock: *Lock) void {
    const fade = lock.fade orelse return;
    const alpha = fade.alpha(lock.nowMs());

    var it = list.safeIterator(Output, .link, &lock.outputs);
    while (it.next()) |output| output.setFade(lock, alpha);

    if (alpha >= 1 and !lock.blanked and lock.options.on_black.len > 0) {
        lock.blanked = true;
        command.run(lock.gpa, lock.options.on_black);
    }
}

fn wake(lock: *Lock) void {
    if (!lock.blanked) return;
    lock.blanked = false;
    command.run(lock.gpa, lock.options.on_wake);
}

const clock_time_size = 160;
const clock_date_size = 48;
const clock_gap = 32;

fn startClock(lock: *Lock) void {
    if (lock.options.clock_time.len == 0 and lock.options.clock_date.len == 0) return;
    clock.init();
    lock.clock_timer = clock.Timer.init() catch |err| {
        log.err("failed to create the clock timer: {s} (not showing the clock)", .{@errorName(err)});
        return;
    };
    lock.updateClock();
}

fn updateClock(lock: *Lock) void {
    const timer = lock.clock_timer orelse return;
    const t = clock.now();
    var time_buf: [128]u8 = undefined;
    var date_buf: [128]u8 = undefined;
    const time = clock.format(&time_buf, lock.options.clock_time, t);
    const date = clock.format(&date_buf, lock.options.clock_date, t);

    const old = lock.clock_buffer;
    lock.clock_buffer = null;
    lock.renderClock(time, date) catch |err| log.err("failed to draw the clock: {s}", .{@errorName(err)});
    var it = list.safeIterator(Output, .link, &lock.outputs);
    while (it.next()) |output| output.showClock();
    if (old) |b| b.destroy();

    timer.arm(clock.nextBoundary(t, clock.perSecond(lock.options.clock_time) or clock.perSecond(lock.options.clock_date)));
}

fn renderClock(lock: *Lock, time: []const u8, date: []const u8) !void {
    const time_w = gfx.textWidth(time, clock_time_size);
    const date_w = gfx.textWidth(date, clock_date_size);
    const date_y: u16 = if (time.len > 0) Font.baseline(clock_time_size) + clock_gap else 0;
    const width: u31 = @intCast(@max(1, time_w, date_w));
    const height: u31 = if (date.len > 0) date_y + Font.lineHeight(clock_date_size) else Font.lineHeight(clock_time_size);
    const top = Font.capTop(if (time.len > 0) clock_time_size else clock_date_size);
    const bottom = if (date.len > 0) date_y + Font.baseline(clock_date_size) else Font.baseline(clock_time_size);

    var mapping = try shm_mem.Mapping.create("levee-clock", @as(usize, width) * height * 4);
    defer mapping.deinit();
    const canvas: gfx.Canvas = .{ .pixels = mapping.words(), .width = width, .height = height };
    canvas.clear();
    const color = lock.options.clock_color;
    canvas.drawText(@divTrunc(width - time_w, 2), 0, time, color, clock_time_size);
    canvas.drawText(@divTrunc(width - date_w, 2), date_y, date, color, clock_date_size);

    const pool = try lock.shm.?.createPool(mapping.fd, @intCast(mapping.bytes.len));
    defer pool.destroy();
    lock.clock_buffer = try pool.createBuffer(0, width, height, @as(i32, width) * 4, .argb8888);
    lock.clock_width = width;
    lock.clock_center = (top + bottom) / 2;
}

fn fatalOom() noreturn {
    fatal("out of memory during initialization", .{});
}

fn fatalNotAdvertised(comptime Global: type) noreturn {
    cannotLock("{s} not advertised by the compositor", .{Global.interface.name});
}

/// Nothing is locked, and trying again won't help.
fn cannotLock(comptime format: []const u8, args: anytype) noreturn {
    log.err(format, args);
    process.exit(supervisor.Exit.cannot_lock);
}
