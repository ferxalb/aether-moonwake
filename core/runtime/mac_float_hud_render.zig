//! Renders the stored view model into the floating bar: the header row (glyph or spinner, title and detail or the
//! editable field, and the control slots), then the body and the window height. Called only when something
//! changed; a steady state makes no AppKit call.
const std = @import("std");
const objc = @import("mac_objc.zig");
const glass = @import("mac_glass.zig");
const layout = @import("mac_hud_layout.zig");
const model = @import("mac_hud_model.zig");
const wave = @import("mac_hud_wave.zig");
const body = @import("mac_float_hud_body.zig");
const st = @import("mac_float_hud_state.zig");

const Id = objc.Id;
const hud = &st.hud;
const t = st.t;

var title_c: body.Cache = .{};
var detail_c: body.Cache = .{};
var action_c: body.Cache = .{};

fn headerInput(m: model.Mode) bool {
    return m == .idle or m == .listening;
}

fn fieldInBody() bool {
    const vm = &hud.vm;
    return !headerInput(vm.mode) and (hud.editing or (hud.expanded and (vm.mode == .working or vm.mode == .paused)));
}

fn tint(v: Id, color: objc.Z) void {
    objc.set(v, "setContentTintColor:", glass.systemColor(color));
}

fn toneColor(tone: model.Tone) objc.Z {
    return switch (tone) {
        .neutral => "secondaryLabelColor",
        .accent => "controlAccentColor",
        .success => "systemGreenColor",
        .caution, .paused => "systemOrangeColor",
        .danger => "systemRedColor",
    };
}

fn glyphImage(m: model.Mode) Id {
    return switch (m) {
        .idle => hud.img.moon_phase orelse hud.img.moon,
        .listening, .working => hud.img.moon,
        .paused => hud.img.pause_c,
        .confirm => hud.img.shield,
        .stopping, .stopped => hud.img.stop_c,
        .completed => hud.img.check,
        .unverified => hud.img.warn,
        .failed => hud.img.fail,
    };
}

/// A short cross-dissolve of the content when the mode changes. Replaced, not stacked, by the next change.
fn crossfade() void {
    if (glass.reduceMotion() or !hud.visible) return;
    const layer = objc.get(hud.v.canvas, "layer") orelse return;
    const tr = objc.get(objc.cls("CATransition"), "animation") orelse return;
    objc.set(tr, "setType:", objc.str("fade"));
    objc.setF64(tr, "setDuration:", glass.fade_s);
    const add: *const fn (Id, Id, Id, Id) callconv(.c) void = @ptrCast(&objc.objc_msgSend);
    add(layer, objc.sel("addAnimation:forKey:"), tr, objc.str("mode"));
}

/// A one-time bounce of the check mark on a new success (macOS 14 and later; silent where unavailable).
fn bounce() void {
    if (glass.reduceMotion() or !hud.visible) return;
    const eff = objc.cls("NSSymbolBounceEffect") orelse return;
    if (!glass.respondsTo(eff, "effect") or !glass.respondsTo(hud.v.glyph, "addSymbolEffect:")) return;
    objc.set(hud.v.glyph, "addSymbolEffect:", objc.get(eff, "effect"));
}

pub fn syncSpinner() void {
    const want = hud.vm.show_spinner and hud.visible;
    if (want == hud.spin_on) return;
    hud.spin_on = want;
    objc.set(hud.v.spinner, if (want) "startAnimation:" else "stopAnimation:", null);
}

/// The microphone slot: send while the field holds text, otherwise the dictation state.
pub fn applyMic() void {
    const v = &hud.v;
    const vm = &hud.vm;
    const sending = headerInput(vm.mode) and hud.send_ready;
    var img = hud.img.mic_off;
    var color: objc.Z = "secondaryLabelColor";
    var label = st.t(.dictate);
    var enabled = true;
    if (sending) {
        img = hud.img.send;
        color = "controlAccentColor";
        label = t(.send);
    } else switch (vm.mic_visual) {
        .listening => {
            img = hud.img.mic_on;
            color = "controlAccentColor";
            label = t(.stop_dictation);
        },
        .unavailable => {
            img = hud.img.mic_none;
            color = "tertiaryLabelColor";
            label = t(.mic_unavailable);
            enabled = false;
        },
        .off => {},
    }
    if (img != null) objc.set(v.mic, "setImage:", img);
    tint(v.mic, color);
    objc.setBool(v.mic, "setEnabled:", enabled);
    objc.set(v.mic, "setToolTip:", objc.strSlice(label));
    objc.set(v.mic, "setAccessibilityLabel:", objc.strSlice(label));
    const value = if (vm.mic_visual == .listening) t(.mic_listening) else if (vm.mic_visual == .unavailable) t(.mic_unavailable) else t(.mic_off);
    objc.set(v.mic, "setAccessibilityValue:", objc.strSlice(value));
    objc.set(v.menu_mode, "setTitle:", objc.strSlice(if (vm.mic_visual == .listening) t(.menu_type) else t(.menu_speak)));
    objc.setBool(v.menu_mode, "setEnabled:", vm.mic_visual != .unavailable);
}

