//! Host-independent checks of the Linux PAL seam: C and Zig record layouts agree, and the PNG encoder
//! produces a valid image and fails closed on every undersized buffer. Runs on every host.
const std = @import("std");
const pal_abi = @import("pal_abi");

extern fn odl_test_pal_layout(out: [*]usize, cap: usize) usize;
extern fn odl_encode_png_bgra(bgra: [*]const u8, stride: u32, rw: u32, rh: u32, scratch: [*]u8, scratch_cap: usize, out: [*]u8, out_cap: usize) usize;
extern fn uncompress(dest: [*]u8, dest_len: *c_ulong, source: [*]const u8, source_len: c_ulong) c_int;

test "C and Zig agree on every PAL record layout" {
    const expected = [_]usize{
        @sizeOf(pal_abi.OdlRect),
        @sizeOf(pal_abi.OdlWinInfo),
        @offsetOf(pal_abi.OdlWinInfo, "z"),
        @offsetOf(pal_abi.OdlWinInfo, "title"),
        @offsetOf(pal_abi.OdlWinInfo, "app"),
        @sizeOf(pal_abi.OdlAxNode),
        @offsetOf(pal_abi.OdlAxNode, "label"),
        @offsetOf(pal_abi.OdlAxNode, "value"),
        @offsetOf(pal_abi.OdlAxNode, "win_idx"),
        @sizeOf(pal_abi.OdlAxWin),
        @offsetOf(pal_abi.OdlAxWin, "node_start"),
        @offsetOf(pal_abi.OdlAxWin, "app"),
        @offsetOf(pal_abi.OdlAxWin, "title"),
        @sizeOf(pal_abi.Capabilities),
        @offsetOf(pal_abi.Capabilities, "pipewire_runtime"),
    };
    var got: [expected.len]usize = undefined;
    try std.testing.expectEqual(expected.len, odl_test_pal_layout(&got, got.len));
    try std.testing.expectEqualSlices(usize, &expected, &got);
}

const w = 40;
const h = 24;
const stride = w * 4 + 12; // padded rows must be honored

fn fillImage(img: *[stride * h]u8) void {
    @memset(img, 0xEE);
    var s: u32 = 0x9E3779B9; // xorshift32: noisy pixels keep the PNG well above the 128-byte minimum
    for (0..h) |y| {
        for (0..w) |x| {
            const p = y * stride + x * 4;
            inline for (0..3) |ch| {
                s ^= s << 13;
                s ^= s >> 17;
                s ^= s << 5;
                img[p + ch] = @truncate(s);
            }
            img[p + 3] = 0x80; // alpha is dropped
        }
    }
}

/// Returns the payload of the chunk at `pos` after checking its CRC, and advances `pos`.
fn chunk(png: []const u8, pos: *usize, tag: *const [4]u8) ![]const u8 {
    const len = std.mem.readInt(u32, png[pos.*..][0..4], .big);
    try std.testing.expectEqualSlices(u8, tag, png[pos.* + 4 ..][0..4]);
    const body = png[pos.* + 4 .. pos.* + 8 + len];
    const crc = std.mem.readInt(u32, png[pos.* + 8 + len ..][0..4], .big);
    try std.testing.expectEqual(std.hash.Crc32.hash(body), crc);
    pos.* += 12 + len;
    return body[4..];
}

test "PNG encoder round-trips a padded BGRA region to RGB" {
    var img: [stride * h]u8 = undefined;
    fillImage(&img);
    var scratch: [(1 + w * 3) * h]u8 = undefined;
    var out: [8192]u8 = undefined;
    const n = odl_encode_png_bgra(&img, stride, w, h, &scratch, scratch.len, &out, out.len);
    try std.testing.expect(n > 0 and n <= out.len);
    const png = out[0..n];

    try std.testing.expectEqualSlices(u8, &.{ 0x89, 'P', 'N', 'G', '\r', '\n', 0x1A, '\n' }, png[0..8]);
    var pos: usize = 8;
    const ihdr = try chunk(png, &pos, "IHDR");
    try std.testing.expectEqual(@as(u32, w), std.mem.readInt(u32, ihdr[0..4], .big));
    try std.testing.expectEqual(@as(u32, h), std.mem.readInt(u32, ihdr[4..8], .big));
    try std.testing.expectEqualSlices(u8, &.{ 8, 2, 0, 0, 0 }, ihdr[8..13]);
    const idat = try chunk(png, &pos, "IDAT");
    _ = try chunk(png, &pos, "IEND");
    try std.testing.expectEqual(n, pos);

    var raw: [(1 + w * 3) * h]u8 = undefined;
    var raw_len: c_ulong = raw.len;
    try std.testing.expectEqual(@as(c_int, 0), uncompress(&raw, &raw_len, idat.ptr, @intCast(idat.len)));
    try std.testing.expectEqual(@as(c_ulong, raw.len), raw_len);
    for (0..h) |y| {
        const row = raw[y * (1 + w * 3) ..][0 .. 1 + w * 3];
        try std.testing.expectEqual(@as(u8, 1), row[0]); // Sub filter
        var prev = [3]u8{ 0, 0, 0 };
        for (0..w) |x| {
            const p = y * stride + x * 4;
            const rgb = [3]u8{ row[1 + x * 3] +% prev[0], row[2 + x * 3] +% prev[1], row[3 + x * 3] +% prev[2] };
            try std.testing.expectEqualSlices(u8, &.{ img[p + 2], img[p + 1], img[p + 0] }, &rgb);
            prev = rgb;
        }
    }
}

test "PNG encoder fails closed on invalid or undersized inputs" {
    var img: [stride * h]u8 = undefined;
    fillImage(&img);
    var scratch: [(1 + w * 3) * h]u8 = undefined;
    var out: [8192]u8 = undefined;
    const enc = odl_encode_png_bgra;
    try std.testing.expectEqual(@as(usize, 0), enc(&img, w * 4 - 1, w, h, &scratch, scratch.len, &out, out.len)); // stride < row
    try std.testing.expectEqual(@as(usize, 0), enc(&img, stride, w, h, &scratch, scratch.len - 1, &out, out.len)); // scratch
    try std.testing.expectEqual(@as(usize, 0), enc(&img, stride, 0, h, &scratch, scratch.len, &out, out.len)); // empty
    try std.testing.expectEqual(@as(usize, 0), enc(&img, stride, w, 0, &scratch, scratch.len, &out, out.len));
    try std.testing.expectEqual(@as(usize, 0), enc(&img, stride, w, h, &scratch, scratch.len, &out, 127)); // below minimum
    // Every output size short of the full image fails rather than truncating.
    const full = enc(&img, stride, w, h, &scratch, scratch.len, &out, out.len);
    try std.testing.expect(full > 128);
    var cap: usize = 128;
    while (cap < full) : (cap += 1) {
        try std.testing.expectEqual(@as(usize, 0), enc(&img, stride, w, h, &scratch, scratch.len, &out, cap));
    }
    try std.testing.expectEqual(full, enc(&img, stride, w, h, &scratch, scratch.len, &out, full));
}
