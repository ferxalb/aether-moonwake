//! Action batches: execution, proposals, outcome reconciliation, notes and command queue.
const std = @import("std");
const abi = @import("abi.zig");
const provider = @import("provider.zig");
const openai = @import("openai.zig");
const json = @import("json.zig");
const keys = @import("keys.zig");
const hub_agent = @import("agent.zig");

const context = hub_agent.context;
const Outcome = hub_agent.Outcome;
const NoteKind = hub_agent.NoteKind;
const Cmd = hub_agent.Cmd;
const notes_cap = hub_agent.notes_cap;
const cmd_cap = hub_agent.cmd_cap;
const Agent = hub_agent.Agent;
const actionName = hub_agent.actionName;
const takeover = hub_agent.Agent.takeover;

pub fn dispatchFunctions(a: *Agent) void {
    for (0..a.n_fn) |i| {
        if (a.fn_dispatched[i]) continue;
        a.fn_dispatched[i] = true;
        a.fn_done[i] = false;
        a.fn_out_len[i] = 0;
        a.fn_rev[i] = a.recordCall(&a.fns[i]);
        a.push(.{ .run_function = @intCast(i) });
    }
}

pub fn clearDispatchedFns(a: *Agent) void {
    a.n_fn = 0;
    a.fn_dispatched = @splat(false);
    a.fn_done = @splat(false);
    a.fn_out_len = @splat(0);
    a.fn_rev = @splat(0);
}

