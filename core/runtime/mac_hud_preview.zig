//! Development-only preview of the floating bar. Compiled into Debug builds only (see `mac_menu.zig`); a release
//! binary contains none of this and never shows simulated data. `MOONWAKE_HUD_PREVIEW=<scene>` opens the bar in a
//! deterministic state built from synthetic snapshots, with working controls: Stop, Pause, Allow, Deny, Edit and
//! Dismiss walk the same lifecycle transitions a real task would, with no runtime, key, network or permissions.
//! `MOONWAKE_HUD_APPEARANCE=dark|light` forces the appearance, `MOONWAKE_HUD_LANG` a language, and
//! `MOONWAKE_HUD_SHARE=1` lets screen capture see the otherwise hidden window.
const std = @import("std");
const moonwake = @import("moonwake");
const tl = moonwake.task_lifecycle;
const objc = @import("mac_objc.zig");
const hud = @import("mac_float_hud.zig");
const model = @import("mac_hud_model.zig");
const strings = @import("mac_hud_strings.zig");
const act = @import("mac_hud_activity.zig");
const script = @import("mac_hud_preview_script.zig");

const Id = objc.Id;

const task_text = "Move Report.pdf from Downloads to Projects";
const long_text = "Collect every invoice from the last quarter, rename them with the vendor and date, sort them into one folder per month and send a summary to the finance team";

var snap: tl.Snapshot = .{};
var rev: u64 = 0;
var task: u64 = 0;
var mic_on = false;
var stopping_ticks: u32 = 0;
var last_rev: u64 = 0;
var lang: strings.Lang = .en;
var ack_rev: u64 = 0;
var ticker_target: Id = null;
var wave_phase: u32 = 0;

fn set(phase: tl.TaskPhase, summary: []const u8) void {
    rev += 1;
    const kind: tl.TaskKind = .model;
    var s: tl.Snapshot = .{ .task_id = task, .revision = rev, .gen = 1, .kind = kind, .phase = phase, .caps = tl.deriveCapabilities(phase, kind), .started_ns = 1, .finished_ns = 2 };
    const n = @min(summary.len, s.summary.len);
    @memcpy(s.summary[0..n], summary[0..n]);
    s.summary_len = @intCast(n);
    snap = s;
}

fn confirmText(text: []const u8) void {
    set(.awaiting_confirm, task_text);
    snap.confirm_id = 1;
    snap.confirm_action_id = 1;
    snap.confirm_kind = .action;
    const n = @min(text.len, snap.confirm_text.len);
    @memcpy(snap.confirm_text[0..n], text[0..n]);
    snap.confirm_text_len = @intCast(n);
}

fn log(kind: act.Kind, text: []const u8) void {
    hud.recordEvent(task, kind, text);
}

fn working(summary: []const u8) void {
    task += 1;
    set(.working, summary);
    log(.said, summary);
    log(.action, "Looked for Report.pdf in Downloads");
    log(.action, "Found Report.pdf");
    log(.action, "Dragged Report.pdf to Projects");
}

/// Builds the named scene. Returns false for an unknown name.
fn scene(name: []const u8) bool {
    const eq = std.mem.eql;
    if (eq(u8, name, "idle")) {
        mic_on = false;
    } else if (eq(u8, name, "listening")) {
        mic_on = true;
    } else if (eq(u8, name, "working")) {
        working(task_text);
    } else if (eq(u8, name, "working-open")) {
        working(task_text);
        want_expand = true;
    } else if (eq(u8, name, "paused")) {
        working(task_text);
        set(.paused, task_text);
        snap.pause_reason = .takeover;
    } else if (eq(u8, name, "confirm")) {
        working(task_text);
        confirmText("Move Report.pdf from Downloads to Projects?");
    } else if (eq(u8, name, "confirm-long")) {
        working(long_text);
        confirmText("Send the summary of 42 invoices to finance@example.com and attach the folder Invoices Q3 with every renamed document?");
    } else if (eq(u8, name, "stopping")) {
        working(task_text);
        set(.stopping, task_text);
    } else if (eq(u8, name, "completed")) {
        working(task_text);
        set(.completed, "Report.pdf moved to Projects");
    } else if (eq(u8, name, "unverified")) {
        working(task_text);
        set(.unverified, "Pressed Move to Projects");
    } else if (eq(u8, name, "failed")) {
        working(task_text);
        log(.failure, "Access to Projects was denied");
        set(.failed, "Access to Projects was denied");
    } else if (eq(u8, name, "stopped")) {
        working(task_text);
        set(.stopped, task_text);
    } else if (eq(u8, name, "long")) {
        working(long_text);
        want_expand = true;
    } else if (eq(u8, name, "notice")) {
        mic_on = false;
        hud.setNotice(strings.tr(lang, .notice_no_mic));
    } else return false;
    return true;
}

