const Seat = @This();

const std = @import("std");
const log = std.log.scoped(.seat);
const posix = std.posix;
const system = std.posix.system;

const wayland = @import("wayland");
const wl = wayland.client.wl;
const ext = wayland.client.ext;

const xkb = @import("xkbcommon");

const Lock = @import("Lock.zig");

lock: *Lock,
name: u32,
wl_seat: *wl.Seat,
wl_pointer: ?*wl.Pointer = null,
wl_keyboard: ?*wl.Keyboard = null,
xkb_state: ?*xkb.State = null,
idle_notification: ?*ext.IdleNotificationV1 = null,
idle: bool = false,
repeat: Repeat = .{},

link: wl.list.Link,

pub fn create(lock: *Lock, name: u32, wl_seat: *wl.Seat) !void {
    const seat = try lock.gpa.create(Seat);
    errdefer lock.gpa.destroy(seat);

    seat.* = .{
        .lock = lock,
        .name = name,
        .wl_seat = wl_seat,
        .link = undefined,
    };
    lock.seats.prepend(seat);

    wl_seat.setListener(*Seat, seatListener, seat);
    if (lock.state == .locked) seat.watchIdle();
}

pub fn destroy(seat: *Seat) void {
    seat.wl_seat.release();
    if (seat.wl_pointer) |p| p.release();
    if (seat.wl_keyboard) |k| k.release();
    if (seat.xkb_state) |s| s.unref();
    if (seat.idle_notification) |n| n.destroy();

    seat.link.remove();
    seat.lock.gpa.destroy(seat);
}

pub fn watchIdle(seat: *Seat) void {
    const fade = seat.lock.fade orelse return;
    if (seat.idle_notification != null) return;

    const n = seat.lock.idle_notifier.?.getIdleNotification(@max(1, fade.delay_ms), seat.wl_seat) catch {
        log.err("failed to allocate an idle notification, not fading", .{});
        return;
    };
    n.setListener(*Seat, idleListener, seat);
    seat.idle_notification = n;
    seat.idle = false;
}

fn idleListener(_: *ext.IdleNotificationV1, event: ext.IdleNotificationV1.Event, seat: *Seat) void {
    seat.idle = switch (event) {
        .idled => true,
        .resumed => false,
    };
    seat.lock.updateIdle();
}

fn seatListener(wl_seat: *wl.Seat, event: wl.Seat.Event, seat: *Seat) void {
    switch (event) {
        .name => {},
        .capabilities => |ev| {
            if (ev.capabilities.pointer and seat.wl_pointer == null) {
                seat.wl_pointer = wl_seat.getPointer() catch {
                    log.err("failed to allocate wl_pointer", .{});
                    return;
                };
                seat.wl_pointer.?.setListener(?*anyopaque, pointerListener, null);
            } else if (!ev.capabilities.pointer and seat.wl_pointer != null) {
                seat.wl_pointer.?.release();
                seat.wl_pointer = null;
            }

            if (ev.capabilities.keyboard and seat.wl_keyboard == null) {
                seat.wl_keyboard = wl_seat.getKeyboard() catch {
                    log.err("failed to allocate wl_keyboard", .{});
                    return;
                };
                seat.wl_keyboard.?.setListener(*Seat, keyboardListener, seat);
            } else if (!ev.capabilities.keyboard and seat.wl_keyboard != null) {
                seat.wl_keyboard.?.release();
                seat.wl_keyboard = null;
                seat.repeat.stop();
            }
        },
    }
}

fn pointerListener(wl_pointer: *wl.Pointer, event: wl.Pointer.Event, _: ?*anyopaque) void {
    switch (event) {
        .enter => |ev| wl_pointer.setCursor(ev.serial, null, 0, 0),
        else => {},
    }
}

