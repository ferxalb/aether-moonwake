//! Procedure serialization and loading.
const std = @import("std");
const abi = @import("abi.zig");
const desk_mod = @import("desk.zig");
const resolve = @import("resolve.zig");
const policy = @import("policy.zig");
const vision = @import("vision.zig");
const Desk = desk_mod.Desk;
const testing = std.testing;
const TestDesk = desk_mod.TestDesk;
const hub_procedure = @import("procedure.zig");

const Anchor = hub_procedure.Anchor;
const max_steps = hub_procedure.max_steps;
const max_params = hub_procedure.max_params;
const param_name_cap = hub_procedure.param_name_cap;
const name_cap = hub_procedure.name_cap;
const sig_cap = hub_procedure.sig_cap;
const StepKind = hub_procedure.StepKind;
const ExpectKind = hub_procedure.ExpectKind;
const Step = hub_procedure.Step;
const Procedure = hub_procedure.Procedure;
const Store = hub_procedure.Store;
const labelPersistable = hub_procedure.labelPersistable;
const keyConsequential = hub_procedure.keyConsequential;
const press = hub_procedure.press;

pub const hex = "0123456789abcdef";

pub fn putHex(w: *resolve.BufWriter, v: u64) void {
    var b: [16]u8 = undefined;
    var i: usize = 16;
    var x = v;
    if (x == 0) {
        w.raw("0");
        return;
    }
    while (x != 0) : (x >>= 4) {
        i -= 1;
        b[i] = hex[@intCast(x & 15)];
    }
    w.raw(b[i..]);
}

pub fn putBytesHex(w: *resolve.BufWriter, bytes: []const u8) void {
    for (bytes) |c| w.raw(&[_]u8{ hex[c >> 4], hex[c & 15] });
}

pub fn putAnchor(w: *resolve.BufWriter, a: *const Anchor) void {
    w.print(" role={d} lh=", .{a.role});
    putHex(w, a.label_hash);
    if (labelPersistable(a.role) and a.label_len > 0) {
        w.raw(" label=");
        for (a.label[0..a.label_len]) |c| {
            // restricted alphabet: printable, no separators or quotes
            const ok = c >= 0x21 and c < 0x7f and c != '"' and c != '=' and c != '\\';
            w.raw(&[_]u8{if (ok) c else '_'});
        }
    }
    w.raw(" ah=");
    putHex(w, a.app_hash);
    w.raw(" tc=");
    putHex(w, a.title_class);
    for (a.anc, 0..) |h, i| {
        w.print(" a{d}=", .{i});
        putHex(w, h);
    }
    w.print(" ord={d}/{d} rel={d},{d},{d},{d} sc={d} nt={d}", .{ a.sib_ord, a.dup_n, a.rel[0], a.rel[1], a.rel[2], a.rel[3], @intFromBool(a.in_scroll), a.nbr_text });
    for (a.nbr, 0..) |h, i| {
        w.print(" n{d}=", .{i});
        putHex(w, h);
    }
    if (a.fp.valid != 0) {
        w.raw(" fp=");
        putHex(w, a.fp.dhash);
        w.raw(":");
        putBytesHex(w, &a.fp.grid);
        w.raw(":");
        putBytesHex(w, &a.fp.edge);
        w.print(":{d},{d},{d}", .{ a.fp.w, a.fp.h, a.fp.contrast });
    }
}

