//! Egress and model-guard benchmarks: redaction of an egress frame, the injection scan and the map delta of a
//! model turn. Each runs once per screenshot or per turn, so their p99 adds directly to turn latency.
const std = @import("std");
const moonwake = @import("moonwake");
const hub_bench = @import("bench.zig");

const now = hub_bench.now;
const Bench = hub_bench.Bench;

pub fn benchGuard(b: *Bench, gpa: std.mem.Allocator, iters_in: usize) !void {
    const reps = @min(iters_in / 20, 2000);
    const w: u32 = 1280;
    const h: u32 = 800;
    const frame = try gpa.alignedAlloc(u8, .@"64", @as(usize, w) * h * 4);
    defer gpa.free(frame);
    const scratch = try gpa.alignedAlloc(u8, .@"64", frame.len);
    defer gpa.free(scratch);
    @memset(frame, 0x5A);

    // 32 password-field-sized rects (worst case of the per-frame bound), with the scratch copy the host makes.
    var fields: [moonwake.redact.max_rects]moonwake.abi.Rect = undefined;
    for (&fields, 0..) |*r, i| r.* = .{ .x = 40 + @as(i32, @intCast(i % 4)) * 300, .y = 30 + @as(i32, @intCast(i / 4)) * 90, .w = 220, .h = 28 };
    var painted: u64 = 0;
    for (0..reps) |_| {
        const t0 = now();
        @memcpy(scratch, frame);
        painted +%= moonwake.redact.apply(scratch, w, h, w * 4, &fields);
        b.samples.add(now() - t0);
    }
    std.mem.doNotOptimizeAway(painted);
    try b.emit("P9_redact_copy+32_fields_1280x800", "");
    const window = [_]moonwake.abi.Rect{.{ .x = 200, .y = 100, .w = 800, .h = 560 }};
    for (0..reps) |_| {
        const t0 = now();
        @memcpy(scratch, frame);
        painted +%= moonwake.redact.apply(scratch, w, h, w * 4, &window);
        b.samples.add(now() - t0);
    }
    std.mem.doNotOptimizeAway(painted);
    try b.emit("P9_redact_copy+excluded_window_800x560", "");

    // A map at the 4 KB context cap with no injection phrase (the common case: the full scan runs).
    var map_a: [4096]u8 = undefined;
    var map_b: [4096]u8 = undefined;
    const la = buildMap(&map_a, 0);
    const lb = buildMap(&map_b, 7);
    var hits: usize = 0;
    for (0..reps) |_| {
        const t0 = now();
        hits +%= @intFromBool(moonwake.injection.scan(la) != null);
        b.samples.add(now() - t0);
    }
    std.mem.doNotOptimizeAway(hits);
    try b.emit("P9_injection_scan_4KB_map", ",\"bytes\":4096");

    var out: [4096 + 256]u8 = undefined;
    var kinds: usize = 0;
    for (0..reps) |_| {
        const t0 = now();
        kinds +%= @backingInt(std.meta.activeTag(moonwake.map_delta.write(la, lb, &out)));
        b.samples.add(now() - t0);
    }
    std.mem.doNotOptimizeAway(kinds);
    const r = moonwake.map_delta.write(la, lb, &out);
    const sent: usize = switch (r) {
        .full => lb.len,
        .unchanged => |t| t.len,
        .delta => |t| t.len,
    };
    var extra: [96]u8 = undefined;
    try b.emit("P9_map_delta_4KB_one_value_changed", std.fmt.bufPrint(&extra, ",\"full_bytes\":{d},\"sent_bytes\":{d}", .{ lb.len, sent }) catch "");
}

/// A desktop map in resolve.contextText format filling `buf`; `changed` marks one element whose value differs.
fn buildMap(buf: []u8, changed: usize) []const u8 {
    var n: usize = 0;
    n += (std.fmt.bufPrint(buf[n..], "@{d} screen 1280x800 windows 1\nw0 \"Bench\" app=bench 0,0,1280,800 z0 vis100% focus stable0ms\n", .{changed + 1}) catch return buf[0..n]).len;
    var i: usize = 0;
    while (true) : (i += 1) {
        var line: [96]u8 = undefined;
        const v: []const u8 = if (changed != 0 and i == changed) "edited" else "";
        const l = std.fmt.bufPrint(&line, "  e{x} btn \"Row {d}\" =\"{s}\" {d},{d},120,18\n", .{ (changed + 1) * 0x1000 + i, i, v, 10 + (i / 40) * 280, 20 + (i % 40) * 20 }) catch break;
        if (n + l.len > buf.len) break;
        @memcpy(buf[n..][0..l.len], l);
        n += l.len;
    }
    return buf[0..n];
}
