//! State of the native floating bar. Everything here is presentation: the task lifecycle, capabilities, identity
//! and revision stay authoritative in the runtime snapshot and arrive through `mac_hud_model.ViewModel`.
//! Only the main thread touches this state.
const cf = @import("cf.zig");
const objc = @import("mac_objc.zig");
const strings = @import("mac_hud_strings.zig");
const model = @import("mac_hud_model.zig");
const place = @import("mac_float_place.zig");
const view = @import("mac_float_hud_view.zig");
const Activity = @import("mac_hud_activity.zig").Activity;
const Wave = @import("mac_hud_wave.zig").Wave;
const History = @import("mac_float_history.zig").History;

const Id = objc.Id;

pub const Mode = enum { voice, prompt };

pub const Callbacks = struct {
    on_submit: *const fn ([]const u8) void,
    on_toggle_mic: *const fn () void,
    on_open_settings: *const fn () void,
    on_stop: *const fn () void,
    on_hide: *const fn () void,
    on_pause_resume: *const fn () void,
    /// Answers the confirmation named by `ref`; the runtime re-validates task, confirmation and action ids.
    on_confirm: *const fn (approved: bool, ref: model.ConfirmRef) void,
    /// The user dismissed the terminal result of revision `rev`.
    on_dismiss: *const fn (rev: u64) void,
};

/// The notice line: a short transient message with no lifecycle meaning (for example "No microphone").
pub const notice_cap = 160;

pub const Texts = struct {
    title: [256]u8 = undefined,
    detail: [256]u8 = undefined,
    body: [512]u8 = undefined,
    placeholder: [256]u8 = undefined,
    status: [256]u8 = undefined,
    request: [256]u8 = undefined,
};

pub const Hud = struct {
    ready: bool = false,
    visible: bool = false,
    mode: Mode = .voice,
    has_mic: bool = true,
    lang: strings.Lang = .en,
    cbs: ?Callbacks = null,

    target: Id = null,
    v: view.Views = undefined,
    img: view.Images = .{},

    /// Scalars of the last applied view model. Its strings are not kept: they point into a snapshot.
    shown: model.Mode = .idle,
    shown_rev: u64 = 0,
    shown_task: u64 = 0,
    confirm: model.ConfirmRef = .{},
    mic_visual: model.MicVisual = .off,
    can_stop: bool = false,
    applied_once: bool = false,
    /// The last applied view model; its strings point into `tx`, so it can be re-rendered without a snapshot.
    vm: model.ViewModel = .{},
    tx: Texts = .{},
    spin_on: bool = false,

    /// Disclosure state of the activity view; collapsed again for each new task.
    expanded: bool = false,
    expanded_task: u64 = 0,
    /// The field is open in the body to edit or write a request after a result; ends at the next revision.
    editing: bool = false,
    edit_rev: u64 = 0,
    /// The text of the last submitted request, restored by Edit.
    last_prompt: [256]u8 = undefined,
    last_prompt_len: u16 = 0,

    activity: Activity = .{},
    wave: Wave = .{},
    notice: [notice_cap]u8 = undefined,
    notice_len: u8 = 0,
    send_ready: bool = false,
    /// The confirmation id the user already answered, so a second click cannot answer it twice.
    answered_confirm: u64 = 0,

    placed: cf.CGPoint = .{ .x = 0, .y = 0 },
    pin: ?place.Pin = null,
    anim_until_ns: u64 = 0,
    window_h: f64 = 56,
};

pub var hud: Hud = .{};
pub var history: History = .{};

pub fn t(s: strings.Str) []const u8 {
    return strings.tr(hud.lang, s);
}
