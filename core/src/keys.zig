//! Key-name → key-spec mapping for model keypresses ("CMD+S", "ctrl+shift+tab", "ArrowDown", "F5").
//! Key spec: (modifiers << 16) | virtual key code, modifiers: 1 cmd, 2 shift, 4 option, 8 control (the same encoding
//! as intent.parseKeySpec). Codes are macOS ANSI virtual key codes (HIToolbox Events.h), portable constants.
const std = @import("std");
const policy = @import("policy.zig");

pub const mod_cmd: u32 = 1;
pub const mod_shift: u32 = 2;
pub const mod_opt: u32 = 4;
pub const mod_ctrl: u32 = 8;

const Entry = struct { name: []const u8, code: u16 };
const table = [_]Entry{
    .{ .name = "return", .code = 0x24 },     .{ .name = "enter", .code = 0x24 },         .{ .name = "tab", .code = 0x30 },
    .{ .name = "space", .code = 0x31 },      .{ .name = " ", .code = 0x31 },             .{ .name = "backspace", .code = 0x33 },
    .{ .name = "delete", .code = 0x33 },     .{ .name = "forwarddelete", .code = 0x75 }, .{ .name = "del", .code = 0x75 },
    .{ .name = "escape", .code = 0x35 },     .{ .name = "esc", .code = 0x35 },           .{ .name = "up", .code = 0x7E },
    .{ .name = "arrowup", .code = 0x7E },    .{ .name = "down", .code = 0x7D },          .{ .name = "arrowdown", .code = 0x7D },
    .{ .name = "left", .code = 0x7B },       .{ .name = "arrowleft", .code = 0x7B },     .{ .name = "right", .code = 0x7C },
    .{ .name = "arrowright", .code = 0x7C }, .{ .name = "home", .code = 0x73 },          .{ .name = "end", .code = 0x77 },
    .{ .name = "pageup", .code = 0x74 },     .{ .name = "pagedown", .code = 0x79 },      .{ .name = "f1", .code = 0x7A },
    .{ .name = "f2", .code = 0x78 },         .{ .name = "f3", .code = 0x63 },            .{ .name = "f4", .code = 0x76 },
    .{ .name = "f5", .code = 0x60 },         .{ .name = "f6", .code = 0x61 },            .{ .name = "f7", .code = 0x62 },
    .{ .name = "f8", .code = 0x64 },         .{ .name = "f9", .code = 0x65 },            .{ .name = "f10", .code = 0x6D },
    .{ .name = "f11", .code = 0x67 },        .{ .name = "f12", .code = 0x6F },           .{ .name = "a", .code = 0x00 },
    .{ .name = "b", .code = 0x0B },          .{ .name = "c", .code = 0x08 },             .{ .name = "d", .code = 0x02 },
    .{ .name = "e", .code = 0x0E },          .{ .name = "f", .code = 0x03 },             .{ .name = "g", .code = 0x05 },
    .{ .name = "h", .code = 0x04 },          .{ .name = "i", .code = 0x22 },             .{ .name = "j", .code = 0x26 },
    .{ .name = "k", .code = 0x28 },          .{ .name = "l", .code = 0x25 },             .{ .name = "m", .code = 0x2E },
    .{ .name = "n", .code = 0x2D },          .{ .name = "o", .code = 0x1F },             .{ .name = "p", .code = 0x23 },
    .{ .name = "q", .code = 0x0C },          .{ .name = "r", .code = 0x0F },             .{ .name = "s", .code = 0x01 },
    .{ .name = "t", .code = 0x11 },          .{ .name = "u", .code = 0x20 },             .{ .name = "v", .code = 0x09 },
    .{ .name = "w", .code = 0x0D },          .{ .name = "x", .code = 0x07 },             .{ .name = "y", .code = 0x10 },
    .{ .name = "z", .code = 0x06 },          .{ .name = "0", .code = 0x1D },             .{ .name = "1", .code = 0x12 },
    .{ .name = "2", .code = 0x13 },          .{ .name = "3", .code = 0x14 },             .{ .name = "4", .code = 0x15 },
    .{ .name = "5", .code = 0x17 },          .{ .name = "6", .code = 0x16 },             .{ .name = "7", .code = 0x1A },
    .{ .name = "8", .code = 0x1C },          .{ .name = "9", .code = 0x19 },             .{ .name = "-", .code = 0x1B },
    .{ .name = "minus", .code = 0x1B },      .{ .name = "=", .code = 0x18 },             .{ .name = "equal", .code = 0x18 },
    .{ .name = "plus", .code = 0x18 },       .{ .name = "[", .code = 0x21 },             .{ .name = "]", .code = 0x1E },
    .{ .name = ";", .code = 0x29 },          .{ .name = "'", .code = 0x27 },             .{ .name = ",", .code = 0x2B },
    .{ .name = "comma", .code = 0x2B },      .{ .name = ".", .code = 0x2F },             .{ .name = "period", .code = 0x2F },
    .{ .name = "/", .code = 0x2C },          .{ .name = "slash", .code = 0x2C },         .{ .name = "\\", .code = 0x2A },
    .{ .name = "`", .code = 0x32 },
};