pub fn commitProposals(a: *Agent) void {
    if (a.proposal_extra_batch) a.addNote("", "Only one computer call per turn is executed; the extra call was ignored.");
    if (a.proposal_extra_fn) a.addNote("", "Too many function calls in one turn; extra calls were ignored.");
    a.proposal_extra_batch = false;
    a.proposal_extra_fn = false;

    const batch_had_safety = a.have_batch and (a.batch.n_safety > 0 or a.batch.safety_present);
    var batch_malformed = false;
    if (a.have_batch) {
        if (a.batch.n_invalid > 0 or a.batch.n == 0 or a.batch.call_id_len == 0) {
            batch_malformed = true;
            var tmp: [160]u8 = undefined;
            if (a.batch.n_invalid > 0) {
                a.addNote("", std.fmt.bufPrint(&tmp, "{d} action(s) in your last call were malformed or unsupported; none of that call was executed.", .{a.batch.n_invalid}) catch "");
            } else if (a.batch.n == 0) {
                a.addNote("", "Your last computer call had no actions; nothing was executed.");
            } else {
                a.addNote("", "Your last computer call had no call_id; none of that call was executed.");
            }
            a.batch.n = 0;
            a.batch.n_safety = 0;
        }
    }

    const n_staged = a.n_fn_next;
    a.n_fn_next = 0;
    var fn_malformed = false;
    for (a.staged_fns[0..n_staged]) |*f| {
        if (f.call_id_len == 0 or f.name_len == 0) {
            fn_malformed = true;
            break;
        }
    }
    if (batch_malformed and batch_had_safety and n_staged > 0) {
        a.addNote("", "Function calls accompanying a malformed safety-gated computer call were not executed.");
        clearDispatchedFns(a);
    } else if (fn_malformed) {
        a.addNote("", "One or more function calls were malformed (missing name or call_id); none of them was executed.");
        clearDispatchedFns(a);
    } else {
        clearDispatchedFns(a);
        a.n_fn = n_staged;
        for (0..n_staged) |i| a.fns[i] = a.staged_fns[i];
    }

    if (a.have_batch and a.batch.call_id_len > 0) {
        provider.copyId(&a.pending_call, &a.pending_call_len, a.batch.callId());
    } else {
        a.pending_call_len = 0;
    }

    if (!a.have_batch and a.n_fn == 0 and !batch_malformed and !fn_malformed) return a.finish(.done);
    if ((batch_malformed or fn_malformed) and (!a.have_batch or a.batch.n == 0) and a.n_fn == 0) {
        if (a.have_batch) a.summarizeBatch();
        a.malformed += 1;
        if (a.malformed > a.cfg.max_malformed) {
            a.pushNote(.warning, "Stopped: the model repeatedly produced malformed actions.");
            return a.finish(.failed);
        }
        a.phase = .executing;
        return a.maybeBatchDone();
    }
    if (a.have_batch and a.batch.n > 0 and a.batch.n_safety > 0) {
        a.summarizeBatch();
        a.safety_proposal_id = a.next_safety_id;
        a.next_safety_id +|= 1;
        if (a.next_safety_id == 0) a.next_safety_id = 1;
        a.phase = .awaiting_safety;
        a.push(.{ .ask_safety = a.safety_proposal_id });
        return;
    }
    a.phase = .executing;
    if (a.n_fn > 0) dispatchFunctions(a);
    if (a.have_batch) {
        a.summarizeBatch();
        if (a.batch.n > 0) {
            var need: usize = 0;
            for (a.batch.actions[0..a.batch.n]) |*act| {
                switch (act.kind) {
                    .wait, .screenshot => {},
                    .type_text => {
                        const t = a.batch.text(act);
                        need += if (t.len == 0) 0 else (t.len + 255) / 256;
                        // Conservative: UTF-8 boundary backoff can add at most 3 bytes per chunk (~1 extra chunk per 85).
                        if (t.len > 256) need += (t.len / 256) + 1;
                    },
                    else => need += 1,
                }
            }
            if (a.n_exec + need > a.exec.len) {
                var exact_need: usize = 0;
                for (a.batch.actions[0..a.batch.n]) |*act| {
                    switch (act.kind) {
                        .wait, .screenshot => {},
                        .type_text => {
                            var rem = a.batch.text(act);
                            while (rem.len > 0) {
                                var cut = @min(rem.len, @as(usize, 256));
                                while (cut < rem.len and cut > 0 and (rem[cut] & 0xC0) == 0x80) cut -= 1;
                                if (cut == 0) cut = @min(rem.len, @as(usize, 256));
                                exact_need += 1;
                                rem = rem[cut..];
                            }
                        },
                        .keypress => exact_need += @intFromBool(keypressRuns(a.batch.text(act))),
                        else => exact_need += 1,
                    }
                }
                if (a.n_exec + exact_need > a.exec.len) {
                    a.addNote("", "Your last computer call expanded to too many actions; none of that call was executed.");
                    a.batch.n = 0;
                    a.batch.n_safety = 0;
                    if (a.n_fn == 0) {
                        a.malformed += 1;
                        if (a.malformed > a.cfg.max_malformed) {
                            a.pushNote(.warning, "Stopped: the model repeatedly produced malformed actions.");
                            return a.finish(.failed);
                        }
                        return a.maybeBatchDone();
                    }
                } else {
                    executeBatch(a);
                }
            } else {
                executeBatch(a);
            }
        }
    }
    a.maybeBatchDone();
}

/// A single literal character that the key table does not name: typed as text.
fn isLiteralKey(spec: []const u8) bool {
    return spec.len > 0 and spec.len <= 4 and std.mem.findScalar(u8, spec, '+') == null and (std.unicode.utf8CountCodepoints(spec) catch 0) == 1;
}

/// True when `executeBatch` turns this keypress into a proposal; unsupported keys are skipped with a note.
fn keypressRuns(spec: []const u8) bool {
    return keys.parse(spec) != null or isLiteralKey(spec);
}

