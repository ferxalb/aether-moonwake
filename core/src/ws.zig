//! WebSocket (RFC 6455) client framing, sans-I/O.
//!
//! The host owns the socket and supplies randomness (mask keys, handshake nonce); this module only transforms bytes.
//! Client frames must be masked; masking is done in place with 32-byte vectors because outbound messages carry
//! base64 screenshots (hundreds of KB).
const std = @import("std");

pub const Opcode = struct {
    pub const continuation: u4 = 0;
    pub const text: u4 = 1;
    pub const binary: u4 = 2;
    pub const close: u4 = 8;
    pub const ping: u4 = 9;
    pub const pong: u4 = 10;
};

pub const guid = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11";

/// Sec-WebSocket-Key from 16 random bytes (24 base64 chars).
pub fn handshakeKey(nonce: [16]u8, out: *[24]u8) void {
    _ = std.base64.standard.Encoder.encode(out, &nonce);
}

/// Expected Sec-WebSocket-Accept for `key` (28 base64 chars).
pub fn acceptFor(key: []const u8, out: *[28]u8) void {
    var h = std.crypto.hash.Sha1.init(.{});
    h.update(key);
    h.update(guid);
    var d: [20]u8 = undefined;
    h.final(&d);
    _ = std.base64.standard.Encoder.encode(out, &d);
}

/// Writes a masked client frame header into `out` and returns its length (2..14).
pub fn encodeHeader(out: *[14]u8, opcode: u4, fin: bool, payload_len: u64, mask_key: [4]u8) usize {
    out[0] = @as(u8, if (fin) 0x80 else 0) | opcode;
    var n: usize = 2;
    if (payload_len < 126) {
        out[1] = 0x80 | @as(u8, @intCast(payload_len));
    } else if (payload_len <= 0xFFFF) {
        out[1] = 0x80 | 126;
        std.mem.writeInt(u16, out[2..4], @intCast(payload_len), .big);
        n = 4;
    } else {
        out[1] = 0x80 | 127;
        std.mem.writeInt(u64, out[2..10], payload_len, .big);
        n = 10;
    }
    @memcpy(out[n .. n + 4], &mask_key);
    return n + 4;
}

/// XOR-masks `data` in place; `offset` is the payload offset of data[0] (for masking in pieces).
pub fn mask(data: []u8, key: [4]u8, offset: usize) void {
    var k: [4]u8 = undefined;
    for (0..4) |i| k[i] = key[(offset + i) % 4];
    const V = @Vector(32, u8);
    var pat: [32]u8 = undefined;
    for (0..32) |i| pat[i] = k[i % 4];
    const pv: V = pat;
    var i: usize = 0;
    while (i + 32 <= data.len) : (i += 32) {
        const v: V = data[i..][0..32].*;
        data[i..][0..32].* = v ^ pv;
    }
    while (i < data.len) : (i += 1) data[i] ^= k[i % 4];
}

pub const Frame = struct {
    opcode: u4,
    payload: []const u8,
};

