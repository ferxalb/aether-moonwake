//! Pure Zig deterministic local command parser & intent resolver.
//! Resolves direct control commands locally in microseconds without remote inference,
//! and classifies free-form natural language as `remote_nl` for the multimodal provider.
const std = @import("std");
const policy = @import("policy.zig");

pub const IntentKind = struct {
    pub const empty: u32 = 0;
    pub const open_app: u32 = 1;
    pub const focus: u32 = 2;
    pub const find: u32 = 3;
    pub const click: u32 = 4;
    pub const double_click: u32 = 5;
    pub const right_click: u32 = 6;
    pub const type_text: u32 = 7;
    pub const press_key: u32 = 8;
    pub const scroll: u32 = 9;
    pub const list_windows: u32 = 10;
    pub const list_elements: u32 = 11;
    pub const stop: u32 = 12;
    pub const resume_agent: u32 = 13;
    pub const help: u32 = 14;
    pub const pick_candidate: u32 = 15;
    pub const remote_nl: u32 = 16;
    pub const unsupported_key: u32 = 17;
};

pub const Intent = extern struct {
    kind: u32 = IntentKind.empty,
    arg: u32 = 0, // keySpec for press_key, candidate index (1-based) for pick_candidate
    dx: i16 = 0,
    dy: i16 = 0,
    arg_off: u32 = 0, // byte offset into original input for trimmed/unquoted payload
    arg_len: u32 = 0, // byte length of payload
    _pad: u32 = 0,
};

const Range = struct { start: usize, end: usize };

fn isSpace(c: u8) bool {
    return c == ' ' or c == '\t' or c == '\n' or c == '\r';
}

fn trimRange(s: []const u8, start_in: usize, end_in: usize) Range {
    var a = start_in;
    var b = end_in;
    while (a < b and isSpace(s[a])) a += 1;
    while (b > a and isSpace(s[b - 1])) b -= 1;
    return .{ .start = a, .end = b };
}

fn unquoteRange(s: []const u8, start_in: usize, end_in: usize) Range {
    if (end_in >= start_in + 2) {
        const first = s[start_in];
        const last = s[end_in - 1];
        if ((first == '"' and last == '"') or (first == '\'' and last == '\'')) {
            return .{ .start = start_in + 1, .end = end_in - 1 };
        }
    }
    return .{ .start = start_in, .end = end_in };
}

fn stripPrefix(s: []const u8, start: usize, end: usize, prefixes: []const []const u8) ?Range {
    const sub = s[start..end];
    for (prefixes) |p| {
        if (policy.startsWithIgnoreCase(sub, p)) {
            const rest = trimRange(s, start + p.len, end);
            if (rest.end > rest.start) return rest;
        }
    }
    return null;
}

/// A request that chains steps ("open Safari and search", "abre Notas y escribe") needs the model.
fn isCompound(payload: []const u8) bool {
    for ([_][]const u8{ " and ", " then ", " y ", " luego ", " después ", " despues " }) |c| {
        if (policy.containsIgnoreCase(payload, c)) return true;
    }
    return false;
}

/// Drops a leading article from an application name: "open the calculator" and "abre la calculadora" name
/// "calculator" and "calculadora".
fn skipArticle(s: []const u8, r: Range) Range {
    for ([_][]const u8{ "the ", "a ", "an ", "my ", "la ", "el ", "los ", "las ", "mi " }) |a| {
        if (policy.startsWithIgnoreCase(s[r.start..r.end], a)) {
            const rest = trimRange(s, r.start + a.len, r.end);
            if (rest.end > rest.start) return rest;
        }
    }
    return r;
}

