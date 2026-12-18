//! Trace format for deterministic replay, and the canonical command-stream hash.
//!
//! File layout (little-endian):
//!   "DIVETRC1" | u32 config_size | config bytes
//!   records: u8 tag
//!     1 FEED   : u64 now | u32 count | count x (event bytes with pointers zeroed | variable payload)
//!                payload: frame -> n_rects*16 bytes; ax_upsert -> label bytes, value bytes; propose -> text bytes
//!     2 POLL   : u64 now | u32 cap
//!     3 CANCEL : (moonwake_cancel was called here)
//! A C host can write the same format (see hosts/x11/host.c).
const std = @import("std");
const moonwake = @import("moonwake");
const abi = moonwake.abi;
const Engine = moonwake.engine.Engine;

pub const magic = "DIVETRC1";
pub const tag_feed: u8 = 1;
pub const tag_poll: u8 = 2;
pub const tag_cancel: u8 = 3;

pub const Recorder = struct {
    buf: std.ArrayList(u8) = .empty,
    gpa: std.mem.Allocator,

    pub fn init(gpa: std.mem.Allocator, cfg: abi.Config) !Recorder {
        var r: Recorder = .{ .gpa = gpa };
        try r.buf.appendSlice(gpa, magic);
        try r.int(u32, @sizeOf(abi.Config));
        try r.buf.appendSlice(gpa, std.mem.asBytes(&cfg));
        return r;
    }
    pub fn deinit(r: *Recorder) void {
        r.buf.deinit(r.gpa);
    }
    fn int(r: *Recorder, comptime T: type, v: T) !void {
        var b: [@sizeOf(T)]u8 = undefined;
        std.mem.writeInt(T, &b, v, .little);
        try r.buf.appendSlice(r.gpa, &b);
    }
    pub fn feed(r: *Recorder, now: u64, evs: []const abi.Event) !void {
        try r.buf.append(r.gpa, tag_feed);
        try r.int(u64, now);
        try r.int(u32, @intCast(evs.len));
        for (evs) |ev| {
            var z = ev;
            switch (ev.kind) {
                // pointers become presence markers (null stays null, anything else becomes an aligned sentinel)
                abi.Ev.frame => z.u.frame.rects = if (ev.u.frame.rects != null) @ptrFromInt(@alignOf(abi.Rect)) else null,
                abi.Ev.ax_upsert => {
                    z.u.ax.label.ptr = if (ev.u.ax.label.ptr != null) @ptrFromInt(1) else null;
                    z.u.ax.value.ptr = if (ev.u.ax.value.ptr != null) @ptrFromInt(1) else null;
                },
                abi.Ev.action_propose => z.u.propose.text.ptr = if (ev.u.propose.text.ptr != null) @ptrFromInt(1) else null,
                abi.Ev.correction => z.u.correction.text.ptr = if (ev.u.correction.text.ptr != null) @ptrFromInt(1) else null,
                else => {},
            }
            try r.buf.appendSlice(r.gpa, std.mem.asBytes(&z));
            switch (ev.kind) {
                abi.Ev.frame => if (ev.u.frame.rects) |p| {
                    if (ev.u.frame.n_rects <= moonwake.engine.max_frame_rects)
                        try r.buf.appendSlice(r.gpa, std.mem.sliceAsBytes(p[0..ev.u.frame.n_rects]));
                },
                abi.Ev.ax_upsert => {
                    try r.buf.appendSlice(r.gpa, ev.u.ax.label.slice());
                    try r.buf.appendSlice(r.gpa, ev.u.ax.value.slice());
                },
                abi.Ev.action_propose => try r.buf.appendSlice(r.gpa, ev.u.propose.text.slice()),
                abi.Ev.correction => try r.buf.appendSlice(r.gpa, ev.u.correction.text.slice()),
                else => {},
            }
        }
    }
    pub fn poll(r: *Recorder, now: u64, cap: u32) !void {
        try r.buf.append(r.gpa, tag_poll);
        try r.int(u64, now);
        try r.int(u32, cap);
    }
    pub fn cancel(r: *Recorder) !void {
        try r.buf.append(r.gpa, tag_cancel);
    }
};

/// Canonical hash of emitted commands: all fields, with outbound text hashed by content (not pointer) and AX
/// deltas hashed by their text.
pub const Hasher = struct {
    h: std.hash.Wyhash = .init(0),
    count: u64 = 0,
    ax_buf: [1 << 16]u8 = undefined,

    pub fn add(s: *Hasher, e: *Engine, c: abi.Command) void {
        var z = c;
        var text: []const u8 = &.{};
        if (c.kind == abi.Cmd.post_input or c.kind == abi.Cmd.confirm_request) {
            text = c.u.post.text.slice();
            z.u.post.text.ptr = null;
        }
        // zero the union bytes not used by this kind so padding never leaks into the hash
        var canon: abi.Command = std.mem.zeroes(abi.Command);
        canon.kind = z.kind;
        canon.gen = z.gen;
        canon.id = z.id;
        canon.seq = z.seq;
        switch (z.kind) {
            abi.Cmd.post_input, abi.Cmd.confirm_request => canon.u.post = z.u.post,
            abi.Cmd.observe => canon.u.observe = z.u.observe,
            abi.Cmd.reject, abi.Cmd.action_done => canon.u.reject = z.u.reject,
            abi.Cmd.set_capture => canon.u.capture = z.u.capture,
            abi.Cmd.gen_changed => canon.u.gen = z.u.gen,
            abi.Cmd.cursor_update => canon.u.cursor = z.u.cursor,
            else => {},
        }
        s.h.update(std.mem.asBytes(&canon));
        s.h.update(text);
        if (c.kind == abi.Cmd.observe and c.u.observe.what & abi.ObsKind.ax_delta != 0) {
            const n = moonwake.moonwake_ax_delta(e, c.u.observe.ax_from, &s.ax_buf, s.ax_buf.len);
            s.h.update(s.ax_buf[0..@min(n, s.ax_buf.len)]);
        }
        s.count += 1;
    }
    pub fn final(s: *Hasher) u64 {
        return s.h.final();
    }
};

