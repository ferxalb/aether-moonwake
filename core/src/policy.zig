//! Pure Zig action risk classification and safety policy.
//! Model output is an untrusted proposal: libmoonwake_core enforces consequential-action
//! confirmation and secure-field protection regardless of what a provider requests.
const abi = @import("abi.zig");

const consequential_keywords = [_][]const u8{
    "delete",          "remove",      "erase",      "trash",    "destroy",
    "wipe",            "send",        "submit",     "post",     "publish",
    "purchase",        "buy",         "pay",        "checkout", "order",
    "quit",            "shut down",   "restart",    "log out",  "sign out",
    "reset",           "format",      "allow",      "install",  "grant",
    "authorize",       "password",    "credential", "passkey",  "keychain",
    "system settings", "preferences", "transfer",   "wire",     "confirm payment",
};

pub fn toLowerAscii(c: u8) u8 {
    return if (c >= 'A' and c <= 'Z') c + 32 else c;
}

pub fn containsIgnoreCase(haystack: []const u8, needle: []const u8) bool {
    if (needle.len == 0) return true;
    if (needle.len > haystack.len) return false;
    var i: usize = 0;
    while (i + needle.len <= haystack.len) : (i += 1) {
        var matched = true;
        for (needle, 0..) |nc, j| {
            if (toLowerAscii(haystack[i + j]) != toLowerAscii(nc)) {
                matched = false;
                break;
            }
        }
        if (matched) return true;
    }
    return false;
}

pub fn eqlIgnoreCase(a: []const u8, b: []const u8) bool {
    if (a.len != b.len) return false;
    for (a, b) |ca, cb| {
        if (toLowerAscii(ca) != toLowerAscii(cb)) return false;
    }
    return true;
}

pub fn startsWithIgnoreCase(haystack: []const u8, prefix: []const u8) bool {
    if (prefix.len > haystack.len) return false;
    return eqlIgnoreCase(haystack[0..prefix.len], prefix);
}

/// Returns a risk level (0 = routine, 2 = consequential/requires confirmation).
pub fn classifyRisk(label: []const u8, action_kind: u32, is_secure: bool) u32 {
    if (is_secure) return 2;
    if (label.len > 0) {
        for (consequential_keywords) |kw| {
            if (containsIgnoreCase(label, kw)) return 2;
        }
    }
    // Cmd+Q / destructive key combos can also be flagged if needed; default 0 for ordinary keys.
    _ = action_kind;
    return 0;
}

const std = @import("std");
test "policy classifies consequential and secure targets" {
    try std.testing.expectEqual(@as(u32, 2), classifyRisk("Delete All", abi.ActionKind.click, false));
    try std.testing.expectEqual(@as(u32, 2), classifyRisk("Send Message", abi.ActionKind.click, false));
    try std.testing.expectEqual(@as(u32, 2), classifyRisk("Checkout Now", abi.ActionKind.click, false));
    try std.testing.expectEqual(@as(u32, 2), classifyRisk("Password", abi.ActionKind.type_text, true));
    try std.testing.expectEqual(@as(u32, 0), classifyRisk("Increment", abi.ActionKind.click, false));
    try std.testing.expectEqual(@as(u32, 0), classifyRisk("Notes", abi.ActionKind.type_text, false));
}
