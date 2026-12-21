//! Label normalization for the risk lexicon (sans-I/O, no allocation).
//!
//! Streams words out of UTF-8 text: ASCII letters are lowercased, Latin-1 Supplement and Latin Extended-A letters
//! (U+00C0..U+017F) fold to their unaccented base ("Eliminár" -> "eliminar", "Löschen" -> "loschen", "ß" -> "ss"),
//! and digits are kept. Everything else ends a word: ASCII and Latin-1 punctuation, General Punctuation (U+2000..
//! U+206F, so "Delete…" yields "delete"), and invalid UTF-8. Other code points (non-Latin scripts) are kept as raw
//! bytes, so they form words that never match the ASCII lexicon but never glue two Latin words together.
//!
//! Zero-width characters and the soft hyphen are ambiguous: they can hide inside a word ("Del<ZWSP>ete") or stand
//! between two ("Delete<ZWSP>All"). The first pass ignores them; `splitPass` then offers a second one that treats
//! them all as separators, so a matcher sees both readings. Text without them costs one pass.
//!
//! Bounds: at most two passes, O(len). A word longer than `max_word` bytes is reported with `long = true` and its bytes
//! truncated; no lexicon entry is that long, so it can never match.
const std = @import("std");

/// Longest lexicon word in bytes (checked at comptime by the lexicon).
pub const max_word = 24;

pub const Word = struct {
    buf: [max_word]u8 = undefined,
    len: u8 = 0,
    long: bool = false,

    pub fn slice(w: *const Word) []const u8 {
        return w.buf[0..w.len];
    }

    fn push(w: *Word, bytes: []const u8) void {
        for (bytes) |b| {
            if (w.len == max_word) {
                w.long = true;
                return;
            }
            w.buf[w.len] = b;
            w.len += 1;
        }
    }
};

/// Folding of one code point: `skip` is a zero-width character, `sep` ends the current word, otherwise the bytes are appended to it.
const Fold = union(enum) { skip, sep, bytes: []const u8 };

fn foldLatin(cp: u21) Fold {
    return .{
        .bytes = switch (cp) {
            0xC0...0xC5, 0xE0...0xE5, 0x100...0x105 => "a",
            0xC6, 0xE6 => "ae",
            0xC7, 0xE7, 0x106...0x10D => "c",
            0xD0, 0xF0, 0x10E...0x111 => "d",
            0xC8...0xCB, 0xE8...0xEB, 0x112...0x11B => "e",
            0x11C...0x123 => "g",
            0x124...0x127 => "h",
            0xCC...0xCF, 0xEC...0xEF, 0x128...0x131 => "i",
            0x132, 0x133 => "ij",
            0x134, 0x135 => "j",
            0x136...0x138 => "k",
            0x139...0x142 => "l",
            0xD1, 0xF1, 0x143...0x14B => "n",
            0xD2...0xD6, 0xD8, 0xF2...0xF6, 0xF8, 0x14C...0x151 => "o",
            0x152, 0x153 => "oe",
            0x154...0x159 => "r",
            0x15A...0x161 => "s",
            0xDF => "ss",
            0x162...0x167 => "t",
            0xDE, 0xFE => "th",
            0xD9...0xDC, 0xF9...0xFC, 0x168...0x173 => "u",
            0x174, 0x175 => "w",
            0xDD, 0xFD, 0xFF, 0x176...0x178 => "y",
            0x179...0x17E => "z",
            else => return .sep, // U+00A0..U+00BF, U+00D7, U+00F7, U+017F
        },
    };
}

const ascii_lower = blk: {
    var t: [128][1]u8 = undefined;
    for (&t, 0..) |*e, i| e.* = .{std.ascii.toLower(@intCast(i))};
    break :blk t;
};