/// Redraws the waveform bars from the level history (accent color, bottom-aligned around the centre line).
pub fn drawWave() void {
    const bar_w: f64 = 3;
    const step = (44.0 - bar_w) / @as(f64, wave.bars - 1);
    const tx = objc.cls("CATransaction");
    objc.invoke(tx, "begin");
    objc.setBool(tx, "setDisableActions:", true);
    const cg = objc.get(glass.systemColor("controlAccentColor"), "CGColor");
    for (hud.v.bars, 0..) |layer, i| {
        const h = wave.Wave.height(hud.wave.levels[i], 3, 18);
        objc.setFrame(layer, .{ .origin = .{ .x = @as(f64, @floatFromInt(i)) * step, .y = (20 - h) * 0.5 }, .size = .{ .width = bar_w, .height = h } });
        objc.set(layer, "setBackgroundColor:", cg);
    }
    objc.invoke(tx, "commit");
}

var holder_c: body.Cache = .{};
var holder_strong: bool = false;

/// The field's placeholder in a legible secondary color, or full strength for a live transcript.
fn setPlaceholder(text: []const u8, strong: bool, size: f64) void {
    if (holder_c.valid and holder_strong == strong and std.mem.eql(u8, holder_c.buf[0..holder_c.len], text)) return;
    const cut = model.utf8Prefix(text, holder_c.buf.len);
    @memcpy(holder_c.buf[0..cut.len], cut);
    holder_c.len = cut.len;
    holder_c.valid = true;
    holder_strong = strong;
    var values = [_]Id{ glass.systemColor(if (strong) "labelColor" else "secondaryLabelColor"), objc.font(size, 0.0) };
    var keys = [_]Id{ objc.str("NSColor"), objc.str("NSFont") };
    const dict_fn: *const fn (Id, Id, [*]Id, [*]Id, usize) callconv(.c) Id = @ptrCast(&objc.objc_msgSend);
    const dict = dict_fn(objc.cls("NSDictionary"), objc.sel("dictionaryWithObjects:forKeys:count:"), &values, &keys, values.len);
    const init_attr: *const fn (Id, Id, Id, Id) callconv(.c) Id = @ptrCast(&objc.objc_msgSend);
    const attr = init_attr(objc.get(objc.cls("NSAttributedString"), "alloc"), objc.sel("initWithString:attributes:"), objc.strSlice(cut), dict);
    objc.set(hud.v.field, "setPlaceholderAttributedString:", attr);
    _ = objc.get(attr, "autorelease");
}

/// Applies a new view model. Does nothing when it equals what is already shown.
pub fn apply(new: model.ViewModel) void {
    var probe = new;
    const old = hud.vm;
    probe.title = old.title;
    probe.detail = old.detail;
    probe.body = old.body;
    probe.placeholder = old.placeholder;
    probe.a11y_status = old.a11y_status;
    probe.request = old.request;
    probe.announcement = old.announcement;
    probe.state_changed = old.state_changed;
    const same_text = hud.applied_once and std.mem.eql(u8, old.title, new.title) and std.mem.eql(u8, old.detail, new.detail) and
        std.mem.eql(u8, old.body, new.body) and std.mem.eql(u8, old.placeholder, new.placeholder) and std.mem.eql(u8, old.a11y_status, new.a11y_status) and std.mem.eql(u8, old.request, new.request);
    if (same_text and std.meta.eql(probe, old) and hud.ready) return;

    const mode_changed = !hud.applied_once or new.mode != old.mode;
    if (new.task_id != hud.expanded_task) {
        hud.expanded = false;
        hud.expanded_task = new.task_id;
    }
    if (hud.editing and new.revision > hud.edit_rev) hud.editing = false;
    var kept = new;
    kept.title = keep(&hud.tx.title, new.title);
    kept.detail = keep(&hud.tx.detail, new.detail);
    kept.body = keep(&hud.tx.body, new.body);
    kept.placeholder = keep(&hud.tx.placeholder, new.placeholder);
    kept.a11y_status = keep(&hud.tx.status, new.a11y_status);
    kept.request = keep(&hud.tx.request, new.request);
    hud.activity.setRequest(new.task_id, kept.request);
    kept.announcement = "";
    hud.vm = kept;
    hud.shown = new.mode;
    hud.shown_rev = new.revision;
    hud.shown_task = new.task_id;
    hud.confirm = new.confirm;
    hud.can_stop = new.show_stop;
    if (mode_changed) crossfade();
    if (new.mic_visual != .listening and hud.wave.reset()) drawWave();
    hud.mic_visual = new.mic_visual;
    hud.applied_once = true;
    render();
    if (new.success_transition) bounce();
}

fn keep(dst: []u8, src: []const u8) []const u8 {
    const cut = model.utf8Prefix(src, dst.len);
    @memcpy(dst[0..cut.len], cut);
    return dst[0..cut.len];
}

