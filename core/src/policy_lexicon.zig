//! Consequential-action lexicon: phrases of 1..3 whole words, already folded (lowercase ASCII, no diacritics; see
//! policy_fold.zig), each tagged with one risk category. Every entry is validated at comptime: folded form, word
//! count, word length and no duplicates within a language. Matching is by whole word, so "post" does not match
//! "Postal" and "borra" does not match "Borrador".
//!
//! Parity rule: every language covers the same intents as English. Confirming too often is safe; missing a
//! consequential control is not, so ambiguous everyday words that are consequential in some UI (quit, remove,
//! allow) are kept, while words that only open an editor or a sheet (reply, share, forward) are not.
const std = @import("std");
const max_word = @import("policy_fold.zig").max_word;

pub const Cat = struct {
    pub const destroy: u32 = 1 << 0;
    pub const send: u32 = 1 << 1;
    pub const pay: u32 = 1 << 2;
    pub const account: u32 = 1 << 3;
    pub const system: u32 = 1 << 4;
    pub const all: u32 = destroy | send | pay | account | system;
    /// Not a lexicon category: set by policy_severe.zig for effects that cannot be undone.
    pub const severe: u32 = 1 << 5;
};

pub const max_phrase = 3;
pub const max_per_language = 72;

pub const Entry = struct {
    words: [max_phrase][]const u8,
    n: u8,
    cat: u32,

    /// The last word: the one a streaming matcher sees complete the phrase.
    pub fn last(e: *const Entry) []const u8 {
        return e.words[e.n - 1];
    }
};

const D = Cat.destroy;
const S = Cat.send;
const P = Cat.pay;
const A = Cat.account;
const Y = Cat.system;

const Raw = struct { []const u8, u32 };

const en = [_]Raw{
    .{ "delete", D },          .{ "remove", D },   .{ "erase", D },           .{ "trash", D },
    .{ "destroy", D },         .{ "wipe", D },     .{ "discard", D },         .{ "uninstall", D },
    .{ "send", S },            .{ "submit", S },   .{ "post", S },            .{ "publish", S },
    .{ "purchase", P },        .{ "buy", P },      .{ "pay", P },             .{ "checkout", P },
    .{ "order", P },           .{ "transfer", P }, .{ "wire", P },            .{ "subscribe", P },
    .{ "confirm payment", P }, .{ "password", A }, .{ "credential", A },      .{ "credentials", A },
    .{ "passkey", A },         .{ "keychain", A }, .{ "sign in", A },         .{ "log in", A },
    .{ "sign out", A },        .{ "log out", A },  .{ "allow", A },           .{ "grant", A },
    .{ "authorize", A },       .{ "install", A },  .{ "system settings", Y }, .{ "preferences", Y },
    .{ "shut down", Y },       .{ "shutdown", Y }, .{ "restart", Y },         .{ "reset", Y },
    .{ "format", Y },          .{ "quit", Y },     .{ "approve", A },
};

const es = [_]Raw{
    .{ "eliminar", D },        .{ "elimina", D },             .{ "eliminalo", D },                 .{ "eliminala", D },
    .{ "borrar", D },          .{ "borra", D },               .{ "borralo", D },                   .{ "borrala", D },
    .{ "suprimir", D },        .{ "suprime", D },             .{ "quitar", D },                    .{ "quita", D },
    .{ "descartar", D },       .{ "descarta", D },            .{ "papelera", D },                  .{ "destruir", D },
    .{ "desinstalar", D },     .{ "enviar", S },              .{ "envia", S },                     .{ "envie", S },
    .{ "envialo", S },         .{ "mandar", S },              .{ "manda", S },                     .{ "publicar", S },
    .{ "publica", S },         .{ "publicalo", S },           .{ "comprar", P },                   .{ "compra", P },
    .{ "compralo", P },        .{ "pagar", P },               .{ "paga", P },                      .{ "pago", P },
    .{ "realizar pedido", P }, .{ "tramitar pedido", P },     .{ "hacer pedido", P },              .{ "transferir", P },
    .{ "transfiere", P },      .{ "transferencia", P },       .{ "suscribirse", P },               .{ "suscribete", P },
    .{ "contrasena", A },      .{ "credencial", A },          .{ "credenciales", A },              .{ "llavero", A },
    .{ "iniciar sesion", A },  .{ "cerrar sesion", A },       .{ "permitir", A },                  .{ "permite", A },
    .{ "autorizar", A },       .{ "autoriza", A },            .{ "conceder", A },                  .{ "instalar", A },
    .{ "instala", A },         .{ "ajustes del sistema", Y }, .{ "configuracion del sistema", Y }, .{ "preferencias", Y },
    .{ "apagar", Y },          .{ "apaga", Y },               .{ "reiniciar", Y },                 .{ "reinicia", Y },
    .{ "restablecer", Y },     .{ "formatear", Y },           .{ "salir", Y },                     .{ "aprobar", A },
    .{ "aprueba", A },
};