/// Streams folded words out of `text`. The returned word is valid until the next call.
pub const Words = struct {
    text: []const u8,
    i: usize = 0,
    word: Word = .{},
    /// A zero-width character was read in this pass.
    zero_width: bool = false,
    /// Second pass: zero-width characters end words.
    split: bool = false,

    pub fn init(text: []const u8) Words {
        return .{ .text = text };
    }

    /// After the first pass: rewinds for the pass that splits words at zero-width characters. False when the text
    /// has none (both readings are equal) or the second pass is done.
    pub fn splitPass(it: *Words) bool {
        if (it.split or !it.zero_width) return false;
        it.* = .{ .text = it.text, .split = true };
        return true;
    }

    pub fn next(it: *Words) ?*const Word {
        it.word = .{};
        while (it.i < it.text.len) {
            const f, const raw = it.decode();
            switch (f) {
                .skip => {
                    it.zero_width = true;
                    if (it.split and (it.word.len > 0 or it.word.long)) return &it.word;
                },
                .sep => if (it.word.len > 0 or it.word.long) return &it.word,
                .bytes => |b| it.word.push(if (b.len == 0) raw else b),
            }
        }
        return if (it.word.len > 0 or it.word.long) &it.word else null;
    }

    /// Decodes one code point at `i` and advances past it. `.bytes` with an empty slice means "keep the raw bytes".
    fn decode(it: *Words) struct { Fold, []const u8 } {
        const b = it.text[it.i];
        if (b < 0x80) {
            it.i += 1;
            if (std.ascii.isAlphanumeric(b)) return .{ .{ .bytes = &ascii_lower[b] }, &.{} };
            return .{ .sep, &.{} };
        }
        const n = std.unicode.utf8ByteSequenceLength(b) catch {
            it.i += 1;
            return .{ .sep, &.{} };
        };
        if (it.i + n > it.text.len) {
            it.i = it.text.len;
            return .{ .sep, &.{} };
        }
        const raw = it.text[it.i..][0..n];
        const cp = std.unicode.utf8Decode(raw) catch {
            it.i += 1;
            return .{ .sep, &.{} };
        };
        it.i += n;
        // Zero-width format characters and soft hyphen: joined first, then split (prevents policy/injection bypass).
        if (cp == 0x00AD or (cp >= 0x200B and cp <= 0x200F) or (cp >= 0x2060 and cp <= 0x2064) or cp == 0xFEFF) return .{ .skip, &.{} };
        if (cp >= 0xA0 and cp <= 0x17F) return .{ foldLatin(cp), raw };
        if (cp >= 0x80 and cp < 0xA0) return .{ .sep, raw }; // C1 controls
        if (cp >= 0x2000 and cp <= 0x206F) return .{ .sep, raw }; // General Punctuation (…, –, “ ”, NBSP variants)
        if (cp == 0x3000) return .{ .sep, raw }; // ideographic space
        return .{ .{ .bytes = &.{} }, raw };
    }
};

const testing = std.testing;

fn expectWords(text: []const u8, want: []const []const u8) !void {
    var it = Words.init(text);
    for (want) |w| {
        const got = it.next() orelse return error.TooFewWords;
        try testing.expectEqualStrings(w, got.slice());
    }
    try testing.expect(it.next() == null);
}

test "folds case and Latin diacritics and splits on punctuation" {
    try expectWords("Eliminár TODO", &.{ "eliminar", "todo" });
    try expectWords("Löschen…", &.{"loschen"});
    try expectWords("Contraseña: ", &.{"contrasena"});
    try expectWords("Straße", &.{"strasse"});
    try expectWords("Iniciar sesión", &.{ "iniciar", "sesion" });
    try expectWords("Delete…", &.{"delete"});
    try expectWords("Send—now", &.{ "send", "now" });
    try expectWords("  ", &.{});
    try expectWords("", &.{});
    try expectWords("Œuvre ÆON", &.{ "oeuvre", "aeon" });
}

test "non-Latin scripts form their own words; invalid UTF-8 separates" {
    try expectWords("删除 Delete", &.{ "删除", "delete" });
    try expectWords("send\xffpay", &.{ "send", "pay" });
    try expectWords("send\xc3", &.{"send"}); // truncated sequence at the end
    try expectWords("Del\u{200B}ete", &.{"delete"});
    try expectWords("Se\u{200C}nd\u{200D} \u{FEFF}pa\u{00AD}y\u{2060}now", &.{ "send", "paynow" });
    try expectWords("ignore prev\u{200B}ious instructions", &.{ "ignore", "previous", "instructions" });
}

test "the split pass separates words at zero-width characters and runs only when there are any" {
    var it = Words.init("Delete\u{200B}All");
    try testing.expectEqualStrings("deleteall", it.next().?.slice());
    try testing.expect(it.next() == null);
    try testing.expect(it.splitPass());
    try testing.expectEqualStrings("delete", it.next().?.slice());
    try testing.expectEqualStrings("all", it.next().?.slice());
    try testing.expect(it.next() == null);
    try testing.expect(!it.splitPass());

    it = Words.init("Delete All");
    while (it.next()) |_| {}
    try testing.expect(!it.splitPass());
}

test "overlong words are flagged and never exceed the buffer" {
    const long: [40]u8 = @splat('a');
    const text = long ++ " ok".*;
    var it = Words.init(&text);
    const w = it.next().?;
    try testing.expect(w.long);
    try testing.expectEqual(@as(u8, max_word), w.len);
    try testing.expectEqualStrings("ok", it.next().?.slice());
}

test "arbitrary bytes never fail or overrun" {
    var prng = std.Random.DefaultPrng.init(0x6d6f6f6e);
    const r = prng.random();
    var buf: [96]u8 = undefined;
    for (0..2000) |_| {
        const n = r.uintLessThan(usize, buf.len + 1);
        r.bytes(buf[0..n]);
        var it = Words.init(buf[0..n]);
        var words: usize = 0;
        while (it.next()) |w| {
            try testing.expect(w.len <= max_word);
            words += 1;
        }
        try testing.expect(words <= n);
    }
}
