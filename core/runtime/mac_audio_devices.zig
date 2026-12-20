//! Input devices for the Voice settings: a bounded list of (unique id, name) pairs read from CoreAudio. Listing
//! devices never opens one and needs no microphone permission.
const std = @import("std");
const cf = @import("cf.zig");

const Object = u32;
const Address = extern struct { selector: u32, scope: u32, element: u32 };

const system_object: Object = 1;
const sel_devices: u32 = 0x64657623; // 'dev#'
const sel_streams: u32 = 0x73746d23; // 'stm#'
const sel_uid: u32 = 0x75696420; // 'uid '
const sel_name: u32 = 0x6c6e616d; // 'lnam'
const scope_global: u32 = 0x676c6f62; // 'glob'
const scope_input: u32 = 0x696e7074; // 'inpt'

extern "c" fn AudioObjectGetPropertyDataSize(id: Object, addr: *const Address, qsize: u32, q: ?*const anyopaque, size: *u32) i32;
extern "c" fn AudioObjectGetPropertyData(id: Object, addr: *const Address, qsize: u32, q: ?*const anyopaque, size: *u32, out: *anyopaque) i32;

pub const max_devices = 16;
pub const uid_cap = 96;
pub const name_cap = 64;

pub const Device = struct {
    uid: [uid_cap]u8 = @splat(0),
    name: [name_cap]u8 = @splat(0),

    pub fn uidSlice(d: *const Device) []const u8 {
        return std.mem.sliceTo(&d.uid, 0);
    }
    pub fn nameSlice(d: *const Device) []const u8 {
        return std.mem.sliceTo(&d.name, 0);
    }
};

pub const List = struct {
    items: [max_devices]Device = undefined,
    len: usize = 0,

    pub fn find(l: *const List, uid: []const u8) ?usize {
        for (l.items[0..l.len], 0..) |*d, i| if (std.mem.eql(u8, d.uidSlice(), uid)) return i;
        return null;
    }
};

fn cfString(obj: Object, selector: u32, out: []u8) bool {
    const addr: Address = .{ .selector = selector, .scope = scope_global, .element = 0 };
    var s: ?cf.CFStringRef = null;
    var size: u32 = @sizeOf(?cf.CFStringRef);
    if (AudioObjectGetPropertyData(obj, &addr, 0, null, &size, @ptrCast(&s)) != 0) return false;
    const v = s orelse return false;
    defer cf.CFRelease(v);
    const r = cf.toUtf8Checked(v, out[0 .. out.len - 1]);
    return r.bytes.len > 0 and !r.truncated;
}

fn hasInput(obj: Object) bool {
    const addr: Address = .{ .selector = sel_streams, .scope = scope_input, .element = 0 };
    var size: u32 = 0;
    return AudioObjectGetPropertyDataSize(obj, &addr, 0, null, &size) == 0 and size > 0;
}

/// The input-capable devices currently present, at most `max_devices`.
pub fn inputs() List {
    var out: List = .{};
    const addr: Address = .{ .selector = sel_devices, .scope = scope_global, .element = 0 };
    var size: u32 = 0;
    if (AudioObjectGetPropertyDataSize(system_object, &addr, 0, null, &size) != 0) return out;
    var ids: [64]Object = undefined;
    size = @min(size, @sizeOf(@TypeOf(ids)));
    if (AudioObjectGetPropertyData(system_object, &addr, 0, null, &size, &ids) != 0) return out;
    for (ids[0 .. size / @sizeOf(Object)]) |id| {
        if (out.len == max_devices) break;
        if (!hasInput(id)) continue;
        var d: Device = .{};
        if (!cfString(id, sel_uid, &d.uid)) continue;
        if (!cfString(id, sel_name, &d.name)) @memcpy(d.name[0..7], "Unnamed");
        out.items[out.len] = d;
        out.len += 1;
    }
    return out;
}

test "an empty list finds nothing" {
    const l: List = .{};
    try std.testing.expect(l.find("x") == null);
}