/// Serialize every procedure. Returns the byte count, or null when `buf` is too small.
pub fn serialize(store: *const Store, buf: []u8) ?usize {
    var w: resolve.BufWriter = .{ .buf = buf };
    w.raw("moonwake-procedures 1\n");
    for (store.procs) |*p| {
        if (!p.used) continue;
        w.print("proc {s} app=", .{p.nameSlice()});
        putHex(&w, p.app_hash);
        w.print(" appname={s} params=", .{sanitizeToken(p.app[0..p.app_len])});
        for (0..p.n_params) |i| {
            if (i > 0) w.raw(",");
            w.raw(p.paramName(i));
        }
        w.print(" ok={d} fail={d} unverified={d}\n", .{ p.successes, p.failures, p.unverified });
        w.raw(" sig");
        for (p.sig[0..p.n_sig]) |h| {
            w.raw(" ");
            putHex(&w, h);
        }
        w.raw("\n");
        for (p.steps[0..p.n_steps]) |*st| {
            w.print(" step {s} param={d} key={d} dy={d} conf={d} exp={s} xp={d}", .{ @tagName(st.kind), st.param, st.key, st.scroll_dy, @intFromBool(st.consequential), @tagName(st.expect), st.exp_param });
            w.raw("\n  a");
            putAnchor(&w, &st.anchor);
            w.raw("\n");
            if (st.expect != .none and st.expect != .window_changed and st.expect != .title_changed) {
                w.raw("  x");
                putAnchor(&w, &st.exp_anchor);
                w.raw("\n");
            }
        }
        w.raw("end\n");
    }
    if (w.overflow) return null;
    return w.len;
}

pub fn sanitizeToken(s: []const u8) []const u8 {
    // The caller prints this with {s}; an app name never contains spaces in the persisted form.
    const n = std.mem.indexOfAny(u8, s, " \t\n") orelse s.len;
    return s[0..n];
}

pub fn parseHex(s: []const u8) ?u64 {
    if (s.len == 0 or s.len > 16) return null;
    return std.fmt.parseInt(u64, s, 16) catch null;
}

pub fn parseBytesHex(s: []const u8, out: []u8) bool {
    if (s.len != out.len * 2) return false;
    for (out, 0..) |*o, i| {
        const hi = std.fmt.charToDigit(s[i * 2], 16) catch return false;
        const lo = std.fmt.charToDigit(s[i * 2 + 1], 16) catch return false;
        o.* = @intCast(hi * 16 + lo);
    }
    return true;
}

pub fn kv(tok: []const u8, key: []const u8) ?[]const u8 {
    if (tok.len >= key.len + 1 and std.mem.startsWith(u8, tok, key) and tok[key.len] == '=') return tok[key.len + 1 ..];
    return null;
}

pub fn parseAnchor(line: []const u8, a: *Anchor) bool {
    a.* = .{};
    var it = std.mem.tokenizeScalar(u8, line, ' ');
    _ = it.next(); // "a" or "x"
    while (it.next()) |t| {
        if (kv(t, "role")) |v| {
            a.role = std.fmt.parseInt(u8, v, 10) catch return false;
        } else if (kv(t, "lh")) |v| {
            a.label_hash = parseHex(v) orelse return false;
        } else if (kv(t, "label")) |v| {
            const n = @min(v.len, resolve.label_cap);
            @memcpy(a.label[0..n], v[0..n]);
            a.label_len = @intCast(n);
        } else if (kv(t, "ah")) |v| {
            a.app_hash = parseHex(v) orelse return false;
        } else if (kv(t, "tc")) |v| {
            a.title_class = parseHex(v) orelse return false;
        } else if (kv(t, "a0")) |v| {
            a.anc[0] = parseHex(v) orelse return false;
        } else if (kv(t, "a1")) |v| {
            a.anc[1] = parseHex(v) orelse return false;
        } else if (kv(t, "a2")) |v| {
            a.anc[2] = parseHex(v) orelse return false;
        } else if (kv(t, "ord")) |v| {
            const sl = std.mem.indexOfScalar(u8, v, '/') orelse return false;
            a.sib_ord = std.fmt.parseInt(u16, v[0..sl], 10) catch return false;
            a.dup_n = std.fmt.parseInt(u16, v[sl + 1 ..], 10) catch return false;
            if (a.dup_n == 0) return false;
        } else if (kv(t, "rel")) |v| {
            var rt = std.mem.splitScalar(u8, v, ',');
            for (&a.rel) |*r| r.* = std.fmt.parseInt(u16, rt.next() orelse return false, 10) catch return false;
        } else if (kv(t, "sc")) |v| {
            if (std.mem.eql(u8, v, "1")) {
                a.in_scroll = true;
            } else if (std.mem.eql(u8, v, "0")) {
                a.in_scroll = false;
            } else return false;
        } else if (kv(t, "nt")) |v| {
            a.nbr_text = std.fmt.parseInt(u8, v, 10) catch return false;
        } else if (kv(t, "n0")) |v| {
            a.nbr[0] = parseHex(v) orelse return false;
        } else if (kv(t, "n1")) |v| {
            a.nbr[1] = parseHex(v) orelse return false;
        } else if (kv(t, "n2")) |v| {
            a.nbr[2] = parseHex(v) orelse return false;
        } else if (kv(t, "n3")) |v| {
            a.nbr[3] = parseHex(v) orelse return false;
        } else if (kv(t, "fp")) |v| {
            var ft = std.mem.splitScalar(u8, v, ':');
            a.fp.dhash = parseHex(ft.next() orelse return false) orelse return false;
            if (!parseBytesHex(ft.next() orelse return false, &a.fp.grid)) return false;
            if (!parseBytesHex(ft.next() orelse return false, &a.fp.edge)) return false;
            var mt = std.mem.splitScalar(u8, ft.next() orelse return false, ',');
            a.fp.w = std.fmt.parseInt(u16, mt.next() orelse return false, 10) catch return false;
            a.fp.h = std.fmt.parseInt(u16, mt.next() orelse return false, 10) catch return false;
            a.fp.contrast = std.fmt.parseInt(u8, mt.next() orelse return false, 10) catch return false;
            a.fp.valid = 1;
        } else return false; // unknown field: the whole file is rejected
    }
    return true;
}

