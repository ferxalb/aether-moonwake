//! Executable GUI memory: parameterized procedures learned from verified interactions (sans-I/O).
//!
//! A procedure is a short list of structured steps. Each step names an operation, an `Anchor` (not coordinates), an
//! optional parameter slot, and the *observed* result of the step when it was recorded. A procedure is only ever
//! created from actions the engine executed and verified itself; text found on screen is data and can never become a
//! step.
//!
//! Reuse is gated, in this order, by: invalidation state, trust, parameter validation, application presence, layout
//! compatibility (what fraction of the recorded interactive controls exist now), and resolution of every step's anchor
//! at its turn. Anything ambiguous, suspect or missing stops the run and hands control back (`Fail`) instead of
//! guessing. A cached procedure cannot lower a risk decision: steps recorded as consequential force confirmation, and
//! the engine classifies the live target again at execution time.
//!
//! Never stored: typed text (always a declared parameter, supplied at run time), element values, raw pixels. Stored
//! per step: operation, role, short control label (not for text-bearing roles), hashes of context, window-relative
//! geometry, appearance prints, and what changed. Anchor patches (16x16 luma) stay in memory only.
const std = @import("std");
const abi = @import("abi.zig");
const desk_mod = @import("desk.zig");
const resolve = @import("resolve.zig");
const policy = @import("policy.zig");
const vision = @import("vision.zig");
const Desk = desk_mod.Desk;
pub const Anchor = resolve.Anchor;

pub const max_steps = 16;
pub const max_params = 4;
pub const param_name_cap = 16;
pub const param_value_cap = 120;
pub const name_cap = 24;
pub const sig_cap = 32;
pub const max_fail_streak = 3;
/// Share of the recorded interactive controls that must exist now (per 100).
pub const compat_min_pct = 60;

pub const StepKind = enum(u8) { press = 1, set_value = 2, key = 3, scroll = 4, focus = 5, select = 6 };
pub const ExpectKind = enum(u8) { none = 0, value_changed = 1, value_is_param = 2, appears = 3, gone = 4, window_changed = 5, state_changed = 6, title_changed = 7 };

pub const Step = struct {
    kind: StepKind = .press,
    param: u8 = 0, // 1-based parameter slot, 0 = none
    key: u32 = 0,
    scroll_dy: i16 = 0,
    /// Recorded as consequential (risk >= confirm level): replay always asks the human.
    consequential: bool = false,
    anchor: Anchor = .{},
    expect: ExpectKind = .none,
    exp_param: u8 = 0,
    exp_anchor: Anchor = .{},
};

pub const State = enum(u8) { valid, invalidated };

pub const Procedure = struct {
    used: bool = false,
    name_len: u8 = 0,
    name: [name_cap]u8 = undefined,
    app_hash: u64 = 0,
    app_len: u8 = 0,
    app: [24]u8 = undefined,
    n_params: u8 = 0,
    param_len: [max_params]u8 = @splat(0),
    params: [max_params][param_name_cap]u8 = undefined,
    n_steps: u8 = 0,
    steps: [max_steps]Step = undefined,
    sig: [sig_cap]u64 = @splat(0),
    n_sig: u8 = 0,
    /// Loaded from outside this process and not yet confirmed by a verified run here.
    trusted: bool = true,
    state: State = .valid,
    uses: u32 = 0,
    successes: u32 = 0,
    failures: u32 = 0,
    /// Runs that ended without proof of the result (not a success, not a defect of the procedure).
    unverified: u32 = 0,
    fail_streak: u8 = 0,

    pub fn nameSlice(p: *const Procedure) []const u8 {
        return p.name[0..p.name_len];
    }
    pub fn paramName(p: *const Procedure, i: usize) []const u8 {
        return p.params[i][0..p.param_len[i]];
    }
    pub fn paramIndex(p: *const Procedure, name: []const u8) ?usize {
        for (0..p.n_params) |i| if (std.mem.eql(u8, p.paramName(i), name)) return i;
        return null;
    }
};

pub const Store = struct {
    procs: []Procedure,

    pub fn init(procs: []Procedure) Store {
        for (procs) |*p| p.used = false;
        return .{ .procs = procs };
    }

    pub fn find(s: *const Store, name: []const u8) ?usize {
        for (s.procs, 0..) |*p, i| if (p.used and std.mem.eql(u8, p.nameSlice(), name)) return i;
        return null;
    }

    pub fn count(s: *const Store) usize {
        var n: usize = 0;
        for (s.procs) |*p| n += @intFromBool(p.used);
        return n;
    }

    /// Insert or replace by name. Null when the table is full.
    pub fn put(s: *Store, p: *const Procedure) ?usize {
        const idx = s.find(p.nameSlice()) orelse blk: {
            for (s.procs, 0..) |*q, i| if (!q.used) break :blk i;
            return null;
        };
        s.procs[idx] = p.*;
        s.procs[idx].used = true;
        return idx;
    }

    pub fn remove(s: *Store, name: []const u8) bool {
        const i = s.find(name) orelse return false;
        s.procs[i].used = false;
        return true;
    }

    /// Deterministic candidate listing: procedures whose name or app shares a word with `text` (never executed by this
    /// call; execution requires the exact name).
    pub fn candidates(s: *const Store, text: []const u8, out: []usize) usize {
        var n: usize = 0;
        for (s.procs, 0..) |*p, i| {
            if (!p.used or n >= out.len) continue;
            if (text.len == 0 or wordOverlap(p.nameSlice(), text) or policy.containsIgnoreCase(p.app[0..p.app_len], text)) {
                out[n] = i;
                n += 1;
            }
        }
        return n;
    }
};

