//! Egress redaction in the runtime: which pixels never leave the process.
//!
//! The AX worker publishes the secure fields of every snapshot (`publish`), anchored to their windows. The capture
//! worker builds the final rect set right before it encodes a screenshot for the model or an MCP client (`build`):
//! secure fields re-anchored to their windows' current positions, plus every window of an excluded application
//! (password managers by default, `MOONWAKE_REDACT_APPS` for more). Then core `redact.apply` paints them opaque on
//! a scratch copy, so the frame used for local pixel checks stays intact.
//!
//! Known limits (fail-closed where possible): secure fields are known only for the tracked application's windows;
//! other applications are covered by the excluded-application list. Window positions come from the window monitor,
//! which the capture worker refreshes (`kick`) when an observation is requested.
//!
//! Configuration, read once at runtime creation:
//!   MOONWAKE_REDACT_APPS="Signal, Messages"   additional excluded applications (exact owner names)
//!   MOONWAKE_REDACT_DEFAULTS=0                 do not exclude the built-in password-manager list
const std = @import("std");
const moonwake = @import("moonwake");
const sync = @import("sync.zig");
const runtime = @import("runtime.zig");

const redact = moonwake.redact;
const abi = moonwake.abi;
const Runtime = runtime.Runtime;
const AxCopy = Runtime.AxCopy;

pub const max_apps_csv = 512;

pub const State = struct {
    mu: sync.Mutex = .{},
    secure: [redact.max_rects]redact.Anchored = undefined,
    n: u8 = 0,
    apps: [max_apps_csv]u8 = undefined,
    apps_len: u16 = 0,
    defaults: bool = true,

    pub fn appsCsv(s: *const State) []const u8 {
        return s.apps[0..s.apps_len];
    }
};

/// Reads the redaction configuration from the environment (called once at runtime creation).
pub fn configure(s: *State) void {
    if (std.c.getenv("MOONWAKE_REDACT_APPS")) |v| {
        const t = std.mem.span(v);
        const n = @min(t.len, s.apps.len);
        @memcpy(s.apps[0..n], t[0..n]);
        s.apps_len = @intCast(n);
    }
    if (std.c.getenv("MOONWAKE_REDACT_DEFAULTS")) |v| s.defaults = !std.mem.eql(u8, std.mem.span(v), "0");
}

/// AX worker: publishes the secure fields of `c` (rects in model pixels). More than `redact.max_rects` fields merge
/// into one unanchored bounding box in the last slot, so nothing is dropped.
pub fn publish(rt: *Runtime, c: *const AxCopy) void {
    var tmp: [redact.max_rects]redact.Anchored = undefined;
    var n: usize = 0;
    for (c.nodes[0..c.n]) |*nd| {
        if (nd.flags & abi.AxFlag.secure == 0 or nd.rect.w <= 0 or nd.rect.h <= 0) continue;
        var a: redact.Anchored = .{ .rect = nd.rect, .window_id = 0, .win_x = 0, .win_y = 0 };
        if (nd.win_idx < c.n_wins) {
            const w = &c.wins[nd.win_idx];
            const o = rt.display.toModel(@floatFromInt(w.x), @floatFromInt(w.y));
            a = .{ .rect = nd.rect, .window_id = w.window_id, .win_x = o[0], .win_y = o[1] };
        }
        if (n < tmp.len) {
            tmp[n] = a;
            n += 1;
        } else {
            const last = &tmp[tmp.len - 1];
            last.* = .{ .rect = redact.boundingBox(last.rect, a.rect), .window_id = 0, .win_x = 0, .win_y = 0 };
        }
    }
    const s = &rt.redaction;
    s.mu.lock();
    defer s.mu.unlock();
    @memcpy(s.secure[0..n], tmp[0..n]);
    s.n = @intCast(n);
}

/// Capture worker: the rects to paint on the frame about to be encoded.
pub fn build(rt: *Runtime, out: *redact.Set) void {
    out.* = .{};
    const s = &rt.redaction;
    var sec: [redact.max_rects]redact.Anchored = undefined;
    var ns: usize = 0;
    {
        s.mu.lock();
        defer s.mu.unlock();
        ns = s.n;
        @memcpy(sec[0..ns], s.secure[0..ns]);
    }
    var pos: [32]redact.WinPos = undefined;
    var np: usize = 0;
    {
        rt.mon_mutex.lock();
        defer rt.mon_mutex.unlock();
        for (rt.mon_wins[0..rt.mon_n_wins]) |*w| {
            const o = rt.display.toModel(@floatFromInt(w.x), @floatFromInt(w.y));
            if (np < pos.len) {
                pos[np] = .{ .id = w.window_id, .x = o[0], .y = o[1] };
                np += 1;
            }
            if (redact.excludedApp(w.app[0..w.app_len], s.appsCsv(), s.defaults)) {
                const sz = rt.display.toModelLen(@floatFromInt(w.w), @floatFromInt(w.h));
                out.add(.{ .x = o[0], .y = o[1], .w = sz[0], .h = sz[1] }, redact.pad_px);
            }
        }
    }
    redact.addAnchored(out, sec[0..ns], pos[0..np], redact.pad_px);
}

/// Encodes the current frame for egress with every redacted rect painted. Returns the encoded bytes or null.
pub fn encodeForEgress(rt: *Runtime, out: []u8) ?[]u8 {
    var set: redact.Set = undefined;
    build(rt, &set);
    if (set.n > 0) rt.bumpStats("frames_redacted", 1);
    return rt.cap.encodeRedacted(.jpeg, rt.opts.jpeg_quality, set.slice(), out);
}
