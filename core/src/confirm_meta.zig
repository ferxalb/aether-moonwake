//! Structured description of the action a confirmation asks about, copied from the engine's own proposal (the kind
//! of input it will post, the label of the control it targets and the text it carries). It is the only source the
//! bar uses to name an action; a confirmation without it keeps the generic approval wording. Plain data, no I/O.
const std = @import("std");
const ev = @import("abi_events.zig");

pub const label_cap = 96;
pub const text_cap = 120;

/// What the confirmed action does to the target, as the engine classified it.
pub const What = enum(u8) { none, click, double_click, type_text, key, scroll, drag, press, set_text };

pub const Meta = struct {
    what: What = .none,
    label_len: u8 = 0,
    text_len: u8 = 0,
    label: [label_cap]u8 = @splat(0),
    text: [text_cap]u8 = @splat(0),

    pub fn labelSlice(m: *const Meta) []const u8 {
        return m.label[0..m.label_len];
    }

    pub fn textSlice(m: *const Meta) []const u8 {
        return m.text[0..m.text_len];
    }

    /// Builds the description; over-long strings are cut on a UTF-8 boundary.
    pub fn of(what: What, label: []const u8, text: []const u8) Meta {
        var m: Meta = .{ .what = what };
        m.label_len = @intCast(copyUtf8(&m.label, label));
        m.text_len = @intCast(copyUtf8(&m.text, text));
        return m;
    }
};

fn copyUtf8(dst: []u8, src: []const u8) usize {
    var n = @min(src.len, dst.len);
    if (n < src.len) while (n > 0 and (src[n] & 0xC0) == 0x80) : (n -= 1) {};
    @memcpy(dst[0..n], src[0..n]);
    return n;
}

/// The classification of an engine action kind (`abi.ActionKind`); `.none` for a kind that is never confirmed.
pub fn whatOf(kind: u32) What {
    const k = ev.ActionKind;
    return switch (kind) {
        k.click, k.bg_click => .click,
        k.double_click, k.bg_double_click => .double_click,
        k.type_text, k.bg_type => .type_text,
        k.key, k.bg_key => .key,
        k.scroll, k.bg_scroll => .scroll,
        k.drag => .drag,
        k.ax_press => .press,
        k.set_value => .set_text,
        else => .none,
    };
}

test "meta: kinds map to what the engine will do, unknown kinds to none" {
    try std.testing.expectEqual(What.press, whatOf(ev.ActionKind.ax_press));
    try std.testing.expectEqual(What.click, whatOf(ev.ActionKind.bg_click));
    try std.testing.expectEqual(What.set_text, whatOf(ev.ActionKind.set_value));
    try std.testing.expectEqual(What.none, whatOf(ev.ActionKind.move));
    try std.testing.expectEqual(What.none, whatOf(0));
}

test "meta: long strings are cut on a character boundary and never overflow" {
    var long: [200]u8 = undefined;
    @memset(&long, 'a');
    @memcpy(long[94..98], "😀");
    const m = Meta.of(.type_text, &long, &long);
    try std.testing.expect(m.labelSlice().len <= label_cap and m.textSlice().len <= text_cap);
    try std.testing.expect(std.unicode.utf8ValidateSlice(m.labelSlice()));
    try std.testing.expect(std.unicode.utf8ValidateSlice(m.textSlice()));
    try std.testing.expectEqualStrings("Save", Meta.of(.press, "Save", "").labelSlice());
}
