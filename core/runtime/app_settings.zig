//! The app's preferences as one typed value, stored as strings in the existing `dev.moonwake.agent` preferences domain
//! next to the model choice (`model_preferences.zig`). Every field here is read by real behavior: the runtime mode
//! gates remote escalation, the shortcut is registered with the system, the language drives every window, and the
//! dictation switch gates the microphone. Parsing is pure and tested; only `load`/`store` touch CFPreferences.
//!
//! Migration (`schema` 1): a profile written before this model existed has no `Schema` value. Its mode is inferred
//! once from what the user had already set up (a stored OpenAI key keeps AI-assisted behavior; nothing stored starts
//! local). A profile with earlier values skips the welcome window; a fresh install does not. The result is written so
//! the inference never runs again.
const std = @import("std");
const builtin = @import("builtin");
const cf = @import("cf.zig");
const strings = @import("mac_hud_strings.zig");
const prefs_domain = @import("prefs_domain.zig");

const Ref = cf.CFStringRef;
pub const Lang = strings.Lang;

pub const schema_version: u8 = 1;

pub const Mode = enum { local, ai };

/// When the app asks before acting: only for severe actions, or for every consequential one.
pub const Approval = enum { auto, ask };

/// Language preference: follow the system, or one of the six supported languages.
pub const LangPref = enum(u8) { system, en, es, pt, fr, de, it };

pub const Shortcut = struct {
    /// Carbon virtual key code.
    key: u16,
    /// Carbon modifier mask (cmdKey 0x100, shiftKey 0x200, optionKey 0x800, controlKey 0x1000).
    mods: u16,
    label: []const u8,
};

pub const cmd_key: u16 = 0x0100;
pub const shift_key: u16 = 0x0200;
pub const option_key: u16 = 0x0800;
pub const control_key: u16 = 0x1000;
const vk_space: u16 = 49;

/// Offered combinations. Each includes a modifier that keeps ordinary typing unaffected and none is a system default.
pub const shortcuts = [_]Shortcut{
    .{ .key = vk_space, .mods = option_key, .label = "⌥ Space" },
    .{ .key = vk_space, .mods = control_key | option_key, .label = "⌃⌥ Space" },
    .{ .key = vk_space, .mods = cmd_key | shift_key, .label = "⌘⇧ Space" },
    .{ .key = vk_space, .mods = control_key | shift_key, .label = "⌃⇧ Space" },
    .{ .key = vk_space, .mods = option_key | shift_key, .label = "⌥⇧ Space" },
};

pub const Settings = struct {
    mode: Mode = .local,
    approval: Approval = .auto,
    language: LangPref = .system,
    /// Index into `shortcuts`.
    shortcut: u8 = 0,
    /// Dictation may be started by the user. Off by default; the microphone is never opened without a click.
    dictation: bool = false,
    /// Unique ID of the chosen input device; empty follows the system default.
    mic_uid: [96]u8 = @splat(0),
    welcome_seen: bool = false,

    pub fn micUid(s: *const Settings) []const u8 {
        return std.mem.sliceTo(&s.mic_uid, 0);
    }

    pub fn setMicUid(s: *Settings, uid: []const u8) void {
        s.mic_uid = @splat(0);
        const n = @min(uid.len, s.mic_uid.len - 1);
        @memcpy(s.mic_uid[0..n], uid[0..n]);
    }

    pub fn sc(s: Settings) Shortcut {
        return shortcuts[if (s.shortcut < shortcuts.len) s.shortcut else 0];
    }
};

pub fn parseMode(v: []const u8) ?Mode {
    return std.meta.stringToEnum(Mode, v);
}

pub fn parseLang(v: []const u8) ?LangPref {
    return std.meta.stringToEnum(LangPref, v);
}

pub fn parseBool(v: []const u8) ?bool {
    if (std.mem.eql(u8, v, "1")) return true;
    if (std.mem.eql(u8, v, "0")) return false;
    return null;
}

/// The window language for a preference, given the language the system asks for.
pub fn resolveLang(p: LangPref, system: Lang) Lang {
    return switch (p) {
        .system => system,
        .en => .en,
        .es => .es,
        .pt => .pt,
        .fr => .fr,
        .de => .de,
        .it => .it,
    };
}

/// What a profile without `Schema` becomes. `legacy`: a value written by an earlier version exists (the saved model
/// choice) or an OpenAI key is already in the Keychain. A fresh install has neither and still sees the welcome window.
pub fn migrate(legacy: bool, has_stored_key: bool) Settings {
    return .{ .mode = if (has_stored_key) .ai else .local, .welcome_seen = legacy or has_stored_key };
}

/// Index of the first shortcut equal to (`key`, `mods`), or null.
pub fn shortcutIndex(key: u16, mods: u16) ?u8 {
    for (shortcuts, 0..) |s, i| if (s.key == key and s.mods == mods) return @intCast(i);
    return null;
}

// ------------------------------------------------------------------------------------------------ storage

extern "c" fn CFPreferencesCopyAppValue(key: Ref, domain: Ref) ?cf.CFTypeRef;
extern "c" fn CFPreferencesSetAppValue(key: Ref, value: ?Ref, domain: Ref) void;
extern "c" fn CFPreferencesAppSynchronize(domain: Ref) cf.Boolean;

fn read(comptime key: []const u8, buf: []u8) ?[]const u8 {
    const d = cf.str(prefs_domain.name()) orelse return null;
    defer cf.CFRelease(d);
    const k = cf.str(key) orelse return null;
    defer cf.CFRelease(k);
    const v = CFPreferencesCopyAppValue(k, d) orelse return null;
    defer cf.CFRelease(v);
    const r = cf.toUtf8Checked(v, buf);
    return if (r.truncated) null else r.bytes;
}