/// Incremental decoder for server frames (unmasked). Reassembles fragmented messages into `msg`. Control frames are
/// returned immediately (they may interleave with fragments). Oversized messages are dropped and counted.
pub const Decoder = struct {
    /// Bytes not yet consumed (partial header/payload carried across reads).
    acc: []u8,
    acc_len: usize = 0,
    msg: []u8,
    msg_len: usize = 0,
    msg_op: u4 = 0,
    in_msg: bool = false,
    dropping: bool = false,
    dropped: u64 = 0,
    protocol_error: bool = false,
    /// Remaining bytes of an oversized frame being discarded.
    skip_left: u64 = 0,
    /// Copy of the last control-frame payload (<= 125 B), so it survives the shift of `acc`.
    ctl: [125]u8 = undefined,

    pub fn init(acc: []u8, msg: []u8) Decoder {
        return .{ .acc = acc, .msg = msg };
    }

    pub fn reset(d: *Decoder) void {
        d.acc_len = 0;
        d.msg_len = 0;
        d.in_msg = false;
        d.dropping = false;
        d.protocol_error = false;
        d.skip_left = 0;
    }

    /// Space where the host should read socket bytes into; call `commit(n)` after.
    pub fn space(d: *Decoder) []u8 {
        return d.acc[d.acc_len..];
    }

    pub fn commit(d: *Decoder, n: usize) void {
        d.acc_len += n;
    }

    /// Returns the next complete frame/message or null if more bytes are needed. Slices are valid until the next
    /// call to `next`, `space`/`commit`.
    pub fn next(d: *Decoder) ?Frame {
        while (true) {
            if (d.skip_left > 0) {
                if (d.acc_len == 0) return null;
                const take: usize = @intCast(@min(d.skip_left, d.acc_len));
                d.consume(take);
                d.skip_left -= take;
                if (d.skip_left > 0) return null;
                continue;
            }
            const b = d.acc[0..d.acc_len];
            if (b.len < 2) return null;
            const fin = b[0] & 0x80 != 0;
            const op: u4 = @intCast(b[0] & 0x0F);
            if (b[0] & 0x70 != 0 or b[1] & 0x80 != 0) {
                d.protocol_error = true; // reserved bits or a masked server frame
                return null;
            }
            const valid_op = op == Opcode.continuation or op == Opcode.text or op == Opcode.binary or
                op == Opcode.close or op == Opcode.ping or op == Opcode.pong;
            if (!valid_op) {
                d.protocol_error = true; // reserved opcode (3..7, 11..15)
                return null;
            }
            var len: u64 = b[1] & 0x7F;
            var hl: usize = 2;
            if (len == 126) {
                if (b.len < 4) return null;
                len = std.mem.readInt(u16, b[2..4], .big);
                if (len < 126) {
                    d.protocol_error = true; // non-minimal 16-bit length
                    return null;
                }
                hl = 4;
            } else if (len == 127) {
                if (b.len < 10) return null;
                len = std.mem.readInt(u64, b[2..10], .big);
                if (len <= 0xFFFF or (len >> 63) != 0) {
                    d.protocol_error = true; // non-minimal or MSB=1 64-bit length (RFC 6455 §5.2)
                    return null;
                }
                hl = 10;
            }
            const is_control = op >= 8;
            if (is_control and (len > 125 or !fin)) {
                d.protocol_error = true;
                return null;
            }
            if (!is_control) {
                if (op == Opcode.continuation and !d.in_msg) {
                    d.protocol_error = true;
                    return null;
                }
                if (op != Opcode.continuation and d.in_msg) {
                    d.protocol_error = true;
                    return null;
                }
            }
            // A frame larger than the accumulator can never complete: stream it into the drop counter.
            if (len > d.acc.len -| hl) {
                if (is_control) {
                    d.protocol_error = true;
                    return null;
                }
                return d.skipHuge(b, hl, len, op, fin);
            }
            const total = hl + @as(usize, @intCast(len));
            if (b.len < total) return null;
            const payload = b[hl..total];
            if (is_control) {
                // Copy into the message tail area is not needed: return a view, then shift on next call.
                const f: Frame = .{ .opcode = op, .payload = d.stash(payload) };
                d.consume(total);
                return f;
            }
            if (op != Opcode.continuation) {
                d.in_msg = true;
                d.msg_op = op;
                d.msg_len = 0;
                d.dropping = false;
            }
            if (!d.dropping) {
                if (d.msg_len + payload.len > d.msg.len) {
                    d.dropping = true;
                } else {
                    @memcpy(d.msg[d.msg_len .. d.msg_len + payload.len], payload);
                    d.msg_len += payload.len;
                }
            }
            d.consume(total);
            if (fin) {
                d.in_msg = false;
                if (d.dropping) {
                    d.dropped += 1;
                    d.dropping = false;
                    continue;
                }
                return .{ .opcode = d.msg_op, .payload = d.msg[0..d.msg_len] };
            }
        }
    }

    fn stash(d: *Decoder, p: []const u8) []const u8 {
        @memcpy(d.ctl[0..p.len], p);
        return d.ctl[0..p.len];
    }

    fn consume(d: *Decoder, n: usize) void {
        std.mem.copyForwards(u8, d.acc[0 .. d.acc_len - n], d.acc[n..d.acc_len]);
        d.acc_len -= n;
    }

    // Oversized frame: drop bytes as they arrive. Tracks the remainder in `skip_left`.
    fn skipHuge(d: *Decoder, b: []const u8, hl: usize, len: u64, op: u4, fin: bool) ?Frame {
        if (d.skip_left == 0) {
            if (b.len < hl) return null;
            d.skip_left = len;
            d.consume(hl);
            if (op != Opcode.continuation) d.in_msg = true;
            if (fin) {
                d.in_msg = false;
                d.dropping = false;
                d.dropped += 1;
            } else {
                d.dropping = true;
            }
        }
        const take: usize = @intCast(@min(d.skip_left, d.acc_len));
        d.consume(take);
        d.skip_left -= take;
        return null;
    }

    /// True while an oversized frame is being discarded (the caller should keep reading).
    pub fn skipping(d: *const Decoder) bool {
        return d.skip_left > 0;
    }
};

