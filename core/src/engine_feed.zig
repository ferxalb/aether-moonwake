//! Engine event intake: feed, change notes and per-event application.
const std = @import("std");
const abi = @import("abi.zig");
const damage = @import("damage.zig");
const elements = @import("elements.zig");
const policy = @import("policy.zig");
const context = @import("context.zig");
const cursor_mod = @import("cursor.zig");
const Rect = abi.Rect;
const Command = abi.Command;
const config = @import("config.zig");
const max_text = config.max_text;
const hub_engine = @import("engine.zig");

const max_frame_rects = hub_engine.max_frame_rects;
const max_subsume = hub_engine.max_subsume;
const max_hash_bytes = hub_engine.max_hash_bytes;
const Class = hub_engine.Class;
const max_interests = hub_engine.max_interests;
const Engine = hub_engine.Engine;
const slice = hub_engine.Engine.slice;
const advance = hub_engine.Engine.advance;
const bumpGen = hub_engine.Engine.bumpGen;
const classifying = hub_engine.Engine.classifying;
const noteClass = hub_engine.Engine.noteClass;
const classifyRect = hub_engine.Engine.classifyRect;
const classifyAx = hub_engine.Engine.classifyAx;
const startVerify = hub_engine.Engine.startVerify;
const effectNote = hub_engine.Engine.effectNote;
const agentActing = hub_engine.Engine.agentActing;
const head = hub_engine.Engine.head;
const popAction = hub_engine.Engine.popAction;
const reject = hub_engine.Engine.reject;
const pushDone = hub_engine.Engine.pushDone;
const propose = hub_engine.Engine.propose;
const actionLane = hub_engine.Engine.actionLane;
const currentActiveLane = hub_engine.Engine.currentActiveLane;
const isForegroundAuthorized = hub_engine.Engine.isForegroundAuthorized;
const inputConflictsWithBackground = hub_engine.Engine.inputConflictsWithBackground;
const struckEl = hub_engine.Engine.struckEl;
const axCoverOn = hub_engine.Engine.axCoverOn;
const impliedDamage = hub_engine.Engine.impliedDamage;
const noteRect = hub_engine.Engine.noteRect;
const resetPending = hub_engine.Engine.resetPending;

pub fn feed(e: *Engine, now: u64, evs: []const abi.Event, accepted: *u32) abi.Status {
    e.advance(now);
    var status: abi.Status = .ok;
    for (evs, 0..) |*ev, i| {
        const st = e.apply(ev);
        e.stats.events += 1;
        switch (st) {
            .ok => {},
            .invalid => {
                e.stats.events_invalid += 1;
                status = .invalid; // keep going: one bad event must not drop the rest
            },
            else => {
                accepted.* = @intCast(i);
                return st;
            },
        }
    }
    accepted.* = @intCast(evs.len);
    return status;
}

pub fn noteChange(e: *Engine) void {
    if (e.pending_first == 0) e.pending_first = @max(e.now, 1);
    e.pending_last = e.now;
}

