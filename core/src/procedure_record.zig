//! Procedure recording from verified actions.
const std = @import("std");
const abi = @import("abi.zig");
const desk_mod = @import("desk.zig");
const resolve = @import("resolve.zig");
const policy = @import("policy.zig");
const vision = @import("vision.zig");
const Desk = desk_mod.Desk;
const testing = std.testing;
const TestDesk = desk_mod.TestDesk;
const hub_procedure = @import("procedure.zig");

const max_steps = hub_procedure.max_steps;
const max_params = hub_procedure.max_params;
const param_name_cap = hub_procedure.param_name_cap;
const name_cap = hub_procedure.name_cap;
const StepKind = hub_procedure.StepKind;
const Step = hub_procedure.Step;
const Procedure = hub_procedure.Procedure;
const Store = hub_procedure.Store;
const labelPersistable = hub_procedure.labelPersistable;
const keyConsequential = hub_procedure.keyConsequential;
const windowSignature = hub_procedure.windowSignature;

pub const RecordError = error{ NotActive, TextNotParameterized, SecureTarget, NoAnchor, Full, BadParam, ConsequentialKeyNeedsReplayConfirm };

/// Learns a procedure from executed, verified actions. One recording at a time.
pub const Recorder = struct {
    active: bool = false,
    draft: Procedure = .{},
    pending: bool = false,
    pending_step: Step = .{},
    pre_seq: u64 = 0,
    pre_hash: u64 = 0,
    pre_flags: u32 = 0,
    pre_id: u64 = 0,
    pre_title_hash: u64 = 0,
    pre_slot: u32 = 0,
    pre_dmg: u32 = 0,
    wslot: u16 = desk_mod.no_win,

    pub fn begin(r: *Recorder, name: []const u8, app: []const u8, app_hash: u64) bool {
        if (name.len == 0 or name.len > name_cap) return false;
        for (name) |c| if (!(std.ascii.isAlphanumeric(c) or c == '_' or c == '-' or c == '.')) return false;
        r.* = .{ .active = true };
        r.draft = .{ .used = true };
        @memcpy(r.draft.name[0..name.len], name);
        r.draft.name_len = @intCast(name.len);
        const an = @min(app.len, r.draft.app.len);
        @memcpy(r.draft.app[0..an], app[0..an]);
        r.draft.app_len = @intCast(an);
        r.draft.app_hash = app_hash;
        r.wslot = desk_mod.no_win;
        return true;
    }

    pub fn declareParam(r: *Recorder, name: []const u8) RecordError!u8 {
        if (!r.active) return error.NotActive;
        if (name.len == 0 or name.len > param_name_cap) return error.BadParam;
        for (name) |c| if (!(std.ascii.isAlphanumeric(c) or c == '_')) return error.BadParam;
        if (r.draft.paramIndex(name)) |i| return @intCast(i + 1);
        if (r.draft.n_params >= max_params) return error.Full;
        const i = r.draft.n_params;
        @memcpy(r.draft.params[i][0..name.len], name);
        r.draft.param_len[i] = @intCast(name.len);
        r.draft.n_params += 1;
        return i + 1;
    }

    /// Call immediately before the engine executes an action on `slot` (or a key / scroll). `param` is the parameter
    /// slot (from declareParam) that carries typed text; typed text without a parameter is refused.
    pub fn beginStep(r: *Recorder, d: *const Desk, kind: StepKind, slot: u32, param: u8, key: u32, scroll_dy: i16, frame: ?vision.Frame) RecordError!void {
        if (!r.active) return error.NotActive;
        if (r.draft.n_steps >= max_steps) return error.Full;
        var st: Step = .{ .kind = kind, .param = param, .key = key, .scroll_dy = scroll_dy };
        if (kind == .set_value and param == 0) return error.TextNotParameterized;
        if (kind == .key and keyConsequential(key)) st.consequential = true;
        r.pre_flags = 0;
        r.pre_id = 0;
        if (kind != .key) {
            const e = d.elem(slot) orelse return error.NoAnchor;
            if (e.flags & abi.AxFlag.secure != 0 or e.role == 14) return error.SecureTarget;
            st.anchor = resolve.makeAnchor(d, slot, frame) orelse return error.NoAnchor;
            if (!labelPersistable(st.anchor.role)) st.anchor.label_len = st.anchor.label_len; // kept in memory; stripped on save
            if (policy.classifyRisk(e.label[0..e.label_len], abi.ActionKind.click, false) >= 2) st.consequential = true;
            r.pre_hash = e.value_hash;
            r.pre_flags = e.flags;
            r.pre_id = e.id;
            r.pre_slot = slot;
            r.wslot = d.nodes[slot].win;
        } else {
            r.wslot = d.focus_win;
        }
        r.pending_step = st;
        r.pending = true;
        r.pre_seq = d.seq;
        r.pre_dmg = if (r.wslot != desk_mod.no_win) d.wins[r.wslot].damage_count else 0;
        r.pre_title_hash = if (r.wslot != desk_mod.no_win) d.wins[r.wslot].title_hash else 0;
    }

    const state_mask: u32 = abi.AxFlag.checked | abi.AxFlag.selected | abi.AxFlag.expanded | abi.AxFlag.enabled;

    /// Call after the action ran and the desk was refreshed. `executed_ok` is the engine's own result. The expected
    /// result is derived from what actually changed since `beginStep` (never from what was planned).
    pub fn endStep(r: *Recorder, d: *const Desk, executed_ok: bool) void {
        if (!r.active or !r.pending) return;
        r.pending = false;
        if (!executed_ok) return; // a failed action is not part of the procedure
        var st = r.pending_step;
        // Prefer a value change on the target, then state toggle, then target gone, then title change, then another
        // element's value, then an element appearing, then window damage.
        var appeared: ?u32 = null;
        var changed_other: ?u32 = null;
        var target_changed = false;
        var target_state_changed = false;
        var target_gone = false;
        if (st.kind != .key and r.pre_id != 0) {
            if (d.store.find(r.pre_id)) |cur_slot| {
                const ce = &d.store.elems[cur_slot];
                if (ce.value_hash != r.pre_hash) target_changed = true;
                if ((ce.flags & state_mask) != (r.pre_flags & state_mask)) target_state_changed = true;
            } else {
                target_gone = true;
            }
        }
        const title_changed = r.wslot != desk_mod.no_win and d.wins[r.wslot].live and r.pre_title_hash != 0 and d.wins[r.wslot].title_hash != r.pre_title_hash;
        for (d.nodes, 0..) |*nd, i| {
            if (!d.store.live[i] or nd.win == desk_mod.no_win or (r.wslot != desk_mod.no_win and nd.win != r.wslot)) continue;
            const e = &d.store.elems[i];
            if (e.ver <= r.pre_seq) continue;
            if (e.geom_ver > r.pre_seq and appeared == null and nd.nflags & desk_mod.NodeFlag.interactive != 0 and e.label_len > 0 and e.flags & abi.AxFlag.secure == 0) appeared = @intCast(i);
            // Only value-bearing controls: a static text whose label IS its content changes identity when it changes.
            if (i != r.pre_slot and e.value_len > 0 and changed_other == null and e.flags & abi.AxFlag.secure == 0) changed_other = @intCast(i);
        }
        if (target_changed) {
            st.expect = if (st.param != 0 and st.kind == .set_value) .value_is_param else .value_changed;
            st.exp_param = if (st.expect == .value_is_param) st.param else 0;
            st.exp_anchor = st.anchor;
        } else if (target_state_changed) {
            st.expect = .state_changed;
            st.exp_anchor = st.anchor;
        } else if (target_gone) {
            st.expect = .gone;
            st.exp_anchor = st.anchor;
        } else if (title_changed) {
            st.expect = .title_changed;
        } else if (changed_other) |i| {
            st.expect = .value_changed;
            st.exp_anchor = resolve.makeAnchor(d, i, null) orelse st.anchor;
        } else if (appeared) |i| {
            st.expect = .appears;
            st.exp_anchor = resolve.makeAnchor(d, i, null) orelse st.anchor;
        } else if (r.wslot != desk_mod.no_win and d.wins[r.wslot].damage_count != r.pre_dmg) {
            st.expect = .window_changed;
        }
        r.draft.steps[r.draft.n_steps] = st;
        r.draft.n_steps += 1;
    }

    /// Finish the recording. The result is untrusted-free: it came from this process's own verified actions.
    pub fn finish(r: *Recorder, d: *const Desk, store: *Store) RecordError!usize {
        if (!r.active) return error.NotActive;
        r.active = false;
        if (r.draft.n_steps == 0) return error.NoAnchor;
        if (r.wslot != desk_mod.no_win) r.draft.n_sig = windowSignature(d, r.wslot, &r.draft.sig);
        r.draft.trusted = true;
        r.draft.state = .valid;
        return store.put(&r.draft) orelse error.Full;
    }
};

// ------------------------------------------------------------------------------------------------ runner