pub fn executeBatch(a: *Agent) void {
    a.batch_started = true;
    const b = &a.batch;
    var i: u8 = 0;
    while (i < b.n) : (i += 1) {
        const act = &b.actions[i];
        switch (act.kind) {
            .wait => {
                a.wait_requested = true;
                continue;
            },
            .screenshot => continue,
            else => {},
        }
        var p: abi.Propose = .{ .planned_at = a.obs_seq, .gen = a.gen, .x = act.x, .y = act.y };
        switch (act.kind) {
            .click, .double_click => {
                p.kind = if (act.kind == .click) abi.ActionKind.click else abi.ActionKind.double_click;
                p.arg = @backingInt(act.button) | (keys.parseMods(b.mods(act)) << 16);
            },
            .move => p.kind = abi.ActionKind.move,
            .scroll => {
                p.kind = abi.ActionKind.scroll;
                const sx: i16 = @intCast(std.math.clamp(act.scroll_x, -32000, 32000));
                const sy: i16 = @intCast(std.math.clamp(act.scroll_y, -32000, 32000));
                p.arg = (@as(u32, @as(u16, @bitCast(sx))) << 16) | @as(u16, @bitCast(sy));
            },
            .drag => {
                p.kind = abi.ActionKind.drag;
                const end = act.points[act.n_points - 1];
                p.arg = (@as(u32, @intCast(std.math.clamp(end[0], 0, 0xFFFF))) << 16) | @as(u32, @intCast(std.math.clamp(end[1], 0, 0xFFFF)));
            },
            .keypress => {
                const spec = b.text(act);
                if (keys.parse(spec)) |ks| {
                    p.kind = abi.ActionKind.key;
                    p.arg = ks;
                } else if (isLiteralKey(spec)) {
                    p.kind = abi.ActionKind.type_text; // a single literal character key the table does not name
                    p.text = .{ .ptr = spec.ptr, .len = @intCast(spec.len) };
                } else {
                    var tmp: [160]u8 = undefined;
                    a.addNote("", std.fmt.bufPrint(&tmp, "Key combination \"{s}\" is not supported and was not pressed.", .{spec}) catch "");
                    continue;
                }
            },
            .type_text => {
                // The engine accepts at most max_text bytes per proposal: split on UTF-8 boundaries.
                var t = b.text(act);
                while (t.len > 0) {
                    var cut = @min(t.len, @as(usize, 256));
                    while (cut < t.len and cut > 0 and (t[cut] & 0xC0) == 0x80) cut -= 1;
                    if (cut == 0) cut = @min(t.len, @as(usize, 256));
                    var q = p;
                    q.kind = abi.ActionKind.type_text;
                    q.text = .{ .ptr = t.ptr, .len = @intCast(cut) };
                    a.proposeAction(q, i);
                    t = t[cut..];
                }
                continue;
            },
            .wait, .screenshot => unreachable,
        }
        a.proposeAction(p, i);
    }
    a.maybeBatchDone();
}

pub fn proposeAction(a: *Agent, p_in: abi.Propose, index: u8) void {
    if (a.n_exec == a.exec.len) return;
    var p = p_in;
    p.action_id = a.next_action_id;
    a.next_action_id += 1;
    var tb: [96]u8 = undefined;
    const rev = a.ctx.add(.tool_call, .local, a.gen, 0, callText(a, &tb, index)) catch 0;
    a.exec[a.n_exec] = .{ .id = p.action_id, .action = index, .rev = rev };
    a.n_exec += 1;
    a.push(.{ .propose = p });
}

/// Context text of one proposed action. Typed text is never retained (it may be a secret): only its length.
fn callText(a: *const Agent, buf: []u8, index: u8) []const u8 {
    const act = &a.batch.actions[index];
    const name = actionName(&a.batch, index);
    return (switch (act.kind) {
        .click, .double_click, .move, .scroll, .drag => std.fmt.bufPrint(buf, "{s}@{d},{d}", .{ name, act.x, act.y }),
        .type_text => std.fmt.bufPrint(buf, "type {d} bytes", .{a.batch.text(act).len}),
        .keypress => std.fmt.bufPrint(buf, "keypress", .{}),
        else => std.fmt.bufPrint(buf, "{s}", .{name}),
    }) catch name;
}