pub const ReplayResult = struct { hash: u64, commands: u64, feeds: u64, polls: u64, stats: abi.Stats };

pub fn replay(gpa: std.mem.Allocator, data: []const u8) !ReplayResult {
    var r = Reader{ .d = data };
    if (!std.mem.eql(u8, try r.take(8), magic)) return error.BadMagic;
    const csz = try r.int(u32);
    // Revision-1 traces (revision 1, 128-byte config) replay through the revision-1 path: the engine reads only that
    // prefix (cfg.struct_size == 128) and applies revision 1 semantics.
    if (csz != @sizeOf(abi.Config) and csz != abi.config_size_v1) return error.ConfigSize;
    var cfg: abi.Config = .{};
    @memcpy(std.mem.asBytes(&cfg)[0..csz], try r.take(csz));
    if (cfg.struct_size != csz) return error.ConfigSize;
    const size = moonwake.moonwake_memory_size(&cfg);
    if (size == 0) return error.BadConfig;
    const mem = try gpa.alignedAlloc(u8, .@"64", size);
    defer gpa.free(mem);
    var eng: ?*Engine = null;
    if (moonwake.moonwake_create(&cfg, mem.ptr, mem.len, &eng) != .ok) return error.Create;
    const e = eng.?;
    const hasher = try gpa.create(Hasher);
    defer gpa.destroy(hasher);
    hasher.* = .{};
    var res: ReplayResult = .{ .hash = 0, .commands = 0, .feeds = 0, .polls = 0, .stats = undefined };
    var evs: std.ArrayList(abi.Event) = .empty;
    defer evs.deinit(gpa);
    var out: std.ArrayList(abi.Command) = .empty;
    defer out.deinit(gpa);
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    while (r.pos < r.d.len) {
        const tag = (try r.take(1))[0];
        switch (tag) {
            tag_feed => {
                const now = try r.int(u64);
                const n = try r.int(u32);
                if (n > 65536) return error.BadCount;
                evs.clearRetainingCapacity();
                _ = arena_state.reset(.retain_capacity);
                const arena = arena_state.allocator();
                for (0..n) |_| {
                    var ev: abi.Event = undefined;
                    @memcpy(std.mem.asBytes(&ev), try r.take(@sizeOf(abi.Event)));
                    switch (ev.kind) {
                        abi.Ev.frame => if (ev.u.frame.rects == null) {} else if (ev.u.frame.n_rects > 0 and ev.u.frame.n_rects <= moonwake.engine.max_frame_rects) {
                            const b = try r.take(@as(usize, ev.u.frame.n_rects) * @sizeOf(abi.Rect));
                            const rects = try arena.alloc(abi.Rect, ev.u.frame.n_rects); // trace bytes are unaligned
                            @memcpy(std.mem.sliceAsBytes(rects), b);
                            ev.u.frame.rects = rects.ptr;
                        } else if (ev.u.frame.n_rects > moonwake.engine.max_frame_rects) {
                            ev.u.frame.rects = @ptrFromInt(@alignOf(abi.Rect)); // never dereferenced (full-screen path)
                        },
                        abi.Ev.ax_upsert => {
                            if (ev.u.ax.label.ptr != null) ev.u.ax.label.ptr = (try r.take(ev.u.ax.label.len)).ptr;
                            if (ev.u.ax.value.ptr != null) ev.u.ax.value.ptr = (try r.take(ev.u.ax.value.len)).ptr;
                        },
                        abi.Ev.action_propose => if (ev.u.propose.text.ptr != null) {
                            ev.u.propose.text.ptr = (try r.take(ev.u.propose.text.len)).ptr;
                        },
                        abi.Ev.correction => if (ev.u.correction.text.ptr != null) {
                            ev.u.correction.text.ptr = (try r.take(ev.u.correction.text.len)).ptr;
                        },
                        else => {},
                    }
                    try evs.append(gpa, ev);
                }
                var acc: u32 = 0;
                _ = moonwake.moonwake_feed(e, now, evs.items.ptr, @intCast(evs.items.len), &acc);
                res.feeds += 1;
            },
            tag_poll => {
                const now = try r.int(u64);
                const cap = try r.int(u32);
                if (cap > 65536) return error.BadCap;
                try out.resize(gpa, cap);
                var dl: u64 = 0;
                const n = moonwake.moonwake_poll(e, now, out.items.ptr, cap, &dl);
                for (out.items[0..n]) |c| hasher.add(e, c);
                res.polls += 1;
            },
            tag_cancel => _ = moonwake.moonwake_cancel(e),
            else => return error.BadTag,
        }
    }
    res.hash = hasher.final();
    res.commands = hasher.count;
    res.stats = e.statsSnapshot();
    return res;
}

const Reader = struct {
    d: []const u8,
    pos: usize = 0,
    fn take(r: *Reader, n: usize) ![]const u8 {
        if (r.d.len - r.pos < n) return error.Truncated;
        defer r.pos += n;
        return r.d[r.pos..][0..n];
    }
    fn int(r: *Reader, comptime T: type) !T {
        return std.mem.readInt(T, (try r.take(@sizeOf(T)))[0..@sizeOf(T)], .little);
    }
};
