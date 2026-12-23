//! Phrases whose effect cannot be undone or reaches far beyond the task: they are confirmed even in the automatic
//! approval mode and even when the instruction asked for them. Folded like the risk lexicon (policy_fold.zig),
//! matched as consecutive whole words, same six languages. Also the negation words that void a grant of intent.
const std = @import("std");
const fold = @import("policy_fold.zig");

const phrases = [_][]const u8{
    // English
    "erase",                    "wipe",                     "format",                  "factory reset",
    "delete permanently",       "permanently delete",       "delete immediately",      "delete all",
    "remove all",               "delete account",           "empty trash",             "shut down",
    "shutdown",                 "restart",                  "erase all content",
    // Spanish
          "formatear",
    "eliminar permanentemente", "eliminar definitivamente", "eliminar inmediatamente", "eliminar todo",
    "borrar todo",              "eliminar cuenta",          "vaciar papelera",         "vaciar la papelera",
    "restablecer de fabrica",   "apagar",                   "reiniciar",
    // Portuguese
                  "formatar",
    "excluir permanentemente",  "apagar tudo",              "excluir tudo",            "excluir conta",
    "esvaziar lixeira",         "desligar",
    // French
                    "formater",                "effacer",
    "supprimer definitivement", "tout supprimer",           "tout effacer",            "supprimer le compte",
    "vider la corbeille",       "eteindre",                 "redemarrer",
    // German
                 "formatieren",
    "endgultig loschen",        "alle loschen",             "konto loschen",           "papierkorb leeren",
    "herunterfahren",           "neu starten",              "neustarten",
    // Italian
                 "formatta",
    "elimina definitivamente",  "elimina tutto",            "elimina account",         "svuota cestino",
    "svuota il cestino",        "spegni",                   "riavvia",
};

/// Words after which an instruction is read as restricting rather than asking ("don't send", "sin borrar").
const negations = [_][]const u8{ "no", "not", "never", "don", "dont", "without", "sin", "nunca", "sem", "nao", "ne", "pas", "nicht", "kein", "non", "senza", "ohne", "sans", "jamais" };

const max_words = 4;

pub fn matches(text: []const u8) bool {
    var ring: [max_words]fold.Word = undefined;
    var n: usize = 0;
    var it = fold.Words.init(text);
    while (true) {
        while (it.next()) |w| {
            ring[n % max_words] = w.*;
            n += 1;
            for (phrases) |ph| if (endsWith(&ring, n, ph)) return true;
        }
        if (!it.splitPass()) return false;
        n = 0;
    }
}

fn endsWith(ring: *const [max_words]fold.Word, n: usize, phrase: []const u8) bool {
    var words = std.mem.splitBackwardsScalar(u8, phrase, ' ');
    var back: usize = 0;
    while (words.next()) |want| : (back += 1) {
        if (back >= n or back >= max_words) return false;
        const got = &ring[(n - 1 - back) % max_words];
        if (got.long or !std.mem.eql(u8, got.slice(), want)) return false;
    }
    return true;
}

pub fn negated(text: []const u8) bool {
    var it = fold.Words.init(text);
    while (it.next()) |w| {
        if (w.long) continue;
        for (negations) |neg| if (std.mem.eql(u8, w.slice(), neg)) return true;
    }
    return false;
}

test "irreversible phrases match as whole words and ordinary labels do not" {
    for ([_][]const u8{ "Erase Disk…", "Delete All", "Empty Trash", "Vaciar la papelera", "Restart…", "Endgültig löschen" }) |s|
        try std.testing.expect(matches(s));
    for ([_][]const u8{ "Delete", "Remove", "Reset", "Send", "Information", "Trash" }) |s|
        try std.testing.expect(!matches(s));
}

test "negated instructions are recognised" {
    try std.testing.expect(negated("don't send it"));
    try std.testing.expect(negated("guarda sin enviar"));
    try std.testing.expect(!negated("send it to Ana"));
}
