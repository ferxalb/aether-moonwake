//! macOS takeover tap: a listen-only event tap that reports untagged human input with window attribution.
const std = @import("std");
const moonwake = @import("moonwake");
const cf = @import("cf.zig");
const sync = @import("sync.zig");
const mac_win = @import("mac_win.zig");
const moonwake_tag = @import("mac_types.zig").moonwake_tag;

pub const TapEvent = struct {
    x: i32 = 0,
    y: i32 = 0,
    pid: i32 = 0,
    window_id: u64 = 0,
    flags: u32 = 0,
};

/// Listen-only event tap on its own thread. Untagged mouse/keyboard input from the human calls `on_input`
/// with attribution metadata so the core can apply conflict-aware interruption rather than blindly pausing.
pub const Mode = enum(u8) { off, running, escape_only };

pub const Tap = struct {
    on_input: *const fn (ctx: ?*anyopaque, ev: TapEvent) void,
    ctx: ?*anyopaque,
    /// One atomic mode word (a pair of flags could be torn by a delayed callback): `off` costs one branch per
    /// event, `running` reports all untagged input, `escape_only` (a paused task) reports only a hardware Escape.
    mode: std.atomic.Value(u8) = .init(@backingInt(Mode.off)),
    run_loop: ?cf.CFRunLoopRef = null,
    port: ?cf.CFMachPortRef = null,
    thread: ?std.Thread = null,
    ok: std.atomic.Value(u8) = .init(0), // 0 starting, 1 tap, 2 failed
    /// Persistent shutdown request, synchronized with run-loop publication by `life_mu`: a worker that finishes
    /// starting after `stop` sees it and exits instead of entering its run loop.
    shutdown: std.atomic.Value(bool) = .init(false),
    life_mu: sync.Mutex = .{},
    last_x: f64 = -1,
    last_y: f64 = -1,
    arm_seq: std.atomic.Value(u32) = .init(0),
    seen_arm_seq: u32 = 0,
    /// Diagnostics of the event that last fired `on_input` (which input counted as a takeover): CGEventType,
    /// posting process id (0 = hardware), key code, and the mouse distance from the reference point in points.
    last_type: std.atomic.Value(u32) = .init(0),
    last_pid: std.atomic.Value(i64) = .init(0),
    last_keycode: std.atomic.Value(i64) = .init(0),
    last_dist: std.atomic.Value(u32) = .init(0),
    own_pid: i64 = 0,
    /// Window list cache for attributing pointer input to the window under the pointer (tap thread only).
    cg: mac_win.List = .{},
    cg_ns: u64 = 0,

    pub fn start(t: *Tap) void {
        t.own_pid = std.c.getpid();
        t.shutdown.store(false, .release);
        t.thread = sync.spawn(run, .{t}) catch {
            t.ok.store(2, .release);
            return;
        };
        var waited: u32 = 0;
        while (t.ok.load(.acquire) == 0 and waited < 200) : (waited += 1) sync.sleepNs(std.time.ns_per_ms);
    }

    pub fn usingTap(t: *const Tap) bool {
        return t.ok.load(.acquire) == 1;
    }

    fn run(t: *Tap) void {
        const mask: cf.CGEventMask = (1 << cf.EventType.left_down) | (1 << cf.EventType.right_down) | (1 << cf.EventType.other_down) |
            (1 << cf.EventType.key_down) | (1 << cf.EventType.mouse_moved) | (1 << cf.EventType.left_dragged) |
            (1 << cf.EventType.scroll_wheel) | (1 << cf.EventType.flags_changed);
        const port = cf.CGEventTapCreate(cf.kCGSessionEventTap, cf.kCGHeadInsertEventTap, cf.kCGEventTapOptionListenOnly, mask, callback, t) orelse {
            t.ok.store(2, .release);
            return;
        };
        const src = cf.CFMachPortCreateRunLoopSource(null, port, 0) orelse {
            cf.CFMachPortInvalidate(port);
            cf.CFRelease(port);
            t.ok.store(2, .release);
            return;
        };
        defer cf.CFRelease(src);
        defer cf.CFRelease(port);
        {
            t.life_mu.lock();
            defer t.life_mu.unlock();
            if (t.shutdown.load(.acquire)) {
                cf.CFMachPortInvalidate(port);
                t.ok.store(2, .release);
                return;
            }
            t.port = port;
            t.run_loop = cf.CFRunLoopGetCurrent();
            cf.CFRunLoopAddSource(t.run_loop.?, src, cf.kCFRunLoopCommonModes);
            cf.CGEventTapEnable(port, true);
            t.ok.store(1, .release);
        }
        // Bounded slices instead of CFRunLoopRun: a CFRunLoopStop that lands before the loop starts running would
        // be lost, so the shutdown flag is rechecked every slice (stop latency <= 100 ms, no busy wait).
        // kCFRunLoopRunFinished means the mode has no source left (the tap port was invalidated): the loop would
        // return at once forever, so the tap reports itself unavailable instead of spinning.
        while (!t.shutdown.load(.acquire)) {
            if (cf.CFRunLoopRunInMode(cf.kCFRunLoopDefaultMode, 0.1, 0) == cf.kCFRunLoopRunFinished) {
                t.ok.store(2, .release);
                break;
            }
        }
        t.life_mu.lock();
        cf.CGEventTapEnable(port, false);
        if (t.run_loop) |rl| cf.CFRunLoopRemoveSource(rl, src, cf.kCFRunLoopCommonModes);
        cf.CFMachPortInvalidate(port);
        t.port = null;
        t.run_loop = null;
        t.life_mu.unlock();
    }

    fn callback(_: cf.CGEventTapProxy, ty: cf.CGEventType, e: cf.CGEventRef, info: ?*anyopaque) callconv(.c) ?cf.CGEventRef {
        const t: *Tap = @ptrCast(@alignCast(info.?));
        if (ty == cf.EventType.tap_disabled_by_timeout or ty == cf.EventType.tap_disabled_by_user) {
            if (t.port) |p| cf.CGEventTapEnable(p, true);
            return e;
        }
        const mode: Mode = @fromBackingInt(@intCast(t.mode.load(.acquire)));
        if (mode == .off) return e;
        const aseq = t.arm_seq.load(.acquire);
        if (aseq != t.seen_arm_seq) {
            t.seen_arm_seq = aseq;
            t.last_x = -1;
            t.last_y = -1;
        }
        const armed = mode == .running;
        const p = cf.CGEventGetLocation(e);
        if (!std.math.isFinite(p.x) or !std.math.isFinite(p.y)) return e;
        const tag = cf.CGEventGetIntegerValueField(e, cf.kCGEventSourceUserData);
        const pid = cf.CGEventGetIntegerValueField(e, cf.kCGEventSourceUnixProcessID);
        if (tag & ~@as(i64, 0xFFFF_FFFF) == moonwake_tag or (t.own_pid != 0 and pid == t.own_pid)) {
            if (ty != cf.EventType.key_down and ty != cf.EventType.flags_changed) {
                t.last_x = p.x;
                t.last_y = p.y;
            }
            return e;
        }
        if (!armed and (ty != cf.EventType.key_down or cf.CGEventGetIntegerValueField(e, cf.kCGKeyboardEventKeycode) != 0x35)) return e;
        if (ty == cf.EventType.scroll_wheel) {
            if (cf.CGEventGetIntegerValueField(e, cf.kCGScrollWheelEventMomentumPhase) != 0) return e;
            if (cf.CGEventGetIntegerValueField(e, cf.kCGScrollWheelEventPointDeltaAxis1) == 0 and
                cf.CGEventGetIntegerValueField(e, cf.kCGScrollWheelEventPointDeltaAxis2) == 0) return e;
        }
        var dist: f64 = 0;
        if (ty == cf.EventType.mouse_moved) {
            dist = @abs(p.x - t.last_x) + @abs(p.y - t.last_y);
            if (t.last_x >= 0 and dist < 6) return e;
            if (t.last_x < 0) {
                t.last_x = p.x;
                t.last_y = p.y;
                return e;
            }
        }
        const keycode = cf.CGEventGetIntegerValueField(e, cf.kCGKeyboardEventKeycode);
        var flags: u32 = 0;
        switch (ty) {
            cf.EventType.left_down, cf.EventType.right_down, cf.EventType.other_down => flags |= moonwake.abi.UserInputFlag.pointer | moonwake.abi.UserInputFlag.click,
            cf.EventType.mouse_moved, cf.EventType.left_dragged, cf.EventType.scroll_wheel => flags |= moonwake.abi.UserInputFlag.pointer,
            cf.EventType.key_down => {
                flags |= moonwake.abi.UserInputFlag.keyboard;
                if (keycode == 0x35) flags |= moonwake.abi.UserInputFlag.emergency; // Escape = immediate emergency cancel
            },
            cf.EventType.flags_changed => flags |= moonwake.abi.UserInputFlag.keyboard,
            else => {},
        }
        // Attribution: pointer input belongs to the frontmost window under the pointer (window-server list, cached
        // for 100 ms on clicks and 250 ms on motion). Keyboard input stays unattributed (pid 0, window 0): without
        // a reliable focus source the core treats it conservatively.
        var hit_pid: i32 = 0;
        var hit_win: u64 = 0;
        if (flags & moonwake.abi.UserInputFlag.pointer != 0) {
            const now = sync.now();
            const max_age: u64 = if (ty == cf.EventType.mouse_moved or ty == cf.EventType.left_dragged) 250 * std.time.ns_per_ms else 100 * std.time.ns_per_ms;
            if (t.cg_ns == 0 or now -% t.cg_ns > max_age) {
                mac_win.enumerate(&t.cg);
                t.cg_ns = now;
            }
            if (mac_win.hitTest(t.cg.slice(), p.x, p.y)) |w| {
                hit_pid = w.pid;
                hit_win = w.id;
            }
        }
        t.last_x = p.x;
        t.last_y = p.y;
        t.last_pid.store(pid, .release);
        t.last_keycode.store(keycode, .release);
        t.last_dist.store(@intFromFloat(@min(dist, 100000)), .release);
        t.last_type.store(ty, .release);
        t.on_input(t.ctx, .{
            .x = @intFromFloat(@round(std.math.clamp(p.x, -1e6, 1e6))),
            .y = @intFromFloat(@round(std.math.clamp(p.y, -1e6, 1e6))),
            .pid = hit_pid,
            .window_id = hit_win,
            .flags = flags,
        });
        return e;
    }

    pub fn arm(t: *Tap, on: bool) void {
        _ = t.arm_seq.fetchAdd(1, .acq_rel);
        t.mode.store(@backingInt(if (on) Mode.running else Mode.off), .release);
    }

    /// Disarms only the running mode a delayed input callback observed. A Pause that already switched the tap to
    /// Escape-only (or a Resume that re-armed it) is left intact; Stop uses `arm(false)` to clear every mode.
    pub fn disarmRunning(t: *Tap) void {
        _ = t.mode.cmpxchgStrong(@backingInt(Mode.running), @backingInt(Mode.off), .acq_rel, .acquire);
    }

    pub fn isRunning(t: *const Tap) bool {
        return t.mode.load(.acquire) == @backingInt(Mode.running);
    }

    pub fn isEscapeOnly(t: *const Tap) bool {
        return t.mode.load(.acquire) == @backingInt(Mode.escape_only);
    }

    /// Disarmed except for Escape (a paused task stays stoppable while the bar is hidden).
    pub fn armEscapeOnly(t: *Tap) void {
        t.mode.store(@backingInt(Mode.escape_only), .release);
    }

    pub fn stop(t: *Tap) void {
        t.mode.store(@backingInt(Mode.off), .release);
        {
            t.life_mu.lock();
            defer t.life_mu.unlock();
            t.shutdown.store(true, .release);
            if (t.run_loop) |rl| cf.CFRunLoopStop(rl);
        }
        if (t.thread) |th| {
            th.join();
            t.thread = null;
        }
    }
};
