//! Opens an application from what a person typed, in order of cost: the name as given (articles and an "app"
//! suffix dropped), a translated or everyday name ("calculadora", "ajustes"), then the closest installed
//! application ("calculater", "chrome"). Runs on the aux worker; every step is bounded by the PAL.
const std = @import("std");
const app_name = @import("moonwake").app_name;
const pal = @import("platform.zig");

/// Opens the application `name` stands for and returns the name that was opened (`name` itself, a static
/// alias, or a copy in `out`), or null when nothing installed matches. `launch` and `list` are the PAL's
/// launcher and application list.
pub fn openResolved(
    name: []const u8,
    timeout_ns: u64,
    out: *[app_name.max_name]u8,
    comptime launch: fn ([]const u8, u64) bool,
    comptime list: fn (*app_name.Best) void,
) ?[]const u8 {
    const c = app_name.clean(name);
    if (c.len == 0) return null;
    if (launch(c, timeout_ns)) return c;
    if (app_name.alias(c)) |a| {
        if (launch(a, timeout_ns)) return a;
    }
    var best = app_name.Best.init(c) orelse return null;
    list(&best);
    const b = best.best() orelse return null;
    if (std.ascii.eqlIgnoreCase(b, c)) return null; // the literal name already failed
    @memcpy(out[0..b.len], b);
    if (!launch(out[0..b.len], timeout_ns)) return null;
    return out[0..b.len];
}

/// `openResolved` with the platform's launcher and application list.
pub fn open(name: []const u8, timeout_ns: u64, out: *[app_name.max_name]u8) ?[]const u8 {
    return openResolved(name, timeout_ns, out, pal.openApp, pal.listApps);
}

// ------------------------------------------------------------------------------------------------ tests

const testing = std.testing;

const Fake = struct {
    var tried: [8][app_name.max_name]u8 = undefined;
    var n_tried: usize = 0;
    var lists: usize = 0;
    const installed = [_][]const u8{ "Calculator", "Calendar", "Google Chrome", "TextEdit" };

    fn reset() void {
        n_tried = 0;
        lists = 0;
    }
    fn openApp(name: []const u8, _: u64) bool {
        if (n_tried < tried.len and name.len <= app_name.max_name) {
            @memcpy(tried[n_tried][0..name.len], name);
            n_tried += 1;
        }
        for (installed) |i| if (std.mem.eql(u8, i, name)) return true;
        return false;
    }
    fn listApps(b: *app_name.Best) void {
        lists += 1;
        for (installed) |i| b.consider(i);
    }
};

fn tryOpen(name: []const u8, out: *[app_name.max_name]u8) ?[]const u8 {
    Fake.reset();
    return openResolved(name, 0, out, Fake.openApp, Fake.listApps);
}

test "exact names open without listing applications" {
    var out: [app_name.max_name]u8 = undefined;
    try testing.expectEqualStrings("Calculator", tryOpen("the Calculator app", &out).?);
    try testing.expectEqual(@as(usize, 0), Fake.lists);
    try testing.expectEqual(@as(usize, 1), Fake.n_tried);
}

test "translated names open through the alias table" {
    var out: [app_name.max_name]u8 = undefined;
    try testing.expectEqualStrings("Calculator", tryOpen("la calculadora", &out).?);
    try testing.expectEqual(@as(usize, 0), Fake.lists);
}

test "misspelled and partial names open the closest installed application" {
    var out: [app_name.max_name]u8 = undefined;
    try testing.expectEqualStrings("Calculator", tryOpen("the calculater", &out).?);
    try testing.expectEqual(@as(usize, 1), Fake.lists);
    try testing.expectEqualStrings("Google Chrome", tryOpen("chrome", &out).?);
}

test "unknown names fail after one listing and at most two launch attempts" {
    var out: [app_name.max_name]u8 = undefined;
    try testing.expect(tryOpen("spreadsheet", &out) == null);
    try testing.expectEqual(@as(usize, 1), Fake.lists);
    try testing.expectEqual(@as(usize, 1), Fake.n_tried);
    try testing.expect(tryOpen("   ", &out) == null);
    try testing.expectEqual(@as(usize, 0), Fake.n_tried);
}