pub fn maybeBatchDone(a: *Agent) void {
    if (a.phase != .executing) return;
    if (a.resp_state != .completed and a.resp_state != .incomplete) return;
    for (a.exec[0..a.n_exec]) |e| if (!e.resolved) return;
    for (a.fn_done[0..a.n_fn]) |d| if (!d) return;
    // Every proposal is resolved: observe the result and continue (incomplete responses already dropped remote state).
    a.n_exec = 0;
    if (a.resp_state == .incomplete) a.have_batch = false;
    a.phase = .observing;
    a.push(.capture);
}

pub fn reconcileUncertainOutcomes(a: *Agent, cause: []const u8) void {
    if (!a.have_batch) return;
    for (a.exec[0..a.n_exec]) |e| {
        if (e.posted and !e.resolved) {
            var tmp: [320]u8 = undefined;
            const s = std.fmt.bufPrint(
                &tmp,
                "Action {d} ({s}) was sent to the host before {s}; its outcome is uncertain. Inspect the fresh screenshot to verify whether it already took effect before repeating it.",
                .{ e.action + 1, actionName(&a.batch, e.action), cause },
            ) catch continue;
            a.addNote("", s);
            const rev = a.remember(.uncertain, .verified, s);
            if (rev != 0) {
                a.unc[a.unc_next % a.unc.len] = .{ .id = e.id, .rev = rev };
                a.unc_next +%= 1;
            }
        }
    }
}

/// Engine evidence (outcome or rejection) for an action whose effect was recorded as uncertain: the uncertain
/// record is retired explicitly and the verified result takes its place. Unresolved effects stay protected.
pub fn resolveUncertain(a: *Agent, action_id: u64, reason: u32, detail: u32) void {
    for (&a.unc, 0..) |*u, k| {
        if (u.rev == 0 or u.id != action_id) continue;
        _ = a.ctx.supersede(u.rev);
        const what: []const u8 = if (reason != 0) "was not executed" else if (detail == abi.EffectDetail.none) "produced no visible change" else "took effect";
        var tmp: [160]u8 = undefined;
        const s = std.fmt.bufPrint(&tmp, "Earlier uncertain action #{d} is now engine-verified: it {s}.", .{ action_id, what }) catch return;
        a.addNote("", s);
        _ = a.ctx.add(.progress, .verified, a.gen, 0, s) catch 0;
        a.unc[k] = .{};
        return;
    }
}

pub fn noteRejection(a: *Agent, index: u8, reason: u32, rev: u32) void {
    const why: []const u8 = switch (reason) {
        abi.RejectReason.stale => "the screen changed at the target after your screenshot (stale); re-plan from the new screenshot",
        abi.RejectReason.focus_changed => "the focused window changed after your screenshot",
        abi.RejectReason.denied => "the user declined it; do not retry it without asking",
        abi.RejectReason.timeout => "the confirmation timed out",
        abi.RejectReason.takeover => "the user took over",
        abi.RejectReason.cancelled => "it was cancelled",
        abi.RejectReason.no_effect => "an earlier action in the batch had no visible effect, so the rest was not run",
        abi.RejectReason.failed => "the system refused the input",
        abi.RejectReason.secure => "the target is a secure field",
        abi.RejectReason.invalid => "it was invalid at the current screen state",
        abi.RejectReason.foreground_required => "foreground/global input requires explicit user authorization; prefer background semantic/window actions or ask first",
        abi.RejectReason.conflict => "the user interacted with the same target window; wait and re-plan from a fresh observation",
        abi.RejectReason.ax_contradiction => "accessibility metadata contradicted live window/element state; re-observe before acting",
        else => "it was rejected",
    };
    var tmp: [320]u8 = undefined;
    const s = std.fmt.bufPrint(&tmp, "Action {d} ({s}) was not executed: {s}.", .{ index + 1, actionName(&a.batch, index), why }) catch return;
    a.addNote("", s);
    a.pushNote(.warning, s);
    _ = a.ctx.add(.tool_result, .verified, a.gen, rev, s) catch 0;
    if (reason == abi.RejectReason.denied) {
        // The user decided: it must survive compaction and rotation so the model never retries it unasked.
        _ = a.remember(.decision, .verified, std.fmt.bufPrint(&tmp, "Action {d} ({s}) was declined by the user; do not retry it without asking.", .{ index + 1, actionName(&a.batch, index) }) catch s);
    }
}