fn keyboardListener(_: *wl.Keyboard, event: wl.Keyboard.Event, seat: *Seat) void {
    switch (event) {
        .enter => {},
        .leave => seat.repeat.stop(),
        .keymap => |ev| {
            defer _ = system.close(ev.fd);
            seat.repeat.stop();

            if (ev.size == 0) {
                log.err("empty keymap", .{});
                return;
            }

            if (ev.format != .xkb_v1) {
                log.err("unsupported keymap format {d}", .{@backingInt(ev.format)});
                return;
            }

            const keymap_string = posix.mmap(
                null,
                ev.size,
                .{ .READ = true },
                .{ .TYPE = .PRIVATE },
                ev.fd,
                0,
            ) catch |err| {
                log.err("failed to mmap keymap fd: {s}", .{@errorName(err)});
                return;
            };
            defer posix.munmap(keymap_string);

            const keymap = xkb.Keymap.newFromBuffer(
                seat.lock.xkb_context,
                keymap_string.ptr,
                keymap_string.len - 1,
                .text_v1,
                .no_flags,
            ) orelse {
                log.err("failed to parse xkb keymap", .{});
                return;
            };
            defer keymap.unref();

            const state = xkb.State.new(keymap) orelse {
                log.err("failed to create xkb state", .{});
                return;
            };
            defer state.unref();

            if (seat.xkb_state) |s| s.unref();
            seat.xkb_state = state.ref();
        },
        .modifiers => |ev| {
            if (seat.xkb_state) |xkb_state| {
                _ = xkb_state.updateMask(
                    ev.mods_depressed,
                    ev.mods_latched,
                    ev.mods_locked,
                    0,
                    0,
                    ev.group,
                );

                const caps_active = xkb_state.modNameIsActive(
                    xkb.names.mod.caps,
                    @fromBackingInt(@intCast(xkb.State.Component.mods_effective)),
                ) == 1;
                seat.lock.setCapsLock(caps_active);
            }
        },
        .key => |ev| {
            const keycode = ev.key + 8;
            if (ev.state != .pressed) {
                if (seat.repeat.key == keycode) seat.repeat.stop();
                return;
            }
            // A new press replaces the held key, or ends repeating.
            seat.repeat.stop();
            if (seat.lock.state != .locked) return;
            const xkb_state = seat.xkb_state orelse return;

            if (seat.handleKey(xkb_state, keycode) and xkb_state.getKeymap().keyRepeats(keycode) == 1) {
                seat.repeat.start(keycode, seat.lock.nowMs());
            }
        },
        .repeat_info => |ev| seat.repeat.configure(ev.rate, ev.delay),
    }
}

/// Act on a pressed (or repeated) key. True if holding it should repeat it:
/// Backspace and text do, Enter/Escape/Ctrl-U don't.
fn handleKey(seat: *Seat, xkb_state: *xkb.State, keycode: xkb.Keycode) bool {
    const keysym = xkb_state.keyGetOneSym(keycode);
    if (keysym == .NoSymbol) return false;

    const lock = seat.lock;
    lock.last_key_ms = lock.nowMs();
    switch (@backingInt(keysym)) {
        @backingInt(xkb.Keysym.Return), @backingInt(xkb.Keysym.KP_Enter) => {
            lock.submitPassword();
            return false;
        },
        @backingInt(xkb.Keysym.Escape) => {
            lock.clearPassword();
            return false;
        },
        @backingInt(xkb.Keysym.u), @backingInt(xkb.Keysym.c) => {
            const ctrl_active = xkb_state.modNameIsActive(
                xkb.names.mod.ctrl,
                @fromBackingInt(@intCast(xkb.State.Component.mods_depressed | xkb.State.Component.mods_latched)),
            ) == 1;
            if (ctrl_active) {
                lock.clearPassword();
                return false;
            }
        },
        @backingInt(xkb.Keysym.BackSpace) => {
            lock.secret.backspace();
            lock.passwordEdited();
            if (lock.secret.isEmpty()) {
                lock.setColor(.init);
            } else {
                lock.redrawAll();
            }
            return true;
        },
        else => {},
    }

    var scratch: [16]u8 = undefined;
    defer std.crypto.secureZero(u8, &scratch);
    const text = typedText(&scratch, xkb_state.keyGetUtf8(keycode, &scratch)) orelse return false;
    lock.secret.append(text);
    lock.passwordEdited();
    switch (lock.color) {
        .init, .input_alt, .fail, .verifying => lock.setColor(.input),
        .input => lock.setColor(.input_alt),
    }
    return true;
}

