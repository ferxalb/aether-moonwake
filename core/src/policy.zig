//! Pure Zig action risk classification and safety policy.
//! Model output is an untrusted proposal: libmoonwake_core enforces consequential-action
//! confirmation and secure-field protection regardless of what a provider requests.
//!
//! Labels are folded (policy_fold.zig) and matched by whole word against a multilingual lexicon
//! (policy_lexicon.zig). Cost: one pass over the label; per word, only the lexicon entries whose last word has
//! the same length are compared. No allocation.
const std = @import("std");
const abi = @import("abi.zig");
const fold = @import("policy_fold.zig");
const lexicon = @import("policy_lexicon.zig");
const severe_words = @import("policy_severe.zig");

pub const Cat = lexicon.Cat;

/// Risk level at which the default configuration asks a person (abi.Config.confirm_risk).
pub const consequential: u32 = 2;
/// Threshold of the automatic approval mode: only what `levelFor` rates this high is asked.
pub const severe: u32 = 3;

/// Level of a consequential action given what the user's own instruction asked for (`intent`, see `intentCats`).
/// Payments and irreversible effects are always severe. Destroying, sending and account changes are severe only
/// when nobody asked for them. Everything else stays at `consequential`.
pub fn levelFor(cats: u32, intent: u32) u32 {
    if (cats == 0) return 0;
    if (cats & (Cat.pay | Cat.severe) != 0) return severe;
    if (cats & (Cat.destroy | Cat.send | Cat.account) & ~intent != 0) return severe;
    return consequential;
}

/// Categories an instruction written or spoken by the user asks for. Never call it with model or screen text.
/// A negation anywhere grants nothing.
pub fn intentCats(instruction: []const u8) u32 {
    if (severe_words.negated(instruction)) return 0;
    return textCats(instruction) & (Cat.destroy | Cat.send | Cat.account);
}

pub const Risk = struct {
    /// 0 = routine, 2 = consequential (requires confirmation at the default confirm_risk).
    level: u32 = 0,
    /// Cat bits that explain a consequential level (0 when routine).
    cats: u32 = 0,

    pub fn of(cats: u32) Risk {
        return .{ .level = if (cats != 0) consequential else 0, .cats = cats };
    }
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

/// Union of the categories of every lexicon phrase that occurs in `text` as consecutive whole words, reading
/// zero-width characters both as nothing and as separators.
pub fn textCats(text: []const u8) u32 {
    // Ring of the words before the current one, enough to complete a max_phrase-word entry.
    const back = lexicon.max_phrase - 1;
    var prev: [back]fold.Word = @splat(.{});
    var n_prev: usize = 0;
    var cats: u32 = 0;
    var words = fold.Words.init(text);
    while (true) {
        while (words.next()) |w| {
            if (!w.long) {
                for (lexicon.candidates(w.slice())) |*e| {
                    if (cats & e.cat != 0) continue; // already known
                    if (!std.mem.eql(u8, e.last(), w.slice())) continue;
                    if (phraseEndsWith(e, prev[0..@min(n_prev, back)], n_prev)) cats |= e.cat;
                }
            }
            // shift the ring: prev[0] is the word immediately before the next one
            var i: usize = back - 1;
            while (i > 0) : (i -= 1) prev[i] = prev[i - 1];
            prev[0] = w.*;
            n_prev += 1;
        }
        if (!words.splitPass()) break;
        n_prev = 0; // phrases never span the two passes
    }
    if (severe_words.matches(text)) cats |= Cat.severe;
    return cats;
}

/// True when the words of `e` before its last word equal the most recent words (`prev[0]` is the nearest).
fn phraseEndsWith(e: *const lexicon.Entry, prev: []const fold.Word, n_prev: usize) bool {
    const need = e.n - 1;
    if (need > n_prev or need > prev.len) return false;
    for (0..need) |k| {
        const p = &prev[k];
        if (p.long or !std.mem.eql(u8, p.slice(), e.words[need - 1 - k])) return false;
    }
    return true;
}

/// Risk of acting on a control labelled `label`. Secure targets are always consequential (account).
/// `action_kind` is accepted for ABI stability; key combinations are classified by policy_keys.zig.
pub fn classify(label: []const u8, action_kind: u32, is_secure: bool) Risk {
    _ = action_kind;
    var cats = textCats(label);
    if (is_secure) cats |= Cat.account;
    return Risk.of(cats);
}

/// Returns a risk level (0 = routine, 2 = consequential/requires confirmation).
pub fn classifyRisk(label: []const u8, action_kind: u32, is_secure: bool) u32 {
    return classify(label, action_kind, is_secure).level;
}

test {
    _ = fold;
    _ = lexicon;
    _ = severe_words;
    _ = @import("policy_test.zig");
}

test "policy classifies consequential and secure targets" {
    try std.testing.expectEqual(@as(u32, 2), classifyRisk("Delete All", abi.ActionKind.click, false));
    try std.testing.expectEqual(@as(u32, 2), classifyRisk("Send Message", abi.ActionKind.click, false));
    try std.testing.expectEqual(@as(u32, 2), classifyRisk("Checkout Now", abi.ActionKind.click, false));
    try std.testing.expectEqual(@as(u32, 2), classifyRisk("Password", abi.ActionKind.type_text, true));
    try std.testing.expectEqual(@as(u32, 0), classifyRisk("Increment", abi.ActionKind.click, false));
    try std.testing.expectEqual(@as(u32, 0), classifyRisk("Notes", abi.ActionKind.type_text, false));
}

test "automatic approval asks only for severe or unrequested effects" {
    const asked = intentCats("send the report and delete the draft");
    try std.testing.expectEqual(consequential, levelFor(textCats("Send"), asked));
    try std.testing.expectEqual(consequential, levelFor(textCats("Delete"), asked));
    try std.testing.expectEqual(severe, levelFor(textCats("Send"), 0));
    try std.testing.expectEqual(severe, levelFor(textCats("Delete All"), asked));
    try std.testing.expectEqual(severe, levelFor(textCats("Pay Now"), intentCats("pay the invoice")));
    try std.testing.expectEqual(consequential, levelFor(textCats("Quit"), 0));
    try std.testing.expectEqual(@as(u32, 0), intentCats("do not send anything"));
}