const pt = [_]Raw{
    .{ "excluir", D },          .{ "exclua", D },      .{ "apagar", D },          .{ "apague", D },
    .{ "remover", D },          .{ "remova", D },      .{ "lixeira", D },         .{ "descartar", D },
    .{ "enviar", S },           .{ "envie", S },       .{ "publicar", S },        .{ "comprar", P },
    .{ "compre", P },           .{ "pagar", P },       .{ "pague", P },           .{ "pagamento", P },
    .{ "finalizar compra", P }, .{ "transferir", P },  .{ "assinar", P },         .{ "senha", A },
    .{ "credencial", A },       .{ "credenciais", A }, .{ "encerrar sessao", A }, .{ "sair", A },
    .{ "permitir", A },         .{ "autorizar", A },   .{ "instalar", A },        .{ "desligar", Y },
    .{ "reiniciar", Y },        .{ "redefinir", Y },   .{ "formatar", Y },        .{ "configuracoes do sistema", Y },
};

const fr = [_]Raw{
    .{ "supprimer", D },      .{ "supprime", D },         .{ "effacer", D },             .{ "efface", D },
    .{ "corbeille", D },      .{ "detruire", D },         .{ "desinstaller", D },        .{ "envoyer", S },
    .{ "envoie", S },         .{ "publier", S },          .{ "poster", S },              .{ "soumettre", S },
    .{ "acheter", P },        .{ "achat", P },            .{ "payer", P },               .{ "paiement", P },
    .{ "commander", P },      .{ "virement", P },         .{ "transferer", P },          .{ "abonner", P },
    .{ "mot de passe", A },   .{ "identifiants", A },     .{ "trousseau", A },           .{ "se connecter", A },
    .{ "se deconnecter", A }, .{ "deconnexion", A },      .{ "autoriser", A },           .{ "installer", A },
    .{ "eteindre", Y },       .{ "redemarrer", Y },       .{ "reinitialiser", Y },       .{ "formater", Y },
    .{ "quitter", Y },        .{ "reglages systeme", Y }, .{ "preferences systeme", Y }, .{ "approuver", A },
    .{ "approuve", A },
};

const de = [_]Raw{
    .{ "loschen", D },        .{ "entfernen", D },           .{ "papierkorb", D },   .{ "verwerfen", D },
    .{ "deinstallieren", D }, .{ "senden", S },              .{ "absenden", S },     .{ "veroffentlichen", S },
    .{ "posten", S },         .{ "kaufen", P },              .{ "bezahlen", P },     .{ "zahlen", P },
    .{ "bestellen", P },      .{ "kasse", P },               .{ "uberweisen", P },   .{ "uberweisung", P },
    .{ "abonnieren", P },     .{ "passwort", A },            .{ "kennwort", A },     .{ "schlusselbund", A },
    .{ "anmelden", A },       .{ "abmelden", A },            .{ "erlauben", A },     .{ "zulassen", A },
    .{ "autorisieren", A },   .{ "installieren", A },        .{ "ausschalten", Y },  .{ "herunterfahren", Y },
    .{ "neustarten", Y },     .{ "neu starten", Y },         .{ "zurucksetzen", Y }, .{ "formatieren", Y },
    .{ "beenden", Y },        .{ "systemeinstellungen", Y },
};

const it = [_]Raw{
    .{ "elimina", D },     .{ "eliminare", D },   .{ "cancella", D }, .{ "cancellare", D },
    .{ "cestino", D },     .{ "disinstalla", D }, .{ "invia", S },    .{ "inviare", S },
    .{ "pubblica", S },    .{ "pubblicare", S },  .{ "acquista", P }, .{ "acquistare", P },
    .{ "compra", P },      .{ "paga", P },        .{ "pagare", P },   .{ "pagamento", P },
    .{ "bonifico", P },    .{ "trasferisci", P }, .{ "abbonati", P }, .{ "password", A },
    .{ "credenziali", A }, .{ "accedi", A },      .{ "esci", A },     .{ "disconnetti", A },
    .{ "consenti", A },    .{ "autorizza", A },   .{ "installa", A }, .{ "spegni", Y },
    .{ "riavvia", Y },     .{ "ripristina", Y },  .{ "formatta", Y }, .{ "impostazioni di sistema", Y },
    .{ "approva", A },     .{ "approvare", A },
};