fn write(comptime key: []const u8, value: ?[]const u8) bool {
    const d = cf.str(prefs_domain.name()) orelse return false;
    defer cf.CFRelease(d);
    const k = cf.str(key) orelse return false;
    defer cf.CFRelease(k);
    const v: ?Ref = if (value) |s| (cf.str(s) orelse return false) else null;
    defer if (v) |x| cf.CFRelease(x);
    CFPreferencesSetAppValue(k, v, d);
    return CFPreferencesAppSynchronize(d) != 0;
}

fn flag(b: bool) []const u8 {
    return if (b) "1" else "0";
}

/// Reads the settings, migrating an older profile on first use. `has_stored_key` is only consulted for that migration.
pub fn load(has_stored_key: bool) Settings {
    var buf: [128]u8 = undefined;
    if (read("Schema", &buf) == null) {
        const m = migrate(read("OpenAIModelAndEffort", &buf) != null, has_stored_key);
        _ = store(m);
        return m;
    }
    var s: Settings = .{};
    if (read("ExecMode", &buf)) |v| s.mode = parseMode(v) orelse .local;
    if (read("Approvals", &buf)) |v| s.approval = std.meta.stringToEnum(Approval, v) orelse .ask;
    if (read("Language", &buf)) |v| s.language = parseLang(v) orelse .system;
    if (read("ShortcutIndex", &buf)) |v| s.shortcut = if (std.fmt.parseInt(u8, v, 10)) |i| (if (i < shortcuts.len) i else 0) else |_| 0;
    if (read("Dictation", &buf)) |v| s.dictation = parseBool(v) orelse false;
    if (read("WelcomeSeen", &buf)) |v| s.welcome_seen = parseBool(v) orelse false;
    if (read("MicDeviceUID", &buf)) |v| s.setMicUid(v);
    return s;
}

/// Persists every field. Returns false when the preferences could not be written.
pub fn store(s: Settings) bool {
    var nb: [8]u8 = undefined;
    const idx = std.fmt.bufPrint(&nb, "{d}", .{s.shortcut}) catch return false;
    var vb: [8]u8 = undefined;
    const ver = std.fmt.bufPrint(&vb, "{d}", .{schema_version}) catch return false;
    var ok = write("ExecMode", @tagName(s.mode));
    ok = write("Approvals", @tagName(s.approval)) and ok;
    ok = write("Language", @tagName(s.language)) and ok;
    ok = write("ShortcutIndex", idx) and ok;
    ok = write("Dictation", flag(s.dictation)) and ok;
    ok = write("WelcomeSeen", flag(s.welcome_seen)) and ok;
    ok = write("MicDeviceUID", if (s.micUid().len == 0) null else s.micUid()) and ok;
    return write("Schema", ver) and ok; // last: a profile with a Schema value is complete
}

test "values parse strictly and unknown text falls back" {
    try std.testing.expectEqual(Mode.ai, parseMode("ai").?);
    try std.testing.expect(parseMode("remote") == null);
    try std.testing.expectEqual(LangPref.pt, parseLang("pt").?);
    try std.testing.expect(parseLang("ja") == null);
    try std.testing.expectEqual(true, parseBool("1").?);
    try std.testing.expect(parseBool("yes") == null);
}

test "migration keeps AI-assisted behavior only for an existing key" {
    try std.testing.expectEqual(Mode.ai, migrate(false, true).mode);
    try std.testing.expectEqual(Mode.local, migrate(true, false).mode);
    try std.testing.expect(migrate(true, false).welcome_seen);
    try std.testing.expect(migrate(false, true).welcome_seen);
    try std.testing.expect(!migrate(true, true).dictation); // the microphone is never switched on by a migration
}

test "a fresh install is not migrated: it still sees the welcome window" {
    const m = migrate(false, false);
    try std.testing.expect(!m.welcome_seen);
    try std.testing.expectEqual(Mode.local, m.mode);
}

test "defaults are local, typed and private" {
    const s: Settings = .{};
    try std.testing.expectEqual(Mode.local, s.mode);
    try std.testing.expectEqual(Approval.auto, s.approval);
    try std.testing.expect(!s.dictation);
    try std.testing.expect(!s.welcome_seen);
    try std.testing.expectEqualStrings("⌥ Space", s.sc().label);
}

test "shortcut presets are unique and an out-of-range index selects the default" {
    for (shortcuts, 0..) |a, i| {
        for (shortcuts[i + 1 ..]) |b| try std.testing.expect(a.key != b.key or a.mods != b.mods);
        try std.testing.expectEqual(@as(?u8, @intCast(i)), shortcutIndex(a.key, a.mods));
    }
    const s: Settings = .{ .shortcut = 200 };
    try std.testing.expectEqualStrings(shortcuts[0].label, s.sc().label);
    try std.testing.expect(shortcutIndex(0, 0) == null);
}

test "language preference resolves against the system language" {
    try std.testing.expectEqual(Lang.es, resolveLang(.system, .es));
    try std.testing.expectEqual(Lang.de, resolveLang(.de, .es));
}

test "the device id is bounded and NUL-terminated" {
    var s: Settings = .{};
    const long: [200]u8 = @splat('A');
    s.setMicUid(&long);
    try std.testing.expectEqual(@as(usize, 95), s.micUid().len);
    s.setMicUid("");
    try std.testing.expectEqual(@as(usize, 0), s.micUid().len);
}