// macOS Carbon virtual key codes (HIToolbox/Events.h) — portable constants, no OS headers needed.
const KeyEntry = struct { name: []const u8, code: u16 };
const key_table = [_]KeyEntry{
    .{ .name = "return", .code = 0x24 },
    .{ .name = "enter", .code = 0x24 },
    .{ .name = "tab", .code = 0x30 },
    .{ .name = "space", .code = 0x31 },
    .{ .name = "delete", .code = 0x33 },
    .{ .name = "backspace", .code = 0x33 },
    .{ .name = "escape", .code = 0x35 },
    .{ .name = "esc", .code = 0x35 },
    .{ .name = "up", .code = 0x7E },
    .{ .name = "down", .code = 0x7D },
    .{ .name = "left", .code = 0x7B },
    .{ .name = "right", .code = 0x7C },
    .{ .name = "home", .code = 0x73 },
    .{ .name = "end", .code = 0x77 },
    .{ .name = "pageup", .code = 0x74 },
    .{ .name = "pagedown", .code = 0x79 },
    .{ .name = "[", .code = 0x21 },
    .{ .name = "]", .code = 0x1E },
    .{ .name = "a", .code = 0x00 },
    .{ .name = "b", .code = 0x0B },
    .{ .name = "c", .code = 0x08 },
    .{ .name = "d", .code = 0x02 },
    .{ .name = "e", .code = 0x0E },
    .{ .name = "f", .code = 0x03 },
    .{ .name = "g", .code = 0x05 },
    .{ .name = "h", .code = 0x04 },
    .{ .name = "i", .code = 0x22 },
    .{ .name = "j", .code = 0x26 },
    .{ .name = "k", .code = 0x28 },
    .{ .name = "l", .code = 0x25 },
    .{ .name = "m", .code = 0x2E },
    .{ .name = "n", .code = 0x2D },
    .{ .name = "o", .code = 0x1F },
    .{ .name = "p", .code = 0x23 },
    .{ .name = "q", .code = 0x0C },
    .{ .name = "r", .code = 0x0F },
    .{ .name = "s", .code = 0x01 },
    .{ .name = "t", .code = 0x11 },
    .{ .name = "u", .code = 0x20 },
    .{ .name = "v", .code = 0x09 },
    .{ .name = "w", .code = 0x0D },
    .{ .name = "x", .code = 0x07 },
    .{ .name = "y", .code = 0x10 },
    .{ .name = "z", .code = 0x06 },
    .{ .name = "0", .code = 0x1D },
    .{ .name = "1", .code = 0x12 },
    .{ .name = "2", .code = 0x13 },
    .{ .name = "3", .code = 0x14 },
    .{ .name = "4", .code = 0x15 },
    .{ .name = "5", .code = 0x17 },
    .{ .name = "6", .code = 0x16 },
    .{ .name = "7", .code = 0x1A },
    .{ .name = "8", .code = 0x1C },
    .{ .name = "9", .code = 0x19 },
};

pub fn parseKeySpec(raw: []const u8) ?u32 {
    var mods: u32 = 0;
    var it = std.mem.splitScalar(u8, raw, '+');
    var last_tok: []const u8 = "";
    var count: usize = 0;
    // Two-pass or track previous token as modifier
    var prev: ?[]const u8 = null;
    while (it.next()) |part| {
        const r = trimRange(part, 0, part.len);
        const tok = part[r.start..r.end];
        if (tok.len == 0) return null;
        if (prev) |m| {
            if (policy.eqlIgnoreCase(m, "cmd") or policy.eqlIgnoreCase(m, "command") or policy.eqlIgnoreCase(m, "meta")) {
                mods |= 1;
            } else if (policy.eqlIgnoreCase(m, "shift")) {
                mods |= 2;
            } else if (policy.eqlIgnoreCase(m, "opt") or policy.eqlIgnoreCase(m, "option") or policy.eqlIgnoreCase(m, "alt")) {
                mods |= 4;
            } else if (policy.eqlIgnoreCase(m, "ctrl") or policy.eqlIgnoreCase(m, "control")) {
                mods |= 8;
            } else return null;
        }
        prev = tok;
        last_tok = tok;
        count += 1;
    }
    if (count == 0) return null;
    for (key_table) |k| {
        if (policy.eqlIgnoreCase(last_tok, k.name)) {
            return (mods << 16) | @as(u32, k.code);
        }
    }
    return null;
}

fn parseUint(s: []const u8) ?u32 {
    if (s.len == 0) return null;
    var val: u32 = 0;
    for (s) |c| {
        if (c < '0' or c > '9') return null;
        val = std.math.mul(u32, val, 10) catch return null;
        val = std.math.add(u32, val, c - '0') catch return null;
    }
    return val;
}

