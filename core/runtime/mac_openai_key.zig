//! The OpenAI API key as the app handles it: an environment key wins, otherwise the macOS Keychain item the command
//! line shares. The key is read into a caller buffer that the caller wipes, and is never logged or shown.
const std = @import("std");
const objc = @import("mac_objc.zig");
const prefs = @import("model_preferences.zig");
const mac_sys = @import("mac_system.zig");

const account = "openai_api_key";

pub const SaveResult = enum { saved, empty_clipboard, invalid, keychain_failed };

pub fn fromEnvironment() bool {
    const p = std.c.getenv("OPENAI_API_KEY") orelse return false;
    return std.mem.span(p).len > 0;
}

pub fn inKeychain() bool {
    return mac_sys.keychainExists(account); // existence only: never reads the secret, never prompts
}

pub fn present() bool {
    return fromEnvironment() or inKeychain();
}

/// The key for a new runtime: environment first, then the Keychain. Valid until `buf` is wiped.
pub fn load(buf: *[256]u8) ?[]const u8 {
    if (std.c.getenv("OPENAI_API_KEY")) |p| {
        const s = std.mem.span(p);
        if (s.len > 0) return s;
    }
    return mac_sys.keychainLoad(account, buf);
}

/// Stores the key on the clipboard in the Keychain. The clipboard is left as it was.
pub fn saveFromClipboard() SaveResult {
    var buf: [256]u8 = undefined;
    defer std.crypto.secureZero(u8, &buf);
    const key = objc.clipboardText(&buf) orelse return .empty_clipboard;
    if (!prefs.validKey(key)) return .invalid;
    return if (mac_sys.keychainSave(account, key)) .saved else .keychain_failed;
}

pub fn remove() bool {
    return mac_sys.keychainDelete(account);
}
