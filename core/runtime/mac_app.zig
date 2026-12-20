//! App-level state shared by the windows, the menu and the session: the loaded settings, the window language and the
//! single place where a change is stored and its effects applied. Main thread only. Changes never touch a running
//! task: the session replaces its idle runtime when it is next idle (`changed`).
const std = @import("std");
const settings_mod = @import("app_settings.zig");
const strings = @import("mac_app_strings.zig");
const hud = @import("mac_float_hud.zig");
const mic = @import("mac_mic.zig");
const key = @import("mac_openai_key.zig");
const prefs_domain = @import("prefs_domain.zig");
const kit = @import("mac_ui_kit.zig");

pub const Settings = settings_mod.Settings;
pub const Lang = strings.Lang;

var cur: Settings = .{};
var loaded = false;
var changed: ?*const fn () void = null;

/// Loads (and migrates) the settings once and applies the parts the rest of the app reads directly.
pub fn init(on_change: *const fn () void) void {
    changed = on_change;
    if (loaded) return;
    cur = settings_mod.load(prefs_domain.isDefault() and key.inKeychain());
    loaded = true;
    apply();
}

pub fn get() Settings {
    return cur;
}

pub fn lang() Lang {
    return settings_mod.resolveLang(cur.language, kit.systemLanguage());
}

pub fn tr(s: strings.Str) []const u8 {
    return strings.tr(lang(), s);
}

/// True when the user chose local-only execution.
pub fn localOnly() bool {
    return cur.mode == .local;
}

/// Dictation may start only if the user allowed it, the run is not typed-only, and AI-assisted mode with a key can
/// transcribe it (speech goes to OpenAI). The caller still needs an explicit user action to start it.
pub fn dictationAllowed(typed_only: bool) bool {
    return !typed_only and cur.dictation and cur.mode == .ai and key.present();
}

/// Re-applies the window language to the floating bar (it picks the system language when it is created).
pub fn applyLanguage() void {
    hud.setLanguage(lang());
}

fn apply() void {
    hud.setLanguage(lang());
    mic.preferred_uid = @splat(0);
    const uid = cur.micUid();
    @memcpy(mic.preferred_uid[0..uid.len], uid);
}

/// Stores `next` and applies it. Returns false when the preferences could not be written (the old value stays in effect).
pub fn commit(next: Settings) bool {
    if (!settings_mod.store(next)) return false;
    const mode_changed = next.mode != cur.mode;
    cur = next;
    apply();
    if (mode_changed) if (changed) |cb| cb();
    return true;
}

/// For key changes that alter what a new runtime would use without changing a setting.
pub fn notifyChanged() void {
    if (changed) |cb| cb();
}
