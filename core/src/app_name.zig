//! Application-name resolution, pure and allocation-free: turns what a person typed ("the calculator",
//! "calculadora", "calculater", "chrome") into an installed application's name. The PAL lists installed
//! applications and feeds each name to `Best.consider`; nothing here touches the file system.
const std = @import("std");

/// Longest normalized name compared, in bytes. Longer candidates are skipped; longer queries are refused.
pub const max_name = 64;

/// A name folded to lowercase ASCII words separated by single spaces (accents dropped, punctuation to spaces).
pub const Norm = struct {
    buf: [max_name]u8 = undefined,
    len: u8 = 0,

    pub fn slice(n: *const Norm) []const u8 {
        return n.buf[0..n.len];
    }
};

// Latin-1 supplement U+00E0..U+00FF (UTF-8 C3 A0..C3 BF) folded to ASCII; U+00F7 (division sign) is a separator.
const latin_fold = "aaaaaaaceeeeiiiidnooooo ouuuuyty";

/// Normalizes `s` into `out`. Returns false when the result is empty or longer than `max_name`.
pub fn normalize(s: []const u8, out: *Norm) bool {
    out.len = 0;
    var i: usize = 0;
    var pending_space = false;
    while (i < s.len) : (i += 1) {
        var c = s[i];
        if (c == 0xC3 and i + 1 < s.len and s[i + 1] >= 0x80 and s[i + 1] <= 0xBF) {
            i += 1;
            const lo = s[i] | 0x20; // upper-case Latin-1 letters sit 0x20 below their lower-case forms
            c = if (lo >= 0xA0) latin_fold[lo - 0xA0] else ' ';
        } else if (c >= 'A' and c <= 'Z') {
            c += 'a' - 'A';
        } else if (!((c >= 'a' and c <= 'z') or (c >= '0' and c <= '9'))) {
            c = ' ';
        }
        if (c == ' ') {
            pending_space = out.len > 0;
            continue;
        }
        const need: usize = @as(usize, out.len) + @intFromBool(pending_space) + 1;
        if (need > max_name) return false;
        if (pending_space) {
            out.buf[out.len] = ' ';
            out.len += 1;
            pending_space = false;
        }
        out.buf[out.len] = c;
        out.len += 1;
    }
    return out.len > 0;
}

fn startsWithFold(s: []const u8, p: []const u8) bool {
    return s.len >= p.len and std.ascii.eqlIgnoreCase(s[0..p.len], p);
}

fn endsWithFold(s: []const u8, p: []const u8) bool {
    return s.len >= p.len and std.ascii.eqlIgnoreCase(s[s.len - p.len ..], p);
}

/// Strips what is not part of an application's name: surrounding space and quotes, a leading article
/// ("the", "my", "la", "el", ...) and a trailing "app" or ".app". Returns a sub-slice of `raw`; never empty
/// unless `raw` is.
pub fn clean(raw: []const u8) []const u8 {
    var s = std.mem.trim(u8, raw, " \t\r\n\"'");
    for ([_][]const u8{ "the ", "a ", "an ", "my ", "la ", "el ", "los ", "las ", "mi ", "le ", "les " }) |a| {
        if (startsWithFold(s, a) and s.len > a.len) {
            s = std.mem.trimStart(u8, s[a.len..], " ");
            break;
        }
    }
    for ([_][]const u8{ " application", " app", ".app" }) |suffix| {
        if (endsWithFold(s, suffix) and s.len > suffix.len) {
            s = std.mem.trimEnd(u8, s[0 .. s.len - suffix.len], " ");
            break;
        }
    }
    return s;
}

const Alias = struct { key: []const u8, app: []const u8 };