pub fn apply(e: *Engine, ev: *const abi.Event) abi.Status {
    switch (ev.kind) {
        abi.Ev.frame => {
            const f = ev.u.frame;
            if (f.status != abi.FrameStatus.complete) {
                if (f.status == abi.FrameStatus.idle) e.stats.frames_idle += 1;
                return if (f.status <= abi.FrameStatus.stopped) .ok else .invalid;
            }
            if (f.n_rects == 0) return .ok;
            e.seq += 1;
            const v2 = e.classifying();
            var cls: ?Class = null;
            if (f.n_rects > max_frame_rects) {
                const full: Rect = .{ .x = 0, .y = 0, .w = @intCast(e.cfg.display_w), .h = @intCast(e.cfg.display_h) };
                e.tiles.mark(full, e.seq);
                e.win_overflow = true;
                if (v2) cls = e.classifyRect(full);
            } else {
                const rp = f.rects orelse return .invalid;
                for (rp[0..f.n_rects]) |r| {
                    e.tiles.mark(r, e.seq);
                    e.noteRect(r);
                    if (v2) if (e.classifyRect(r)) |c| {
                        cls = if (cls) |o| @fromBackingInt(@intCast(@max(@backingInt(o), @backingInt(c)))) else c;
                    };
                }
            }
            if (!v2) {
                if (e.tiles.dirty_count > 0) e.noteChange();
            } else if (cls) |c| e.noteClass(c);
            return .ok;
        },
        abi.Ev.ax_upsert => {
            const u = ev.u.ax;
            if (u.id == 0 or (u.label.len > 0 and u.label.ptr == null) or (u.value.len > 0 and u.value.ptr == null)) return .invalid;
            var bounded = u;
            if (bounded.label.len > max_hash_bytes) bounded.label.len = max_hash_bytes;
            if (bounded.value.len > max_hash_bytes) bounded.value.len = max_hash_bytes;
            const old_frame: ?Rect = if (e.store.get(u.id)) |el| el.frame else null;
            const ch = e.store.upsert(bounded, e.seq + 1);
            if (ch.full) {
                e.stats.ax_overflow += 1;
                e.pend_ax_resync = true; // host should prune / resend the focused subtree
                return .full;
            }
            if (!ch.geometry and !ch.content) return .ok;
            e.seq += 1;
            e.ax_change_ver = e.seq;
            const struck = if (e.store.get(u.id)) |el| struckEl(el) and e.cfg.flags & abi.ConfigFlag.trust_ax == 0 else false;
            if (ch.content and !ch.geometry and u.flags & abi.AxFlag.authoritative != 0 and u.flags & abi.AxFlag.secure == 0) {
                if (e.n_subsume < max_subsume) {
                    e.subsume[e.n_subsume] = u.frame;
                    e.n_subsume += 1;
                } else e.subsume_overflow = true;
            }
            if (e.axCoverOn()) {
                // AX-implied damage: pixels of elements AX does not describe must reach the model as pixels even
                // if the frame damage arrived earlier and was attributed to an authoritative element below.
                const described = u.flags & abi.AxFlag.authoritative != 0 and u.flags & abi.AxFlag.secure == 0 and !struck;
                // A struck element's content claims are not evidence of anything: its real pixel changes arrive
                // as frame damage, which a struck element never covers. Implying damage from its AX would let a
                // host that keeps "changing" a large element force pixels (and stale-reject every action) forever.
                if (!described and !(struck and ch.content and !ch.geometry)) e.impliedDamage(u.frame);
                if (ch.geometry) if (old_frame) |f| e.impliedDamage(f); // area revealed by a move
            }
            if (e.classifying()) {
                e.noteClass(e.classifyAx(u.id, u.frame, ch.content and !ch.geometry));
            } else e.noteChange();
            e.stats.elements = e.store.count;
            return .ok;
        },
        abi.Ev.ax_remove => {
            if (ev.u.ax_id.id == 0) return .invalid;
            const old_frame: ?Rect = if (e.store.get(ev.u.ax_id.id)) |el| el.frame else null;
            if (e.store.remove(ev.u.ax_id.id, e.seq + 1)) {
                e.seq += 1;
                e.self_press.remove(ev.u.ax_id.id);
                e.ax_change_ver = e.seq;
                if (e.axCoverOn()) e.impliedDamage(old_frame.?); // area revealed by the removal
                if (e.classifying()) e.noteClass(e.classifyAx(ev.u.ax_id.id, old_frame.?, false)) else e.noteChange();
                e.stats.elements = e.store.count;
            }
            return .ok;
        },
        abi.Ev.ax_reset => {
            e.seq += 1;
            e.store.clear(e.seq);
            e.self_press.clear(); // element ids may be reused by the new mirror
            e.ax_fx.valid = false;
            e.ax_change_ver = e.seq;
            e.stats.elements = 0;
            e.noteChange();
            return .ok;
        },
        abi.Ev.user_input => {
            const inp = ev.u.input;
            // Any human input breaks the causal chain from our own presses to what the screen shows next.
            e.self_press.clear();
            e.ax_fx.valid = false;
            if (!e.session or e.takeover) return .ok;
            // Emergency cancellation always wins immediately, regardless of lane or activity.
            if (inp.flags & abi.UserInputFlag.emergency != 0) {
                e.takeover = true;
                e.stats.takeover += 1;
                e.bumpGen(abi.GenReason.takeover);
                return .ok;
            }
            if (!e.agentActing()) return .ok;
            // Nothing is injected while a person is being asked: reaching for the answer is not a takeover.
            if (e.head()) |a| if (a.state == .awaiting_confirm) return .ok;
            if (e.cfg.flags & abi.ConfigFlag.background_first == 0) {
                // Legacy mode: any human input while acting triggers takeover.
                e.takeover = true;
                e.stats.takeover += 1;
                e.bumpGen(abi.GenReason.takeover);
                return .ok;
            }
            // Background-first mode: conflict-aware interruption.
            const lane = e.currentActiveLane();
            if (lane == abi.ExecLane.foreground_shared or lane == abi.ExecLane.none) {
                // Strict human priority during shared foreground control.
                e.takeover = true;
                e.stats.takeover += 1;
                e.bumpGen(abi.GenReason.takeover);
                return .ok;
            }
            // Background lane (semantic or window-targeted): interrupt only on conflict or uncertain context.
            if (e.inputConflictsWithBackground(inp)) {
                e.takeover = true;
                e.stats.takeover += 1;
                e.bumpGen(abi.GenReason.conflict);
            }
            return .ok;
        },
        abi.Ev.resume_agent => {
            if (e.takeover) {
                e.takeover = false;
                e.req_keyframe = true; // the model's picture is stale after a human interlude
            }
            return .ok;
        },
        abi.Ev.cancel => {
            e.bumpGen(abi.GenReason.cancel_event);
            return .ok;
        },
        abi.Ev.session => {
            const active = ev.u.session.active != 0;
            if (active == e.session) return .ok;
            e.session = active;
            e.n_interest = 0;
            e.verify = null;
            if (active) {
                e.takeover = false;
                e.req_keyframe = true;
                e.req_ax_full = true;
            } else {
                e.bumpGen(abi.GenReason.cancel_event);
                e.active_until = 0;
                e.recur = @splat(.{});
                e.windows.clear();
                e.fg_auth_until = 0;
                e.fg_auth_window = 0;
                e.resetPending();
                e.req_keyframe = false;
                e.req_ax_full = false;
                e.req_zoom = null;
            }
            return .ok;
        },
        abi.Ev.action_propose => return e.propose(ev.u.propose),
        abi.Ev.action_result => {
            const a = e.head() orelse return .invalid;
            const r = ev.u.result;
            if (a.p.action_id != r.action_id or a.state != .awaiting_result) return .invalid;
            // Evidence for AX cover: a press the host executed, on the element it targeted, under this generation.
            // The ticket taken at dispatch must still match: no human input or mirror reset since, same identity.
            if (r.ok != 0 and a.p.kind == abi.ActionKind.ax_press)
                e.self_press.accept(a.ax_ticket, e.store.get(a.p.target), e.gen, e.now +| e.cfg.effect_timeout_ns);
            if (r.ok == 0) {
                e.reject(a.p.action_id, abi.RejectReason.failed);
                e.popAction();
                if (e.act_len == 0) e.cursor.setIdle(e.gen);
            } else if (a.sent < a.text_len) {
                a.state = .confirmed; // more slices to post
            } else if (e.cfg.flags & abi.ConfigFlag.sched_plan != 0) {
                e.startVerify(a);
                e.popAction();
                if (e.act_len == 0) e.cursor.setIdle(e.gen);
            } else {
                e.pushDone(a.p.action_id);
                e.popAction();
                e.active_until = e.now +| (e.cfg.settle_ns *| 2);
                if (e.act_len == 0) e.cursor.setIdle(e.gen);
            }
            return .ok;
        },
        abi.Ev.confirm => {
            const a = e.head() orelse return .invalid;
            const c = ev.u.confirm;
            if (a.p.action_id != c.action_id or a.state != .awaiting_confirm) return .invalid;
            if (c.approved != 0) {
                a.state = .confirmed;
            } else {
                const rej_reason = if (e.needsForegroundAuth(a))
                    abi.RejectReason.foreground_required
                else
                    abi.RejectReason.denied;
                e.reject(a.p.action_id, rej_reason);
                e.popAction();
                if (e.act_len == 0) e.cursor.setIdle(e.gen);
            }
            return .ok;
        },
        abi.Ev.obs_ack => {
            const id = ev.u.ack.obs_id;
            for (e.inflight[0..e.n_inflight], 0..) |f, i| {
                if (f.id == id) {
                    e.inflight[i] = e.inflight[e.n_inflight - 1];
                    e.n_inflight -= 1;
                    return .ok;
                }
            }
            return .invalid;
        },
        abi.Ev.obs_request => {
            const r = ev.u.request;
            switch (r.what) {
                abi.ObsReq.keyframe => e.req_keyframe = true,
                abi.ObsReq.ax_full => e.req_ax_full = true,
                abi.ObsReq.zoom => {
                    if (r.rect.w <= 0 or r.rect.h <= 0) return .invalid;
                    e.req_zoom = r.rect;
                },
                else => return .invalid,
            }
            return .ok;
        },
        abi.Ev.interest => {
            const it = ev.u.interest;
            switch (it.mode) {
                abi.InterestMode.clear_all => e.n_interest = 0,
                abi.InterestMode.watch, abi.InterestMode.ignore => {
                    if (it.elem == 0 and (it.rect.w <= 0 or it.rect.h <= 0)) return .invalid;
                    if (e.n_interest == max_interests) return .full;
                    e.interests[e.n_interest] = it;
                    e.n_interest += 1;
                },
                abi.InterestMode.remove => {
                    var i: u32 = 0;
                    while (i < e.n_interest) : (i += 1) {
                        const x = e.interests[i];
                        if (x.elem == it.elem and std.meta.eql(x.rect, it.rect)) break;
                    } else return .invalid;
                    e.interests[i] = e.interests[e.n_interest - 1];
                    e.n_interest -= 1;
                },
                else => return .invalid,
            }
            e.stats.interests = e.n_interest;
            return .ok;
        },
        abi.Ev.focus => {
            const f = ev.u.focus;
            if (f.pid != e.focus_pid or f.window_id != e.focus_window_id) {
                e.seq += 1;
                e.focus_pid = f.pid;
                e.focus_window_id = f.window_id;
                e.focus_ver = e.seq;
                if (e.verify != null) e.effectNote(.{}, 0, .trigger, true);
                if (e.session) {
                    // In background-first mode, focus changes do not force a keyframe while background actions execute.
                    if (e.cfg.flags & abi.ConfigFlag.background_first == 0 or
                        e.currentActiveLane() == abi.ExecLane.foreground_shared)
                    {
                        e.req_keyframe = true;
                        e.noteChange();
                    }
                }
            }
            return .ok;
        },
        abi.Ev.speech_onset => {
            // Voice barge-in: stops audio playback and cancels the current model
            // response immediately, WITHOUT cancelling in-flight desktop actions or raising takeover.
            if (ev.u.speech_onset.active != 0) {
                e.pend_audio_stop = true;
                e.pend_provider_cancel = true;
            }
            return .ok;
        },
        abi.Ev.correction => {
            const c = ev.u.correction;
            if (c.text.len > 0 and c.text.ptr == null) return .invalid;
            e.bumpGen(abi.GenReason.correction);
            // A correction is the user speaking: it can widen what was asked for, or (negated) withdraw it.
            const asked = policy.intentCats(c.text.slice());
            e.intent_cats = if (asked == 0) 0 else e.intent_cats | asked;
            if (c.text.len > 0) {
                e.ctx.push(e.now, e.gen, context.TurnRole.correction, c.text.slice());
            }
            if (e.session and c.mode == 0) {
                e.takeover = false;
                e.req_keyframe = true;
                e.noteChange();
            }
            return .ok;
        },
        abi.Ev.provider_caps => {
            const pc = ev.u.provider_caps;
            e.provider_flags = pc.flags;
            if (pc.patch_px >= 8 and pc.patch_px <= 1024) e.cfg.patch_px = pc.patch_px;
            if (pc.keyframe_token_cap > 0) e.cfg.keyframe_token_cap = pc.keyframe_token_cap;
            if (pc.token_budget_per_min > 0) e.cfg.token_budget_per_min = pc.token_budget_per_min;
            return .ok;
        },
        abi.Ev.window_state => {
            const ws = ev.u.window_state;
            if (ws.window_id == 0) return .invalid;
            const res = e.windows.upsert(ws, e.seq + 1);
            if (res.changed) {
                e.seq += 1;
                if (e.verify != null) e.effectNote(ws.bounds, 0, .trigger, true);
                // Update cursor window-relative coordinates if tracking this window.
                if (e.cursor.state.window_id == ws.window_id) {
                    if (ws.flags & (abi.WindowFlag.closed | abi.WindowFlag.off_workspace) != 0) {
                        e.cursor.state.visible = 0;
                        e.cursor.dirty = true;
                    } else {
                        e.cursor.updateWindowCoords(ws.bounds);
                    }
                }
            }
            return .ok;
        },
        abi.Ev.foreground_auth => {
            const fa = ev.u.foreground_auth;
            if (fa.authorized != 0) {
                const dur = if (fa.duration_ns == 0) 30 * std.time.ns_per_s else fa.duration_ns;
                e.fg_auth_until = e.now +| dur;
                e.fg_auth_window = fa.window_id;
            } else {
                e.fg_auth_until = 0;
                e.fg_auth_window = 0;
            }
            return .ok;
        },
        else => return .invalid,
    }
}

// ------------------------------------------------------------ change classification