test "ws accept key matches RFC 6455 example" {
    var out: [28]u8 = undefined;
    acceptFor("dGhlIHNhbXBsZSBub25jZQ==", &out);
    try std.testing.expectEqualStrings("s3pPLMBiTxaQ9kYGzzhZRbK+xOo=", &out);
}

test "ws mask round trip and header sizes" {
    var data: [100]u8 = undefined;
    for (&data, 0..) |*c, i| c.* = @intCast(i);
    const key = [4]u8{ 1, 2, 3, 4 };
    mask(data[0..37], key, 0);
    mask(data[37..], key, 37);
    mask(&data, key, 0);
    for (data, 0..) |c, i| try std.testing.expectEqual(@as(u8, @intCast(i)), c);
    var h: [14]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 6), encodeHeader(&h, Opcode.text, true, 5, key));
    try std.testing.expectEqual(@as(usize, 8), encodeHeader(&h, Opcode.text, true, 300, key));
    try std.testing.expectEqual(@as(usize, 14), encodeHeader(&h, Opcode.text, true, 70000, key));
}

test "ws decoder reassembles fragments, interleaved ping, split reads" {
    // text "Hel" (fin=0), ping "x", continuation "lo" (fin=1)
    const stream = [_]u8{ 0x01, 3, 'H', 'e', 'l', 0x89, 1, 'x', 0x80, 2, 'l', 'o' };
    var acc: [64]u8 = undefined;
    var msg: [64]u8 = undefined;
    var d = Decoder.init(&acc, &msg);
    var got_ping = false;
    var got_text = false;
    for (stream) |byte| {
        d.space()[0] = byte;
        d.commit(1);
        while (d.next()) |f| {
            if (f.opcode == Opcode.ping) {
                try std.testing.expectEqualStrings("x", f.payload);
                got_ping = true;
            } else {
                try std.testing.expectEqualStrings("Hello", f.payload);
                got_text = true;
            }
        }
    }
    try std.testing.expect(got_ping and got_text and !d.protocol_error);
}

test "ws decoder rejects reserved opcodes, bad lengths, and invalid fragmentation" {
    var acc: [64]u8 = undefined;
    var msg: [64]u8 = undefined;
    const cases = [_][]const u8{
        &.{ 0x83, 0x00 }, // reserved data opcode 3
        &.{ 0x8B, 0x00 }, // reserved control opcode 11
        &.{ 0x81, 126, 0x00, 0x10 }, // non-minimal 16-bit length
        &.{ 0x81, 127, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x10, 0x00 }, // non-minimal 64-bit length
        &.{ 0x81, 127, 0x80, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00 }, // MSB=1 64-bit length
        &.{ 0x80, 126, 0x01, 0x00 }, // unexpected oversized continuation frame
        &.{ 0x01, 1, 'a', 0x81, 1, 'b' }, // new data frame while fragmented message is open
    };
    for (cases) |bytes| {
        var d = Decoder.init(&acc, &msg);
        @memcpy(d.space()[0..bytes.len], bytes);
        d.commit(bytes.len);
        _ = d.next();
        try std.testing.expect(d.protocol_error);
    }
}