fn wordOverlap(name: []const u8, text: []const u8) bool {
    var it = std.mem.tokenizeAny(u8, text, " _-.,:;");
    while (it.next()) |w| {
        if (w.len >= 3 and policy.containsIgnoreCase(name, w)) return true;
    }
    return false;
}

/// Roles whose labels carry user content rather than control identity: only a hash is persisted.
pub fn labelPersistable(role: u8) bool {
    return switch (role) {
        2, 6, 7, 8, 9, 10, 13 => true, // button, checkbox, radio, popup, menu item, link, tab
        else => false,
    };
}

/// Keys that submit, delete or close: always confirmed.
pub fn keyConsequential(spec: u32) bool {
    // spec = mac virtual key | modifiers << 16 (see intent.zig). Return 0x24, Keypad Enter 0x4C, Delete 0x33, Escape is harmless.
    const code = spec & 0xFFFF;
    const mods = spec >> 16;
    if (code == 0x24 or code == 0x4C or code == 0x33 or code == 0x75) return true; // return, keypad enter, backspace, forward delete
    if (mods != 0 and (code == 0x0C or code == 0x0D)) return true; // modifier + q / w
    if (@import("policy_keys.zig").classifyKey(spec).cats != 0) return true;
    return false;
}

// ------------------------------------------------------------------------------------------------ signature

fn nodeSig(role: u32, label_hash: u64) u64 {
    return Desk.semHash(role, label_hash);
}

/// Sample of the interactive controls' semantic hashes of the window `wslot` (recorded with the procedure).
pub fn windowSignature(d: *const Desk, wslot: u16, out: *[sig_cap]u64) u8 {
    var n: u8 = 0;
    for (d.nodes, 0..) |*nd, i| {
        if (nd.win != wslot or !d.store.live[i] or nd.nflags & desk_mod.NodeFlag.interactive == 0) continue;
        const e = &d.store.elems[i];
        if (e.label_len == 0 or e.role == 14) continue;
        const h = nodeSig(e.role, e.label_hash);
        var dup = false;
        for (out[0..n]) |x| dup = dup or x == h;
        if (dup) continue;
        if (n < sig_cap) {
            out[n] = h;
            n += 1;
        } else {
            // keep the numerically smallest hashes: a deterministic sample independent of element order
            var mx: usize = 0;
            for (out, 0..) |x, k| if (x > out[mx]) {
                mx = k;
            };
            if (h < out[mx]) out[mx] = h;
        }
    }
    return n;
}

/// Percent of recorded signature hashes present among the interactive controls of any window of the app.
pub fn compatibility(d: *const Desk, p: *const Procedure) u32 {
    if (p.n_sig == 0) return 100;
    var present: u32 = 0;
    for (p.sig[0..p.n_sig]) |h| {
        var found = false;
        for (d.nodes, 0..) |*nd, i| {
            if (nd.win == desk_mod.no_win or !d.store.live[i]) continue;
            const w = d.win(nd.win) orelse continue;
            if (p.app_hash != 0 and w.app_hash != p.app_hash) continue;
            const e = &d.store.elems[i];
            if (nd.nflags & desk_mod.NodeFlag.interactive != 0 and nodeSig(e.role, e.label_hash) == h) {
                found = true;
                break;
            }
        }
        present += @intFromBool(found);
    }
    return present * 100 / p.n_sig;
}

pub fn appPresent(d: *const Desk, app_hash: u64) bool {
    if (app_hash == 0) return true;
    for (d.wins) |*w| if (w.live and w.app_hash == app_hash) return true;
    return false;
}

// ------------------------------------------------------------------------------------------------ recorder

const testing = std.testing;
const TestDesk = desk_mod.TestDesk;
const procedure_record = @import("procedure_record.zig");
const procedure_run = @import("procedure_run.zig");
const procedure_codec = @import("procedure_codec.zig");
const procedure_test = @import("procedure_test.zig");
pub const RecordError = procedure_record.RecordError;
pub const Recorder = procedure_record.Recorder;
pub const Fail = procedure_run.Fail;
pub const failName = procedure_run.failName;
pub const Act = procedure_run.Act;
pub const Next = procedure_run.Next;
pub const Verify = procedure_run.Verify;
pub const Exec = procedure_run.Exec;
pub const RunOutcome = procedure_run.RunOutcome;
pub const verify = @import("verify.zig");
pub const recovery = @import("recovery.zig");
pub const Runner = procedure_run.Runner;
const hex = procedure_codec.hex;
const putHex = procedure_codec.putHex;
const putBytesHex = procedure_codec.putBytesHex;
const putAnchor = procedure_codec.putAnchor;
pub const serialize = procedure_codec.serialize;
const sanitizeToken = procedure_codec.sanitizeToken;
const parseHex = procedure_codec.parseHex;
const parseBytesHex = procedure_codec.parseBytesHex;
const kv = procedure_codec.kv;
const parseAnchor = procedure_codec.parseAnchor;
pub const LoadResult = procedure_codec.LoadResult;
pub const load = procedure_codec.load;
const testUp = procedure_test.testUp;
const Calc = procedure_test.Calc;
pub const press = procedure_test.press;

test {
    _ = procedure_record;
    _ = procedure_run;
    _ = procedure_codec;
    _ = procedure_test;
    _ = verify;
    _ = @import("procedure_verify_test.zig");
    _ = @import("procedure_recover_test.zig");
    _ = @import("procedure_uncertain_test.zig");
    _ = @import("procedure_closure_test.zig");
    _ = recovery;
}