pub fn parse(input: []const u8) Intent {
    const tr = trimRange(input, 0, input.len);
    if (tr.end <= tr.start) return .{ .kind = IntentKind.empty };
    const s = input[tr.start..tr.end];

    // Candidate pick: "1".."9" or "#1".."#9"
    {
        const pick_slice = if (s[0] == '#') s[1..] else s;
        if (parseUint(pick_slice)) |num| {
            if (num >= 1 and num <= 9) {
                return .{ .kind = IntentKind.pick_candidate, .arg = num };
            }
        }
    }

    // Immediate control verbs
    if (policy.eqlIgnoreCase(s, "stop") or policy.eqlIgnoreCase(s, "cancel") or
        policy.eqlIgnoreCase(s, "abort") or policy.eqlIgnoreCase(s, "halt") or
        policy.eqlIgnoreCase(s, "pause"))
    {
        return .{ .kind = IntentKind.stop };
    }
    if (policy.eqlIgnoreCase(s, "resume") or policy.eqlIgnoreCase(s, "continue")) {
        return .{ .kind = IntentKind.resume_agent };
    }
    if (policy.eqlIgnoreCase(s, "help") or policy.eqlIgnoreCase(s, "?") or policy.eqlIgnoreCase(s, "commands")) {
        return .{ .kind = IntentKind.help };
    }
    if (policy.eqlIgnoreCase(s, "windows") or policy.eqlIgnoreCase(s, "list windows")) {
        return .{ .kind = IntentKind.list_windows };
    }
    if (policy.eqlIgnoreCase(s, "elements") or policy.eqlIgnoreCase(s, "list elements") or policy.eqlIgnoreCase(s, "inspect")) {
        return .{ .kind = IntentKind.list_elements };
    }
    if (policy.eqlIgnoreCase(s, "go back") or policy.eqlIgnoreCase(s, "back")) {
        return .{ .kind = IntentKind.press_key, .arg = (1 << 16) | 0x21 }; // cmd+[
    }
    if (policy.eqlIgnoreCase(s, "go forward") or policy.eqlIgnoreCase(s, "forward")) {
        return .{ .kind = IntentKind.press_key, .arg = (1 << 16) | 0x1E }; // cmd+]
    }

    if (stripPrefix(input, tr.start, tr.end, &.{ "open ", "launch ", "abre ", "abrir ", "abra " })) |r0| {
        const r = skipArticle(input, r0);
        // Multi-word complex natural language like "open Safari and search for weather" goes to remote_nl!
        const payload = input[r.start..r.end];
        if (isCompound(payload)) {
            return .{ .kind = IntentKind.remote_nl, .arg_off = @intCast(tr.start), .arg_len = @intCast(tr.end - tr.start) };
        }
        return .{ .kind = IntentKind.open_app, .arg_off = @intCast(r.start), .arg_len = @intCast(r.end - r.start) };
    }

    if (stripPrefix(input, tr.start, tr.end, &.{ "focus ", "switch to ", "activate ", "cambia a ", "cambiar a " })) |r0| {
        const r = skipArticle(input, r0);
        const payload = input[r.start..r.end];
        if (isCompound(payload)) {
            return .{ .kind = IntentKind.remote_nl, .arg_off = @intCast(tr.start), .arg_len = @intCast(tr.end - tr.start) };
        }
        return .{ .kind = IntentKind.focus, .arg_off = @intCast(r.start), .arg_len = @intCast(r.end - r.start) };
    }

    // "show"/"write"/"enter" are ordinary words in natural language ("show me the weather", "write a poem"):
    // they are local commands only with a quoted payload.
    if (stripPrefix(input, tr.start, tr.end, &.{"show "})) |r| {
        if (!isQuoted(input, r.start, r.end)) return .{ .kind = IntentKind.remote_nl, .arg_off = @intCast(tr.start), .arg_len = @intCast(tr.end - tr.start) };
        const uq = unquoteRange(input, r.start, r.end);
        return .{ .kind = IntentKind.find, .arg_off = @intCast(uq.start), .arg_len = @intCast(uq.end - uq.start) };
    }
    if (stripPrefix(input, tr.start, tr.end, &.{ "find ", "locate ", "highlight " })) |r| {
        const uq = unquoteRange(input, r.start, r.end);
        return .{ .kind = IntentKind.find, .arg_off = @intCast(uq.start), .arg_len = @intCast(uq.end - uq.start) };
    }

    if (stripPrefix(input, tr.start, tr.end, &.{ "double click ", "double-click ", "dblclick " })) |r| {
        const uq = unquoteRange(input, r.start, r.end);
        return .{ .kind = IntentKind.double_click, .arg_off = @intCast(uq.start), .arg_len = @intCast(uq.end - uq.start) };
    }
    if (stripPrefix(input, tr.start, tr.end, &.{ "right click ", "right-click " })) |r| {
        const uq = unquoteRange(input, r.start, r.end);
        return .{ .kind = IntentKind.right_click, .arg_off = @intCast(uq.start), .arg_len = @intCast(uq.end - uq.start) };
    }
    if (stripPrefix(input, tr.start, tr.end, &.{ "click ", "tap " })) |r| {
        const payload = input[r.start..r.end];
        if (policy.containsIgnoreCase(payload, " and ") or policy.containsIgnoreCase(payload, " then ")) {
            return .{ .kind = IntentKind.remote_nl, .arg_off = @intCast(tr.start), .arg_len = @intCast(tr.end - tr.start) };
        }
        const uq = unquoteRange(input, r.start, r.end);
        return .{ .kind = IntentKind.click, .arg_off = @intCast(uq.start), .arg_len = @intCast(uq.end - uq.start) };
    }

    if (stripPrefix(input, tr.start, tr.end, &.{ "write ", "enter " })) |r| {
        if (!isQuoted(input, r.start, r.end)) return .{ .kind = IntentKind.remote_nl, .arg_off = @intCast(tr.start), .arg_len = @intCast(tr.end - tr.start) };
        const uq = unquoteRange(input, r.start, r.end);
        return .{ .kind = IntentKind.type_text, .arg_off = @intCast(uq.start), .arg_len = @intCast(uq.end - uq.start) };
    }
    if (stripPrefix(input, tr.start, tr.end, &.{"type "})) |r| {
        const payload = input[r.start..r.end];
        // "type hello in TextEdit" / "type x and press enter" need planning: the model handles compounds.
        if (!isQuoted(input, r.start, r.end) and (policy.containsIgnoreCase(payload, " and ") or policy.containsIgnoreCase(payload, " then ") or
            policy.containsIgnoreCase(payload, " in ") or policy.containsIgnoreCase(payload, " into ")))
        {
            return .{ .kind = IntentKind.remote_nl, .arg_off = @intCast(tr.start), .arg_len = @intCast(tr.end - tr.start) };
        }
        const uq = unquoteRange(input, r.start, r.end);
        return .{ .kind = IntentKind.type_text, .arg_off = @intCast(uq.start), .arg_len = @intCast(uq.end - uq.start) };
    }

    if (stripPrefix(input, tr.start, tr.end, &.{ "press ", "key ", "hit " })) |r| {
        const rest = input[r.start..r.end];
        if (parseKeySpec(rest)) |spec| {
            return .{ .kind = IntentKind.press_key, .arg = spec, .arg_off = @intCast(r.start), .arg_len = @intCast(r.end - r.start) };
        }
        return .{ .kind = IntentKind.unsupported_key, .arg_off = @intCast(r.start), .arg_len = @intCast(r.end - r.start) };
    }

    if (stripPrefix(input, tr.start, tr.end, &.{"scroll "})) |r| {
        const rest = input[r.start..r.end];
        var it = std.mem.tokenizeAny(u8, rest, " \t");
        const dir = it.next() orelse return .{ .kind = IntentKind.remote_nl, .arg_off = @intCast(tr.start), .arg_len = @intCast(tr.end - tr.start) };
        const amt_u32 = if (it.next()) |amt_s| (parseUint(amt_s) orelse 5) else 5;
        const amt: i16 = @intCast(@min(amt_u32, 100));
        if (policy.eqlIgnoreCase(dir, "down")) return .{ .kind = IntentKind.scroll, .dx = 0, .dy = -amt };
        if (policy.eqlIgnoreCase(dir, "up")) return .{ .kind = IntentKind.scroll, .dx = 0, .dy = amt };
        if (policy.eqlIgnoreCase(dir, "left")) return .{ .kind = IntentKind.scroll, .dx = amt, .dy = 0 };
        if (policy.eqlIgnoreCase(dir, "right")) return .{ .kind = IntentKind.scroll, .dx = -amt, .dy = 0 };
    }

    // Everything else is natural-language multimodal intent!
    return .{ .kind = IntentKind.remote_nl, .arg_off = @intCast(tr.start), .arg_len = @intCast(tr.end - tr.start) };
}

