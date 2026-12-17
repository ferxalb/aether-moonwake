//! macOS microphone detection and capture for voice input.
const std = @import("std");
const cf = @import("cf.zig");

// ------------------------------------------------------------------------------------------------ device probe

const AudioObjectID = u32;
const AudioObjectPropertyAddress = extern struct {
    selector: u32,
    scope: u32,
    element: u32,
};

const kAudioObjectSystemObject: AudioObjectID = 1;
const kAudioObjectUnknown: AudioObjectID = 0;
const kAudioHardwarePropertyDefaultInputDevice: u32 = 0x64496E20; // 'dIn '
const kAudioObjectPropertyScopeGlobal: u32 = 0x676C6F62; // 'glob'
const kAudioObjectPropertyElementMain: u32 = 0;

extern "c" fn AudioObjectGetPropertyData(
    object_id: AudioObjectID,
    address: *const AudioObjectPropertyAddress,
    qualifier_size: u32,
    qualifier_data: ?*const anyopaque,
    data_size: *u32,
    out_data: *anyopaque,
) i32;

/// Returns true when macOS reports an active default audio input device.
pub fn hasInputDevice() bool {
    const addr: AudioObjectPropertyAddress = .{
        .selector = kAudioHardwarePropertyDefaultInputDevice,
        .scope = kAudioObjectPropertyScopeGlobal,
        .element = kAudioObjectPropertyElementMain,
    };
    var dev: AudioObjectID = kAudioObjectUnknown;
    var size: u32 = @sizeOf(AudioObjectID);
    const st = AudioObjectGetPropertyData(kAudioObjectSystemObject, &addr, 0, null, &size, &dev);
    return st == 0 and dev != kAudioObjectUnknown;
}

// ------------------------------------------------------------------------------------------------ microphone

/// AudioQueue capture at 24 kHz mono PCM16 into an SPSC byte ring (the AudioQueue thread only copies bytes).
pub const Mic = struct {
    queue: ?cf.AudioQueueRef = null,
    ring: []u8,
    head: std.atomic.Value(usize) = .init(0), // write index (producer)
    tail: std.atomic.Value(usize) = .init(0), // read index (consumer)
    overruns: std.atomic.Value(u64) = .init(0),
    level: std.atomic.Value(u32) = .init(0), // last buffer RMS (0..32767)

    pub fn init(gpa: std.mem.Allocator, seconds: u32) !Mic {
        return .{ .ring = try gpa.alloc(u8, 24000 * 2 * seconds) };
    }

    pub fn start(m: *Mic) !void {
        const fmt: cf.AudioStreamBasicDescription = .{
            .sample_rate = 24000,
            .format_id = cf.kAudioFormatLinearPCM,
            .format_flags = cf.kAudioFormatFlagIsSignedInteger | cf.kAudioFormatFlagIsPacked,
            .bytes_per_packet = 2,
            .frames_per_packet = 1,
            .bytes_per_frame = 2,
            .channels_per_frame = 1,
            .bits_per_channel = 16,
        };
        var q: ?cf.AudioQueueRef = null;
        if (cf.AudioQueueNewInput(&fmt, callback, m, null, null, 0, &q) != 0) return error.AudioQueue;
        m.queue = q;
        for (0..4) |_| {
            var b: ?cf.AudioQueueBufferRef = null;
            if (cf.AudioQueueAllocateBuffer(q.?, 2400, &b) != 0) return error.AudioQueue; // 50 ms
            _ = cf.AudioQueueEnqueueBuffer(q.?, b.?, 0, null);
        }
        if (cf.AudioQueueStart(q.?, null) != 0) return error.AudioQueue;
    }

    pub fn stop(m: *Mic) void {
        if (m.queue) |q| {
            _ = cf.AudioQueueStop(q, true);
            _ = cf.AudioQueueDispose(q, true);
        }
        m.queue = null;
    }

    fn callback(user: ?*anyopaque, q: cf.AudioQueueRef, b: cf.AudioQueueBufferRef, _: ?*const anyopaque, _: u32, _: ?*const anyopaque) callconv(.c) void {
        const m: *Mic = @ptrCast(@alignCast(user.?));
        const data = b.data[0..b.size];
        m.write(data);
        // RMS for local VAD
        var sum: u64 = 0;
        const samples = std.mem.bytesAsSlice(i16, data[0 .. data.len & ~@as(usize, 1)]);
        for (samples) |s| sum += @as(u64, @intCast(@as(i32, s) * @as(i32, s)));
        if (samples.len > 0) m.level.store(@intFromFloat(@sqrt(@as(f64, @floatFromInt(sum / samples.len)))), .release);
        _ = cf.AudioQueueEnqueueBuffer(q, b, 0, null);
    }

    pub fn write(m: *Mic, data: []const u8) void {
        const cap = m.ring.len;
        const h = m.head.load(.monotonic);
        const t = m.tail.load(.acquire);
        if (cap - (h - t) < data.len) {
            _ = m.overruns.fetchAdd(1, .monotonic); // realtime thread never blocks: drop this buffer
            return;
        }
        for (data, 0..) |byte, i| m.ring[(h + i) % cap] = byte;
        m.head.store(h + data.len, .release);
    }

    /// Consumer: copies up to out.len available bytes.
    pub fn read(m: *Mic, out: []u8) usize {
        const cap = m.ring.len;
        const t = m.tail.load(.monotonic);
        const h = m.head.load(.acquire);
        const n = @min(h - t, out.len) & ~@as(usize, 1);
        for (0..n) |i| out[i] = m.ring[(t + i) % cap];
        m.tail.store(t + n, .release);
        return n;
    }

    /// Discard everything buffered (O(1)).
    pub fn clear(m: *Mic) void {
        m.tail.store(m.head.load(.acquire), .release);
    }
};