/// Everyday and translated names for applications whose bundle name differs (normalized keys). Bundle names
/// on disk are English whatever the system language, so "calculadora" never matches "Calculator.app" by spelling.
const aliases = [_]Alias{
    .{ .key = "calculadora", .app = "Calculator" },
    .{ .key = "calculatrice", .app = "Calculator" },
    .{ .key = "calendario", .app = "Calendar" },
    .{ .key = "calendrier", .app = "Calendar" },
    .{ .key = "notas", .app = "Notes" },
    .{ .key = "recordatorios", .app = "Reminders" },
    .{ .key = "lembretes", .app = "Reminders" },
    .{ .key = "correo", .app = "Mail" },
    .{ .key = "correo electronico", .app = "Mail" },
    .{ .key = "email", .app = "Mail" },
    .{ .key = "mapas", .app = "Maps" },
    .{ .key = "fotos", .app = "Photos" },
    .{ .key = "musica", .app = "Music" },
    .{ .key = "mensajes", .app = "Messages" },
    .{ .key = "mensagens", .app = "Messages" },
    .{ .key = "contactos", .app = "Contacts" },
    .{ .key = "contatos", .app = "Contacts" },
    .{ .key = "ajustes", .app = "System Settings" },
    .{ .key = "ajustes del sistema", .app = "System Settings" },
    .{ .key = "configuracion", .app = "System Settings" },
    .{ .key = "configuracion del sistema", .app = "System Settings" },
    .{ .key = "preferencias", .app = "System Settings" },
    .{ .key = "preferencias del sistema", .app = "System Settings" },
    .{ .key = "settings", .app = "System Settings" },
    .{ .key = "system preferences", .app = "System Settings" },
    .{ .key = "navegador", .app = "Safari" },
    .{ .key = "browser", .app = "Safari" },
    .{ .key = "vista previa", .app = "Preview" },
    .{ .key = "editor de texto", .app = "TextEdit" },
    .{ .key = "text editor", .app = "TextEdit" },
    .{ .key = "bloc de notas", .app = "TextEdit" },
    .{ .key = "notepad", .app = "TextEdit" },
    .{ .key = "reloj", .app = "Clock" },
    .{ .key = "clima", .app = "Weather" },
    .{ .key = "tiempo", .app = "Weather" },
    .{ .key = "bolsa", .app = "Stocks" },
    .{ .key = "libros", .app = "Books" },
    .{ .key = "tienda", .app = "App Store" },
    .{ .key = "tienda de aplicaciones", .app = "App Store" },
    .{ .key = "archivos", .app = "Finder" },
    .{ .key = "explorador de archivos", .app = "Finder" },
    .{ .key = "file explorer", .app = "Finder" },
    .{ .key = "monitor de actividad", .app = "Activity Monitor" },
    .{ .key = "administrador de tareas", .app = "Activity Monitor" },
    .{ .key = "task manager", .app = "Activity Monitor" },
    .{ .key = "captura de pantalla", .app = "Screenshot" },
    .{ .key = "notas de voz", .app = "Voice Memos" },
    .{ .key = "diccionario", .app = "Dictionary" },
    .{ .key = "ajedrez", .app = "Chess" },
    .{ .key = "atajos", .app = "Shortcuts" },
    .{ .key = "vscode", .app = "Visual Studio Code" },
    .{ .key = "vs code", .app = "Visual Studio Code" },
};

/// The application an everyday or translated name stands for, or null when `raw` is not in the table.
pub fn alias(raw: []const u8) ?[]const u8 {
    var n: Norm = .{};
    if (!normalize(clean(raw), &n)) return null;
    for (aliases) |a| if (std.mem.eql(u8, a.key, n.slice())) return a.app;
    return null;
}

/// Optimal-string-alignment edit distance (insert, delete, substitute, swap neighbours), capped at `cap + 1`.
fn editDistance(a: []const u8, b: []const u8, cap: u8) u8 {
    if (a.len > max_name or b.len > max_name) return cap +| 1;
    const diff = if (a.len > b.len) a.len - b.len else b.len - a.len;
    if (diff > cap) return cap +| 1;
    var rows: [3][max_name + 1]u8 = undefined;
    for (0..b.len + 1) |j| rows[1][j] = @intCast(j);
    var prev2: usize = 0;
    var prev: usize = 1;
    var cur: usize = 2;
    for (a, 1..) |ca, i| {
        rows[cur][0] = @intCast(i);
        var row_min: u8 = rows[cur][0];
        for (b, 1..) |cb, j| {
            const sub: u8 = rows[prev][j - 1] + @intFromBool(ca != cb);
            var v = @min(sub, @min(rows[prev][j], rows[cur][j - 1]) + 1);
            if (i > 1 and j > 1 and ca == b[j - 2] and a[i - 2] == cb) v = @min(v, rows[prev2][j - 2] + 1);
            rows[cur][j] = v;
            row_min = @min(row_min, v);
        }
        if (row_min > cap) return cap +| 1;
        const t = prev2;
        prev2 = prev;
        prev = cur;
        cur = t;
    }
    return @min(rows[prev][b.len], cap +| 1);
}

/// Typos tolerated for a query of `len` bytes: none up to 3, one up to 6, two beyond.
fn typoBudget(len: usize) u8 {
    return if (len <= 3) 0 else if (len <= 6) 1 else 2;
}

fn lenPenalty(c: []const u8, q: []const u8) i32 {
    return @intCast(@min(c.len -| q.len, 99));
}

/// Scores how well candidate `c` names query `q` (both normalized); 0 means no match.
fn score(c: []const u8, q: []const u8) i32 {
    if (std.mem.eql(u8, c, q)) return 1000;
    var best: i32 = 0;
    if (q.len >= 3 and std.mem.startsWith(u8, c, q)) best = @max(best, 800 - lenPenalty(c, q));
    var it = std.mem.tokenizeScalar(u8, c, ' ');
    const budget = typoBudget(q.len);
    while (it.next()) |w| {
        if (std.mem.eql(u8, w, q)) best = @max(best, 900 - lenPenalty(c, q));
        if (q.len >= 3 and std.mem.startsWith(u8, w, q)) best = @max(best, 700 - lenPenalty(c, q));
        if (budget > 0) {
            const d = editDistance(w, q, budget);
            if (d <= budget) best = @max(best, 450 - 100 * @as(i32, d) - lenPenalty(c, w));
        }
    }
    if (q.len >= 4 and std.mem.indexOf(u8, c, q) != null) best = @max(best, 600 - lenPenalty(c, q));
    if (budget > 0) {
        const d = editDistance(c, q, budget);
        if (d <= budget) best = @max(best, 500 - 100 * @as(i32, d));
    }
    return best;
}