fn project() model.ViewModel {
    const mic: model.MicState = .{ .has_mic = scene_has_mic, .voice_on = mic_on, .partial_text = if (mic_on) "Move Report.pdf to Projects" else "" };
    const vm = model.project(&snap, mic, true, last_rev, .{ .lang = lang, .action = hud.currentAction(snap.task_id), .ack_rev = ack_rev });
    if (snap.revision > last_rev) last_rev = snap.revision;
    return vm;
}

var scene_has_mic = true;
var want_expand = false;

fn onTick(_: Id, _: Id, _: Id) callconv(.c) void {
    if (snap.phase == .stopping) {
        stopping_ticks += 1;
        if (stopping_ticks > 14) set(.stopped, task_text);
    }
    if (mic_on) {
        wave_phase +%= 1;
        const levels = [_]u32{ 300, 1800, 3600, 900, 4200, 2400, 600, 3000 };
        hud.setAudioLevel(levels[wave_phase % levels.len]);
    }
    hud.applyViewModel(project());
    maybeCapture();
    script.tick();
}

fn onSubmit(text: []const u8) void {
    working(text);
}

fn onToggleMic() void {
    mic_on = !mic_on;
}

fn onStop() void {
    switch (snap.phase) {
        .working, .starting, .paused, .awaiting_confirm => {
            stopping_ticks = 0;
            set(.stopping, snap.summarySlice());
        },
        .stopping => {},
        else => hud.hide(),
    }
}

fn onPauseResume() void {
    if (snap.caps.can_pause) {
        set(.paused, snap.summarySlice());
        snap.pause_reason = .user;
    } else if (snap.caps.can_resume) {
        set(.working, snap.summarySlice());
    }
}

fn onConfirm(approved: bool, ref: model.ConfirmRef) void {
    // The preview answers only the prompt it is showing, exactly as the runtime does.
    if (ref.confirm_id != snap.confirm_id or snap.phase != .awaiting_confirm) return;
    if (approved) {
        set(.completed, "Report.pdf moved to Projects");
    } else {
        set(.stopped, snap.summarySlice());
    }
}

fn onDismiss(r: u64) void {
    ack_rev = @max(ack_rev, r);
}

fn noop() void {}

/// Opens the preview when `MOONWAKE_HUD_PREVIEW` is set. Returns false when it is not, so the app starts normally.
pub fn start() bool {
    const name_c = std.c.getenv("MOONWAKE_HUD_PREVIEW") orelse return false;
    const name = std.mem.span(name_c);
    if (!hud.init(.{
        .on_submit = onSubmit,
        .on_toggle_mic = onToggleMic,
        .on_open_settings = noop,
        .on_stop = onStop,
        .on_hide = hud.hide,
        .on_pause_resume = onPauseResume,
        .on_confirm = onConfirm,
        .on_dismiss = onDismiss,
    })) return false;
    lang = hud.language();
    if (std.c.getenv("MOONWAKE_HUD_LANG")) |l| {
        lang = strings.langFromTag(std.mem.span(l));
        hud.setLanguage(lang);
    }
    hud.previewWindow(std.c.getenv("MOONWAKE_HUD_APPEARANCE"), std.c.getenv("MOONWAKE_HUD_SHARE") != null);
    if (std.mem.eql(u8, name, "nomic")) {
        scene_has_mic = false;
    } else if (!scene(name)) {
        scene_has_mic = true;
        _ = scene("idle");
    }
    const cls_id = objc.objc_allocateClassPair(objc.cls("NSObject"), "MoonwakePreviewTicker", 0) orelse return false;
    if (objc.class_addMethod(cls_id, objc.sel("onTick:"), onTick, "v@:@") == 0) return false;
    objc.objc_registerClassPair(cls_id);
    ticker_target = objc.get(cls_id, "new");
    hud.applyViewModel(project());
    if (want_expand) hud.expandActivity(true); // after the first render: a new task starts collapsed
    // A capture run must not take focus from whatever the person is typing in.
    if (std.c.getenv("MOONWAKE_HUD_SHOT") != null or std.c.getenv("MOONWAKE_HUD_SCRIPT") != null) hud.reveal() else hud.show(if (mic_on) .voice else .prompt, scene_has_mic);
    _ = script.load();
    _ = objc.scheduleTimer(0.05, ticker_target, "onTick:");
    return true;
}

// ------------------------------------------------------------------------------------------------ capture

