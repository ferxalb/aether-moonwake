//! Risk lexicon behavior across languages, whole-word matching and phrase matching.
const std = @import("std");
const testing = std.testing;
const abi = @import("abi.zig");
const policy = @import("policy.zig");
const lexicon = @import("policy_lexicon.zig");
const Cat = policy.Cat;

fn cats(label: []const u8) u32 {
    return policy.classify(label, abi.ActionKind.click, false).cats & Cat.all; // the severity bit is tested with it
}

fn expectCat(label: []const u8, want: u32) !void {
    testing.expectEqual(want, cats(label)) catch |err| {
        std.debug.print("label \"{s}\"\n", .{label});
        return err;
    };
}

test "Spanish controls are consequential" {
    try expectCat("Enviar", Cat.send);
    try expectCat("ELIMINAR", Cat.destroy);
    try expectCat("Eliminár todo", Cat.destroy);
    try expectCat("Pagar ahora", Cat.pay);
    try expectCat("Realizar pedido", Cat.pay);
    try expectCat("Iniciar sesión", Cat.account);
    try expectCat("Cerrar sesión…", Cat.account);
    try expectCat("Contraseña", Cat.account);
    try expectCat("Vaciar la papelera", Cat.destroy);
    try expectCat("Ajustes del Sistema", Cat.system);
    try expectCat("Publicar", Cat.send);
}

test "other languages are consequential" {
    try expectCat("Löschen", Cat.destroy);
    try expectCat("Jetzt kaufen", Cat.pay);
    try expectCat("Supprimer", Cat.destroy);
    try expectCat("Mot de passe", Cat.account);
    try expectCat("Envoyer", Cat.send);
    try expectCat("Excluir", Cat.destroy);
    try expectCat("Finalizar compra", Cat.pay);
    try expectCat("Invia", Cat.send);
    try expectCat("Impostazioni di sistema", Cat.system);
    try expectCat("Neu starten", Cat.system);
}

test "English keywords keep their previous meaning" {
    try expectCat("Delete All", Cat.destroy);
    try expectCat("Send Message", Cat.send);
    try expectCat("Checkout Now", Cat.pay);
    try expectCat("Confirm payment", Cat.pay);
    try expectCat("Sign Out", Cat.account);
    try expectCat("Shut Down…", Cat.system);
    try expectCat("Move to Trash", Cat.destroy);
    try expectCat("Allow", Cat.account);
}

test "whole words only: substrings and look-alikes stay routine" {
    try expectCat("Postal code", 0);
    try expectCat("Guardar borrador", 0);
    try expectCat("Ordenar por fecha", 0);
    try expectCat("Notas", 0);
    try expectCat("Reply", 0);
    try expectCat("Sender", 0);
    try expectCat("Paginate", 0);
    try expectCat("Increment", 0);
    try expectCat("", 0);
    try expectCat("Sign", 0); // first word of a phrase alone
    try expectCat("in", 0);
    try expectCat("Sesión iniciada", 0); // phrase words out of order
}

test "phrases match across punctuation and inside longer labels" {
    try expectCat("Please, sign-in now", Cat.account);
    try expectCat("Abrir · Configuración del sistema", Cat.system);
    try expectCat("Delete and send", Cat.destroy | Cat.send);
}

test "secure targets are consequential even with a routine label" {
    const r = policy.classify("Notas", abi.ActionKind.type_text, true);
    try testing.expectEqual(policy.consequential, r.level);
    try testing.expectEqual(Cat.account, r.cats);
}

test "every lexicon entry classifies as its own category" {
    var buf: [96]u8 = undefined;
    for (lexicon.entries) |e| {
        var len: usize = 0;
        for (e.words[0..e.n], 0..) |w, i| {
            if (i > 0) {
                buf[len] = ' ';
                len += 1;
            }
            @memcpy(buf[len..][0..w.len], w);
            len += w.len;
        }
        try testing.expect(cats(buf[0..len]) & e.cat != 0);
    }
}

test "arbitrary bytes classify without failing" {
    var prng = std.Random.DefaultPrng.init(0x72697368);
    const r = prng.random();
    var buf: [128]u8 = undefined;
    for (0..2000) |_| {
        const n = r.uintLessThan(usize, buf.len + 1);
        r.bytes(buf[0..n]);
        const c = cats(buf[0..n]);
        try testing.expect(c & ~Cat.all == 0);
        try testing.expectEqual(c, cats(buf[0..n])); // deterministic
    }
}

test "zero-width characters neither hide a word nor its boundaries" {
    try expectCat("Del\u{200B}ete", Cat.destroy);
    try expectCat("Delete\u{200B}All", Cat.destroy);
    try expectCat("Sign\u{2060}Out", Cat.account);
    try expectCat("Pay\u{00AD}now", Cat.pay);
    try expectCat("Note\u{200B}book", 0);
}