/// Streams installed application names and keeps the one that best matches a query.
pub const Best = struct {
    query: Norm = .{},
    name: [max_name]u8 = undefined,
    name_len: u8 = 0,
    score: i32 = 0,

    /// Null when the query is empty, too long, or under two characters once normalized.
    pub fn init(query: []const u8) ?Best {
        var b: Best = .{};
        if (!normalize(clean(query), &b.query) or b.query.len < 2) return null;
        return b;
    }

    /// Offers one installed application by its display name ("Calculator", "Google Chrome").
    pub fn consider(b: *Best, candidate: []const u8) void {
        if (candidate.len == 0 or candidate.len > max_name) return;
        var n: Norm = .{};
        if (!normalize(candidate, &n)) return;
        const s = score(n.slice(), b.query.slice());
        if (s <= b.score) return; // ties keep the earlier (already shorter or equal) candidate
        b.score = s;
        @memcpy(b.name[0..candidate.len], candidate);
        b.name_len = @intCast(candidate.len);
    }

    pub fn best(b: *const Best) ?[]const u8 {
        return if (b.name_len == 0) null else b.name[0..b.name_len];
    }
};

// ------------------------------------------------------------------------------------------------ tests

const testing = std.testing;

fn pick(query: []const u8, names: []const []const u8) ?[]const u8 {
    var b = Best.init(query) orelse return null;
    for (names) |n| b.consider(n);
    const r = b.best() orelse return null;
    for (names) |n| if (std.mem.eql(u8, n, r)) return n;
    unreachable;
}

const installed = [_][]const u8{
    "Calendar",           "Calculator",  "Chess",           "Google Chrome",    "Microsoft Word", "Notes",
    "Safari",             "TextEdit",    "System Settings", "Activity Monitor", "Mail",           "Maps",
    "Visual Studio Code", "Photo Booth", "Photos",
};

test "normalize folds case, accents and punctuation" {
    var n: Norm = .{};
    try testing.expect(normalize("  Configuración   del_Sistema ", &n));
    try testing.expectEqualStrings("configuracion del sistema", n.slice());
    try testing.expect(normalize("MÚSICA", &n));
    try testing.expectEqualStrings("musica", n.slice());
    try testing.expect(!normalize(" -- ", &n));
    const too_long: [max_name + 1]u8 = @splat('x');
    try testing.expect(!normalize(&too_long, &n));
    try testing.expect(normalize(too_long[0..max_name], &n));
}

test "clean drops articles, quotes and an app suffix" {
    try testing.expectEqualStrings("calculator", clean("the calculator"));
    try testing.expectEqualStrings("calculadora", clean("  la calculadora "));
    try testing.expectEqualStrings("Calculator", clean("\"Calculator app\""));
    try testing.expectEqualStrings("Safari", clean("Safari.app"));
    try testing.expectEqualStrings("the", clean("the"));
    try testing.expectEqualStrings("app", clean("app"));
}

test "aliases cover translated and everyday names" {
    try testing.expectEqualStrings("Calculator", alias("la Calculadora").?);
    try testing.expectEqualStrings("System Settings", alias("configuración").?);
    try testing.expectEqualStrings("Activity Monitor", alias("task manager").?);
    try testing.expect(alias("Calculator") == null);
    try testing.expect(alias("") == null);
}

test "matcher resolves articles, prefixes, words and typos" {
    try testing.expectEqualStrings("Calculator", pick("the calculator", &installed).?);
    try testing.expectEqualStrings("Calculator", pick("calc", &installed).?);
    try testing.expectEqualStrings("Calculator", pick("calculater", &installed).?);
    try testing.expectEqualStrings("Calculator", pick("calcualtor", &installed).?);
    try testing.expectEqualStrings("Google Chrome", pick("chrome", &installed).?);
    try testing.expectEqualStrings("Google Chrome", pick("chorme", &installed).?);
    try testing.expectEqualStrings("Microsoft Word", pick("word", &installed).?);
    try testing.expectEqualStrings("Safari", pick("safary", &installed).?);
    try testing.expectEqualStrings("Photos", pick("photos", &installed).?);
    try testing.expectEqualStrings("Calendar", pick("calendar app", &installed).?);
}

test "matcher refuses what does not resemble an installed app" {
    try testing.expect(pick("spreadsheet", &installed) == null);
    try testing.expect(pick("x", &installed) == null);
    try testing.expect(pick("", &installed) == null);
    try testing.expect(pick("zzz", &installed) == null);
    try testing.expect(pick(&@as([200]u8, @splat('y')), &installed) == null);
}

test "edit distance is capped and bounded" {
    try testing.expectEqual(@as(u8, 0), editDistance("abc", "abc", 2));
    try testing.expectEqual(@as(u8, 1), editDistance("abcd", "abdc", 2));
    try testing.expectEqual(@as(u8, 3), editDistance("abcdef", "uvwxyz", 2));
    try testing.expectEqual(@as(u8, 3), editDistance(&@as([max_name + 1]u8, @splat('a')), "a", 2));
}