fn isQuoted(s: []const u8, start: usize, end: usize) bool {
    if (end < start + 2) return false;
    const a = s[start];
    const b = s[end - 1];
    return (a == '"' and b == '"') or (a == '\'' and b == '\'');
}

test "ambiguous verbs route natural language to the model" {
    const testing = std.testing;
    try testing.expectEqual(IntentKind.remote_nl, parse("write a poem in textedit").kind);
    try testing.expectEqual(IntentKind.remote_nl, parse("show me the weather").kind);
    try testing.expectEqual(IntentKind.remote_nl, parse("type hello in TextEdit").kind);
    try testing.expectEqual(IntentKind.type_text, parse("type hello world").kind);
    try testing.expectEqual(IntentKind.type_text, parse("write \"hi there\"").kind);
    try testing.expectEqual(IntentKind.type_text, parse("type \"a and b\"").kind);
    try testing.expectEqual(IntentKind.find, parse("show \"Save\"").kind);
}

test "pure zig intent parser handles local commands and routes NL to remote_nl" {
    const testing = std.testing;
    const c1 = parse("open Calculator");
    try testing.expectEqual(IntentKind.open_app, c1.kind);
    try testing.expectEqualStrings("Calculator", "open Calculator"[c1.arg_off .. c1.arg_off + c1.arg_len]);

    const c2 = parse("click \"Increment\"");
    try testing.expectEqual(IntentKind.click, c2.kind);
    try testing.expectEqualStrings("Increment", "click \"Increment\""[c2.arg_off .. c2.arg_off + c2.arg_len]);

    const c3 = parse("scroll down 8");
    try testing.expectEqual(IntentKind.scroll, c3.kind);
    try testing.expectEqual(@as(i16, -8), c3.dy);

    const c4 = parse("press cmd+c");
    try testing.expectEqual(IntentKind.press_key, c4.kind);
    try testing.expectEqual(@as(u32, (1 << 16) | 0x08), c4.arg);

    const c5 = parse("open Calculator and compute 42 times 19");
    try testing.expectEqual(IntentKind.remote_nl, c5.kind);

    const c6 = parse("please summarize the open document");
    try testing.expectEqual(IntentKind.remote_nl, c6.kind);

    const c8 = parse("open the calculator");
    try testing.expectEqual(IntentKind.open_app, c8.kind);
    try testing.expectEqualStrings("calculator", "open the calculator"[c8.arg_off .. c8.arg_off + c8.arg_len]);
    const c9 = parse("switch to My Notes");
    try testing.expectEqualStrings("Notes", "switch to My Notes"[c9.arg_off .. c9.arg_off + c9.arg_len]);
    const c10 = parse("open the");
    try testing.expectEqualStrings("the", "open the"[c10.arg_off .. c10.arg_off + c10.arg_len]);

    const c11 = parse("abre la calculadora");
    try testing.expectEqual(IntentKind.open_app, c11.kind);
    try testing.expectEqualStrings("calculadora", "abre la calculadora"[c11.arg_off .. c11.arg_off + c11.arg_len]);
    const c12 = parse("cambia a Safari");
    try testing.expectEqual(IntentKind.focus, c12.kind);
    try testing.expectEqualStrings("Safari", "cambia a Safari"[c12.arg_off .. c12.arg_off + c12.arg_len]);
    try testing.expectEqual(IntentKind.remote_nl, parse("abre la calculadora y calcula 42x19").kind);
    try testing.expectEqual(IntentKind.remote_nl, parse("open Notes luego escribe hola").kind);
    try testing.expectEqual(IntentKind.click, parse("click Términos y condiciones").kind);

    const c7 = parse("#2");
    try testing.expectEqual(IntentKind.pick_candidate, c7.kind);
    try testing.expectEqual(@as(u32, 2), c7.arg);
}