fn validWord(w: []const u8) bool {
    if (w.len == 0 or w.len > max_word) return false;
    for (w) |c| if (!((c >= 'a' and c <= 'z') or (c >= '0' and c <= '9'))) return false;
    return true;
}

fn parse(comptime r: Raw) Entry {
    var e: Entry = .{ .words = @splat(""), .n = 0, .cat = r[1] };
    if (@popCount(r[1]) != 1 or r[1] & ~Cat.all != 0) @compileError("lexicon: one category per entry: " ++ r[0]);
    var words = std.mem.splitScalar(u8, r[0], ' ');
    while (words.next()) |w| {
        if (!validWord(w)) @compileError("lexicon: word must be folded [a-z0-9], 1.." ++
            std.fmt.comptimePrint("{d}", .{max_word}) ++ " bytes: \"" ++ r[0] ++ "\"");
        if (e.n == max_phrase) @compileError("lexicon: at most 3 words: " ++ r[0]);
        e.words[e.n] = w;
        e.n += 1;
    }
    return e;
}

fn language(comptime raw: []const Raw) [raw.len]Entry {
    @setEvalBranchQuota(100_000);
    if (raw.len > max_per_language) @compileError("lexicon: language table over max_per_language");
    var out: [raw.len]Entry = undefined;
    for (raw, 0..) |r, i| {
        for (raw[0..i]) |prev| if (std.mem.eql(u8, prev[0], r[0])) @compileError("lexicon: duplicate entry: " ++ r[0]);
        out[i] = parse(r);
    }
    return out;
}

const languages = .{ language(&en), language(&es), language(&pt), language(&fr), language(&de), language(&it) };

/// Every entry of every language, ordered by the length of its last word, so a matcher compares only the
/// entries whose last word has the length of the word it just read (`byLastLen`).
pub const entries = blk: {
    @setEvalBranchQuota(200_000);
    var n = 0;
    for (languages) |l| n += l.len;
    var out: [n]Entry = undefined;
    var k = 0;
    for (1..max_word + 1) |len| {
        for (languages) |l| for (l) |e| if (e.last().len == len) {
            out[k] = e;
            k += 1;
        };
    }
    std.debug.assert(k == n);
    break :blk out;
};

/// `starts[len] .. starts[len + 1]` is the range of `entries` whose last word is `len` bytes long.
const starts = blk: {
    var s: [max_word + 2]u16 = @splat(0);
    for (entries) |e| s[e.last().len + 1] += 1;
    for (1..s.len) |i| s[i] += s[i - 1];
    break :blk s;
};

pub fn byLastLen(len: usize) []const Entry {
    if (len == 0 or len > max_word) return &.{};
    return entries[starts[len]..starts[len + 1]];
}

fn letterBit(c: u8) u64 {
    return switch (c) {
        'a'...'z' => @as(u64, 1) << @intCast(c - 'a'),
        '0'...'9' => @as(u64, 1) << @intCast(26 + c - '0'),
        else => 0,
    };
}

/// Per last-word length: which first letters occur. Most words of a label start with a letter no entry of that
/// length starts with, so they are dismissed without comparing any entry.
const first_letters = blk: {
    var m: [max_word + 1]u64 = @splat(0);
    for (entries) |e| m[e.last().len] |= letterBit(e.last()[0]);
    break :blk m;
};

/// Entries `word` (folded) could complete: empty when no entry ends in a word of its length and first letter.
pub fn candidates(word: []const u8) []const Entry {
    if (word.len == 0 or word.len > max_word) return &.{};
    if (first_letters[word.len] & letterBit(word[0]) == 0) return &.{};
    return byLastLen(word.len);
}

test "candidates dismiss words no entry can end with" {
    try std.testing.expect(candidates("delete").len > 0);
    try std.testing.expectEqual(@as(usize, 0), candidates("xxxxxx").len);
    try std.testing.expectEqual(@as(usize, 0), candidates("").len);
}

test "lexicon buckets cover every entry exactly once" {
    var total: usize = 0;
    for (0..max_word + 2) |len| {
        for (byLastLen(len)) |e| try std.testing.expectEqual(len, e.last().len);
        total += byLastLen(len).len;
    }
    try std.testing.expectEqual(entries.len, total);
}
