//! The preferences domain of the app: `dev.moonwake.agent`, the bundle identifier. A fixture run selects another
//! `dev.moonwake.*` domain once, at startup, through the typed `--prefs-domain` option of the app command, so an
//! experiment never reads or writes a real profile. There is no environment variable for this.
const std = @import("std");

pub const default_name = "dev.moonwake.agent";

var active: []const u8 = default_name;

pub fn name() []const u8 {
    return active;
}

pub fn isDefault() bool {
    return std.mem.eql(u8, active, default_name);
}

/// Selects the domain for the rest of the process. Returns false, changing nothing, for a name outside our namespace.
/// Call before the first read of any preference.
pub fn select(v: []const u8) bool {
    active = accept(v) orelse return false;
    return true;
}

/// A redirect is honored only for names inside our own namespace, so the variable can never point the app at some
/// other application's preferences.
pub fn accept(v: []const u8) ?[]const u8 {
    const prefix = "dev.moonwake.";
    if (v.len <= prefix.len or v.len > 64 or !std.mem.startsWith(u8, v, prefix)) return null;
    for (v) |c| if (!std.ascii.isAlphanumeric(c) and c != '.' and c != '-' and c != '_') return null;
    return v;
}

test "only names in our namespace redirect the domain" {
    try std.testing.expectEqualStrings("dev.moonwake.test1", accept("dev.moonwake.test1").?);
    try std.testing.expect(accept("com.apple.finder") == null);
    try std.testing.expect(accept("dev.moonwake.") == null);
    try std.testing.expect(accept("dev.moonwake.a/../b") == null);
    try std.testing.expect(accept("") == null);
}

test "select keeps the default until a valid name is given" {
    try std.testing.expect(isDefault());
    try std.testing.expect(!select("com.apple.finder"));
    try std.testing.expect(isDefault());
    try std.testing.expect(select("dev.moonwake.fixture"));
    try std.testing.expectEqualStrings("dev.moonwake.fixture", name());
    try std.testing.expect(!isDefault());
    _ = select(default_name);
}