/// Renders the stored view model and the user-interface state (disclosure, editing) over it.
pub fn render() void {
    const vm = &hud.vm;
    const v = &hud.v;
    const header_input = headerInput(vm.mode);
    const in_body = fieldInBody();
    const listening = vm.mic_visual == .listening;

    glass.beginGroup(glass.fade_s);
    defer glass.endGroup();

    var c: layout.Controls = .{
        .stop = vm.show_stop,
        .dismiss = vm.show_dismiss,
        .pause = vm.show_pause or vm.show_resume,
        .action = vm.action != .none,
        .mic = header_input or listening,
        .disclosure = vm.show_disclosure,
        .wave = listening,
    };
    if (c.action) {
        body.setTitle(v.action, &action_c, t(if (vm.action == .edit) .edit else .new));
        c.action_w = body.buttonWidth(v.action, 56);
    }
    const h = layout.header(c);
    const p = body.plan(in_body);

    // Glyph or spinner, then the title block or the field.
    objc.set(v.spinner, "setAccessibilityLabel:", objc.strSlice(t(.working)));
    body.show(v.glyph, !vm.show_spinner);
    body.show(v.spinner, vm.show_spinner);
    body.put(v.glyph, h.glyph);
    body.put(v.spinner, .{ .x = h.glyph.x + (h.glyph.w - 16) * 0.5, .y = h.glyph.y + (h.glyph.h - 16) * 0.5, .w = 16, .h = 16 });
    if (glyphImage(vm.mode)) |img| objc.set(v.glyph, "setImage:", img);
    tint(v.glyph, toneColor(vm.tone));
    syncSpinner();

    body.show(v.title, !header_input);
    body.show(v.detail, !header_input and vm.detail.len > 0);
    if (!header_input) {
        body.setText(v.title, &title_c, vm.title);
        body.setText(v.detail, &detail_c, vm.detail);
        const two = vm.detail.len > 0;
        body.put(v.title, .{ .x = h.content.x, .y = if (two) 10 else 19, .w = h.content.w, .h = 18 });
        body.put(v.detail, .{ .x = h.content.x, .y = 29, .w = h.content.w, .h = 16 });
    }
    body.show(v.field, header_input or in_body);
    if (header_input) {
        body.put(v.field, .{ .x = h.content.x, .y = 17, .w = h.content.w, .h = 22 });
    }
    const holder = if (header_input) vm.placeholder else if (vm.mode == .working or vm.mode == .paused) t(.correction) else t(.prompt);
    if (header_input or in_body) setPlaceholder(holder, vm.mode == .listening and vm.placeholder.len > 0, if (in_body) 13.0 else 15.0);
    objc.set(v.field, "setAccessibilityLabel:", objc.strSlice(t(.field_label)));

    // Controls.
    body.show(v.wave_view, c.wave);
    if (c.wave) body.put(v.wave_view, h.wave);
    body.show(v.mic, c.mic);
    if (c.mic) body.put(v.mic, h.mic);
    applyMic();
    body.show(v.stop, c.stop);
    if (c.stop) {
        body.put(v.stop, h.stop);
        objc.setBool(v.stop, "setEnabled:", vm.stop_enabled);
        objc.set(v.stop, "setToolTip:", objc.strSlice(t(.stop)));
        objc.set(v.stop, "setAccessibilityLabel:", objc.strSlice(t(.stop)));
    }
    body.show(v.pause, c.pause);
    if (c.pause) {
        body.put(v.pause, h.pause);
        const img = if (vm.show_resume) hud.img.play else hud.img.pause;
        const label = t(if (vm.show_resume) .resume_ else .pause);
        if (img != null) objc.set(v.pause, "setImage:", img);
        objc.set(v.pause, "setToolTip:", objc.strSlice(label));
        objc.set(v.pause, "setAccessibilityLabel:", objc.strSlice(label));
    }
    body.show(v.disclosure, c.disclosure);
    if (c.disclosure) {
        body.put(v.disclosure, h.disclosure);
        const img = if (hud.expanded) hud.img.up else hud.img.down;
        const label = t(if (hud.expanded) .hide_activity else .show_activity);
        if (img != null) objc.set(v.disclosure, "setImage:", img);
        objc.set(v.disclosure, "setToolTip:", objc.strSlice(label));
        objc.set(v.disclosure, "setAccessibilityLabel:", objc.strSlice(label));
    }
    body.show(v.dismiss, c.dismiss);
    if (c.dismiss) {
        body.put(v.dismiss, h.dismiss);
        objc.set(v.dismiss, "setToolTip:", objc.strSlice(t(.dismiss)));
        objc.set(v.dismiss, "setAccessibilityLabel:", objc.strSlice(t(.dismiss)));
    }
    body.show(v.action, c.action);
    if (c.action) body.put(v.action, h.action);

    // Body, confirmation answers, then the window height.
    body.place_views(p);
    const asking = vm.mode == .confirm and vm.confirm.confirm_id != hud.answered_confirm;
    objc.setBool(v.deny, "setEnabled:", asking);
    objc.setBool(v.allow, "setEnabled:", asking);
    objc.setBool(v.ret, "setEnabled:", asking);
    objc.setBool(v.menu_stop, "setEnabled:", vm.stop_enabled);
    objc.set(v.surface.root, "setAccessibilityValue:", objc.strSlice(vm.a11y_status));
    body.resize(p.body.height);
}