fn typedText(buf: []const u8, len: usize) ?[]const u8 {
    if (len == 0 or len >= buf.len) return null;
    const text = buf[0..len];
    for (text) |byte| if (std.ascii.isControl(byte)) return null;
    return text;
}

test "typedText: whole characters, no control characters" {
    try std.testing.expectEqualStrings("a", typedText("a\x00\x00\x00", 1).?);
    try std.testing.expectEqualStrings("\u{1f511}", typedText("\u{1f511}\x00\x00", 4).?);
    try std.testing.expectEqual(null, typedText("\x00\x00", 0));
    try std.testing.expectEqual(null, typedText("\x7f\x00", 1)); // Delete
    try std.testing.expectEqual(null, typedText("\t\x00", 1));
    try std.testing.expectEqual(null, typedText("\x02\x00", 1)); // ctrl+b
    try std.testing.expectEqual(null, typedText("abcd", 4)); // cut off
}

/// Fire the held key if its repeat is due (called from `Lock`'s loop).
pub fn tickRepeat(seat: *Seat, now_ms: i64) void {
    const key = seat.repeat.due(now_ms) orelse return;
    const xkb_state = seat.xkb_state orelse return seat.repeat.stop();
    if (seat.lock.state != .locked or !seat.handleKey(xkb_state, key)) seat.repeat.stop();
}

/// Client-side key repeat, paced as `wl_keyboard.repeat_info` asks.
pub const Repeat = struct {
    /// keys per second; 0 = the compositor wants no repeat.
    rate: i32 = 25,
    delay_ms: i32 = 600,
    /// the held xkb keycode.
    key: ?u32 = null,
    next_ms: i64 = 0,

    pub fn configure(r: *Repeat, rate: i32, delay_ms: i32) void {
        r.rate = rate;
        r.delay_ms = @max(0, delay_ms);
        if (rate <= 0) r.stop();
    }

    pub fn start(r: *Repeat, key: u32, now_ms: i64) void {
        if (r.rate <= 0) return;
        r.key = key;
        r.next_ms = now_ms + r.delay_ms;
    }

    pub fn stop(r: *Repeat) void {
        r.key = null;
    }

    pub fn timeoutMs(r: Repeat, now_ms: i64) ?i32 {
        if (r.key == null) return null;
        return @intCast(std.math.clamp(r.next_ms - now_ms, 0, std.math.maxInt(i32)));
    }

    /// The held key if it repeats now. Schedules the next repeat; a late
    /// wakeup fires once, not a burst.
    pub fn due(r: *Repeat, now_ms: i64) ?u32 {
        const key = r.key orelse return null;
        if (now_ms < r.next_ms) return null;
        const interval: i64 = @max(1, @divTrunc(1000, r.rate));
        r.next_ms += interval;
        if (r.next_ms <= now_ms) r.next_ms = now_ms + interval;
        return key;
    }
};

test "Repeat: waits the delay, then fires at the rate" {
    var r: Repeat = .{};
    r.configure(25, 600);
    r.start(30, 1000);
    try std.testing.expectEqual(@as(?i32, 600), r.timeoutMs(1000));
    try std.testing.expectEqual(@as(?u32, null), r.due(1599));
    try std.testing.expectEqual(@as(?u32, 30), r.due(1600));
    try std.testing.expectEqual(@as(?i32, 40), r.timeoutMs(1600));
    try std.testing.expectEqual(@as(?u32, null), r.due(1639));
    try std.testing.expectEqual(@as(?u32, 30), r.due(1640));
}

test "Repeat: a late wakeup fires once, then keeps the pace" {
    var r: Repeat = .{};
    r.configure(10, 0);
    r.start(30, 0);
    try std.testing.expectEqual(@as(?u32, 30), r.due(5000));
    try std.testing.expectEqual(@as(?u32, null), r.due(5001));
    try std.testing.expectEqual(@as(?i32, 100), r.timeoutMs(5000));
}

test "Repeat: rate 0 disables it, stop ends it" {
    var r: Repeat = .{};
    r.configure(0, 600);
    r.start(30, 0);
    try std.testing.expectEqual(@as(?i32, null), r.timeoutMs(0));
    r.configure(25, 600);
    r.start(30, 0);
    r.stop();
    try std.testing.expectEqual(@as(?u32, null), r.due(10_000));
}