pub fn modifier(name: []const u8) ?u32 {
    const M = struct { n: []const u8, m: u32 };
    const mods = [_]M{
        .{ .n = "cmd", .m = mod_cmd },   .{ .n = "command", .m = mod_cmd },  .{ .n = "meta", .m = mod_cmd },
        .{ .n = "super", .m = mod_cmd }, .{ .n = "win", .m = mod_cmd },      .{ .n = "shift", .m = mod_shift },
        .{ .n = "alt", .m = mod_opt },   .{ .n = "option", .m = mod_opt },   .{ .n = "opt", .m = mod_opt },
        .{ .n = "ctrl", .m = mod_ctrl }, .{ .n = "control", .m = mod_ctrl },
    };
    for (mods) |m| if (policy.eqlIgnoreCase(name, m.n)) return m.m;
    return null;
}

pub fn code(name: []const u8) ?u16 {
    for (table) |e| if (policy.eqlIgnoreCase(name, e.name)) return e.code;
    return null;
}

/// Parses "CMD+SHIFT+S" (or a lone modifier list for mods-held pointer actions). A literal "+" key is written "plus".
pub fn parse(spec: []const u8) ?u32 {
    var mods: u32 = 0;
    var key: ?u16 = null;
    var it = std.mem.splitScalar(u8, spec, '+');
    while (it.next()) |raw| {
        const tok = std.mem.trim(u8, raw, " \t");
        if (tok.len == 0) return null;
        if (modifier(tok)) |m| {
            mods |= m;
            continue;
        }
        if (key != null) return null; // two non-modifier keys
        key = code(tok) orelse return null;
    }
    const k = key orelse return null;
    return (mods << 16) | k;
}

/// Modifier mask only ("CMD+SHIFT"), for pointer actions with held keys.
pub fn parseMods(spec: []const u8) u32 {
    var mods: u32 = 0;
    var it = std.mem.splitScalar(u8, spec, '+');
    while (it.next()) |raw| mods |= modifier(std.mem.trim(u8, raw, " \t")) orelse 0;
    return mods;
}

test "model key names map to mac key specs" {
    try std.testing.expectEqual(@as(?u32, (mod_cmd << 16) | 0x01), parse("CMD+S"));
    try std.testing.expectEqual(@as(?u32, ((mod_ctrl | mod_shift) << 16) | 0x30), parse("ctrl+shift+Tab"));
    try std.testing.expectEqual(@as(?u32, 0x7D), parse("ArrowDown"));
    try std.testing.expectEqual(@as(?u32, 0x24), parse("ENTER"));
    try std.testing.expectEqual(@as(?u32, null), parse("CMD"));
    try std.testing.expectEqual(@as(?u32, null), parse("A+B"));
    try std.testing.expectEqual(mod_cmd | mod_opt, parseMods("META+ALT"));
}