extern "c" fn dlsym(handle: ?*anyopaque, name: [*:0]const u8) ?*anyopaque;
extern "c" fn CFArrayCreate(alloc: ?*anyopaque, values: [*]const ?*anyopaque, n: isize, callbacks: ?*anyopaque) Id;
extern "c" fn exit(code: c_int) noreturn;

const cf = @import("cf.zig");
const CaptureFn = *const fn (rect: cf.CGRect, array: Id, image_options: u32) callconv(.c) Id;
const backdrop_w: f64 = 548;
const backdrop_h: f64 = 380;

var backdrop: Id = null;

/// A stand-in desktop behind the bar: light, saturated and dark bands, so the glass shows over varied content.
fn makeBackdrop() void {
    const win = objc.createPanel(0, 0, backdrop_w, backdrop_h, objc.style_borderless) orelse return;
    objc.setUInt(win, "setSharingType:", 1);
    objc.setBool(win, "setHasShadow:", false);
    objc.setInt(win, "setLevel:", 0); // below the floating bar
    const root = objc.view("NSView", 0, 0, backdrop_w, backdrop_h) orelse return;
    objc.setBool(root, "setWantsLayer:", true);
    const layer = objc.get(root, "layer") orelse return;
    objc.setLayerColor(layer, "setBackgroundColor:", 0.86, 0.90, 0.96, 1.0);
    const bands = [_][4]f64{ .{ 190, 0.95, 0.62, 0.30 }, .{ 330, 0.10, 0.16, 0.30 } };
    for (bands) |b| {
        const l = objc.get(objc.cls("CALayer"), "layer") orelse return;
        objc.setFrame(l, .{ .origin = .{ .x = b[0], .y = 0 }, .size = .{ .width = backdrop_w - b[0], .height = backdrop_h } });
        objc.setLayerColor(l, "setBackgroundColor:", b[1], b[2], b[3], 1.0);
        objc.set(layer, "addSublayer:", l);
    }
    objc.set(win, "setContentView:", root);
    backdrop = win;
}

/// Places the stand-in desktop around the bar's current frame and puts it behind the bar.
fn placeBackdrop() void {
    if (backdrop == null) makeBackdrop();
    const f = hud.previewFrame();
    const top = f.origin.y + f.size.height + 40;
    objc.setWindowFrame(backdrop, .{ .origin = .{ .x = f.origin.x - 60, .y = top - backdrop_h }, .size = .{ .width = backdrop_w, .height = backdrop_h } }, false);
    objc.set(backdrop, "orderFrontRegardless", null);
}

/// Writes the bar over the stand-in desktop (these two windows only, never the real desktop) as a PNG to `path`.
fn capture(path: [*:0]const u8) bool {
    const rtld_default: ?*anyopaque = @ptrFromInt(@as(usize, @bitCast(@as(isize, -2))));
    const sym = dlsym(rtld_default, "CGWindowListCreateImageFromArray") orelse return false;
    const create: CaptureFn = @ptrCast(sym);
    const inf = std.math.inf(f64);
    const null_rect: cf.CGRect = .{ .origin = .{ .x = inf, .y = inf }, .size = .{ .width = 0, .height = 0 } };
    // The array holds raw window numbers (no retain callbacks), not objects.
    var ids = [_]?*anyopaque{
        @ptrFromInt(@as(usize, @intCast(hud.previewWindowNumber()))),
        @ptrFromInt(@as(usize, @intCast(objc.getInt(backdrop, "windowNumber")))),
    };
    const arr = CFArrayCreate(null, &ids, ids.len, null);
    const img = create(null_rect, arr, 8) orelse return false; // best resolution, only the listed windows
    const init_img: *const fn (Id, Id, Id) callconv(.c) Id = @ptrCast(&objc.objc_msgSend);
    const rep = init_img(objc.get(objc.cls("NSBitmapImageRep"), "alloc"), objc.sel("initWithCGImage:"), img) orelse return false;
    const to_data: *const fn (Id, Id, usize, Id) callconv(.c) Id = @ptrCast(&objc.objc_msgSend);
    const data = to_data(rep, objc.sel("representationUsingType:properties:"), 4, null) orelse return false; // PNG
    const write: *const fn (Id, Id, Id, u8) callconv(.c) u8 = @ptrCast(&objc.objc_msgSend);
    return write(data, objc.sel("writeToFile:atomically:"), objc.str(path), 1) != 0;
}

var ticks: u32 = 0;

/// With `MOONWAKE_HUD_SHOT=<file>` set, captures once the layout has settled and exits.
pub fn maybeCapture() void {
    const path = std.c.getenv("MOONWAKE_HUD_SHOT") orelse return;
    ticks += 1;
    if (ticks == 12) placeBackdrop();
    if (ticks == 22) exit(if (capture(path)) 0 else 3);
}