pub const LoadResult = struct { loaded: u32 = 0, rejected: u32 = 0 };

/// Parse a procedure file into `store` (imported procedures are untrusted until a verified run). Strict: any
/// malformed procedure is dropped whole; nothing in the file can execute anything by itself.
pub fn load(store: *Store, text: []const u8) LoadResult {
    var res: LoadResult = .{};
    var lines = std.mem.splitScalar(u8, text, '\n');
    const header = lines.next() orelse return res;
    if (!std.mem.eql(u8, std.mem.trim(u8, header, " \r"), "moonwake-procedures 1")) return res;
    var cur: Procedure = .{};
    var in_proc = false;
    var ok = true;
    var last_step: ?*Step = null;
    while (lines.next()) |raw| {
        const line = std.mem.trimEnd(u8, raw, "\r");
        if (line.len == 0) continue;
        if (std.mem.startsWith(u8, line, "proc ")) {
            if (in_proc) res.rejected += 1; // previous block was never closed with 'end'
            cur = .{ .used = true, .trusted = false };
            in_proc = true;
            ok = true;
            last_step = null;
            var it = std.mem.tokenizeScalar(u8, line[5..], ' ');
            const name = it.next() orelse {
                ok = false;
                continue;
            };
            if (name.len == 0 or name.len > name_cap) ok = false else {
                for (name) |c| if (!(std.ascii.isAlphanumeric(c) or c == '_' or c == '-' or c == '.')) {
                    ok = false;
                };
                @memcpy(cur.name[0..name.len], name);
                cur.name_len = @intCast(name.len);
            }
            while (it.next()) |t| {
                if (kv(t, "app")) |v| {
                    cur.app_hash = parseHex(v) orelse blk: {
                        ok = false;
                        break :blk 0;
                    };
                } else if (kv(t, "appname")) |v| {
                    const n = @min(v.len, cur.app.len);
                    @memcpy(cur.app[0..n], v[0..n]);
                    cur.app_len = @intCast(n);
                } else if (kv(t, "params")) |v| {
                    var pt = std.mem.splitScalar(u8, v, ',');
                    while (pt.next()) |pn| {
                        if (pn.len == 0) continue;
                        if (cur.n_params >= max_params or pn.len > param_name_cap) {
                            ok = false;
                            break;
                        }
                        for (pn) |c| if (!(std.ascii.isAlphanumeric(c) or c == '_')) {
                            ok = false;
                        };
                        @memcpy(cur.params[cur.n_params][0..pn.len], pn);
                        cur.param_len[cur.n_params] = @intCast(pn.len);
                        cur.n_params += 1;
                    }
                } else if (kv(t, "ok")) |v| {
                    cur.successes = std.fmt.parseInt(u32, v, 10) catch blk: {
                        ok = false;
                        break :blk 0;
                    };
                } else if (kv(t, "fail")) |v| {
                    cur.failures = std.fmt.parseInt(u32, v, 10) catch blk: {
                        ok = false;
                        break :blk 0;
                    };
                } else if (kv(t, "unverified")) |v| {
                    cur.unverified = std.fmt.parseInt(u32, v, 10) catch blk: {
                        ok = false;
                        break :blk 0;
                    };
                } else ok = false;
            }
            continue;
        }
        if (!in_proc) continue;
        if (std.mem.eql(u8, line, "end")) {
            if (ok and cur.n_steps > 0 and store.put(&cur) != null) res.loaded += 1 else res.rejected += 1;
            in_proc = false;
            continue;
        }
        const t = std.mem.trimStart(u8, line, " ");
        if (std.mem.startsWith(u8, t, "sig")) {
            var it = std.mem.tokenizeScalar(u8, t[3..], ' ');
            while (it.next()) |h| {
                if (cur.n_sig >= sig_cap) {
                    ok = false;
                    break;
                }
                cur.sig[cur.n_sig] = parseHex(h) orelse {
                    ok = false;
                    break;
                };
                cur.n_sig += 1;
            }
        } else if (std.mem.startsWith(u8, t, "step ")) {
            if (cur.n_steps >= max_steps) {
                ok = false;
                continue;
            }
            const st = &cur.steps[cur.n_steps];
            st.* = .{};
            cur.n_steps += 1;
            last_step = st;
            var it = std.mem.tokenizeScalar(u8, t[5..], ' ');
            const kname = it.next() orelse {
                ok = false;
                continue;
            };
            st.kind = std.meta.stringToEnum(StepKind, kname) orelse blk: {
                ok = false;
                break :blk .press;
            };
            while (it.next()) |tok| {
                if (kv(tok, "param")) |v| {
                    st.param = std.fmt.parseInt(u8, v, 10) catch 255;
                    if (st.param > cur.n_params) ok = false;
                } else if (kv(tok, "key")) |v| {
                    st.key = std.fmt.parseInt(u32, v, 10) catch blk: {
                        ok = false;
                        break :blk 0;
                    };
                } else if (kv(tok, "dy")) |v| {
                    st.scroll_dy = std.fmt.parseInt(i16, v, 10) catch blk: {
                        ok = false;
                        break :blk 0;
                    };
                } else if (kv(tok, "conf")) |v| {
                    if (std.mem.eql(u8, v, "1")) {
                        st.consequential = true;
                    } else if (std.mem.eql(u8, v, "0")) {
                        st.consequential = false;
                    } else ok = false;
                } else if (kv(tok, "exp")) |v| {
                    st.expect = std.meta.stringToEnum(ExpectKind, v) orelse blk: {
                        ok = false;
                        break :blk .none;
                    };
                } else if (kv(tok, "xp")) |v| {
                    st.exp_param = std.fmt.parseInt(u8, v, 10) catch 255;
                    if (st.exp_param > cur.n_params) ok = false;
                } else ok = false;
            }
            if (st.kind == .set_value and st.param == 0) ok = false; // typed text must be a parameter
            // Keys with consequences are always confirmed whatever the file says.
            if (st.kind == .key and keyConsequential(st.key)) st.consequential = true;
        } else if (std.mem.startsWith(u8, t, "a ")) {
            if (last_step) |st| {
                if (!parseAnchor(t, &st.anchor)) ok = false;
            } else ok = false;
        } else if (std.mem.startsWith(u8, t, "x ")) {
            if (last_step) |st| {
                if (!parseAnchor(t, &st.exp_anchor)) ok = false;
            } else ok = false;
        } else ok = false;
    }
    if (in_proc) res.rejected += 1; // trailing unclosed block
    return res;
}

// ------------------------------------------------------------------------------------------------ tests