pub fn noteNoEffect(a: *Agent, index: u8, rev: u32) void {
    var tmp: [200]u8 = undefined;
    const s = std.fmt.bufPrint(&tmp, "Action {d} ({s}) produced no visible change.", .{ index + 1, actionName(&a.batch, index) }) catch return;
    a.addNote("", s);
    _ = a.ctx.add(.tool_result, .verified, a.gen, rev, s) catch 0;
}

pub fn summarizeBatch(a: *Agent) void {
    var tmp: [160]u8 = undefined;
    var w = json.Writer.init(&tmp);
    for (0..a.batch.n) |i| {
        if (i > 0) w.raw("; ");
        w.raw(actionName(&a.batch, @intCast(i)));
        const act = &a.batch.actions[i];
        switch (act.kind) {
            .click, .double_click, .move, .scroll, .drag => w.print("@{d},{d}", .{ act.x, act.y }),
            .type_text => w.print(" {d} bytes", .{a.batch.text(act).len}),
            .keypress => {
                w.raw(" ");
                w.raw(a.batch.text(act));
            },
            else => {},
        }
    }
    if (a.batch.n == 0) w.print("{d} invalid action(s), none executed", .{a.batch.n_invalid});
    a.pushNote(.action, tmp[0..@min(w.len, tmp.len)]);
}

pub fn addNote(a: *Agent, prefix: []const u8, text: []const u8) void {
    const need = prefix.len + text.len + 1;
    if (a.notes_len + need > notes_cap - 48) { // bounded and counted: the request says how many were omitted
        a.notes_dropped +|= 1;
        return;
    }
    const base = a.notes_len;
    if (base > 0) {
        a.notes[base] = '\n';
        a.notes_len += 1;
    }
    @memcpy(a.notes[a.notes_len .. a.notes_len + prefix.len], prefix);
    a.notes_len += @intCast(prefix.len);
    @memcpy(a.notes[a.notes_len .. a.notes_len + text.len], text);
    a.notes_len += @intCast(text.len);
}

pub fn finish(a: *Agent, o: Outcome) void {
    if (a.phase == .idle) return;
    a.retireSafety();
    a.clearStaged();
    a.phase = .idle;
    a.outcome = o;
    a.deadline = std.math.maxInt(u64);
    a.first_event_deadline = std.math.maxInt(u64);
    a.n_exec = 0;
    a.push(.{ .finished = o });
}

pub fn push(a: *Agent, c: Cmd) void {
    if (a.cmd_len == cmd_cap) {
        // Bounded: drop the oldest note first; commands that change state are never dropped silently.
        var i: u8 = 0;
        while (i < a.cmd_len) : (i += 1) {
            const idx = (a.cmd_head + i) % cmd_cap;
            if (a.cmds[idx] == .note) {
                var j = i;
                while (j + 1 < a.cmd_len) : (j += 1) a.cmds[(a.cmd_head + j) % cmd_cap] = a.cmds[(a.cmd_head + j + 1) % cmd_cap];
                a.cmd_len -= 1;
                break;
            }
        } else return; // full of state commands: impossible by construction (bounded per step)
    }
    a.cmds[(a.cmd_head + a.cmd_len) % cmd_cap] = c;
    a.cmd_len += 1;
}

pub fn pushNote(a: *Agent, kind: NoteKind, text: []const u8) void {
    // Notes borrow agent storage: copy into a rotating slot so a queued note is not overwritten by the next.
    a.push(.{ .note = .{ .kind = kind, .text = a.stashNote(text) } });
}

pub fn stashNote(a: *Agent, text: []const u8) []const u8 {
    const slot = &a.note_ring[a.note_slot];
    a.note_slot = (a.note_slot + 1) % 8;
    const n = @min(text.len, slot.len);
    @memcpy(slot[0..n], text[0..n]);
    return slot[0..n];
}
