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

extern "c" fn AudioQueueSetProperty(q: cf.AudioQueueRef, id: u32, data: *const cf.CFStringRef, size: u32) i32;
const k_queue_current_device: u32 = 0x61716364; // 'aqcd'

/// Unique id of the input device chosen in Settings; empty follows the system default. Set on the main thread before
/// `Mic.start`. A device that is gone falls back to the system default.
pub var preferred_uid: [96]u8 = @splat(0);

/// AudioQueue capture at 24 kHz mono PCM16 into an SPSC byte ring (the AudioQueue thread only copies bytes).
pub const Mic = struct {
    queue: ?cf.AudioQueueRef = null,
    ring: []u8,
    head: std.atomic.Value(usize) = .init(0), // write index (producer)
    tail: std.atomic.Value(usize) = .init(0), // read index (consumer)
    overruns: std.atomic.Value(u64) = .init(0),
    level: std.atomic.Value(u32) = .init(0), // last buffer RMS (0..32767)

    pub fn init(gpa: std.mem.Allocator, seconds: u32) !Mic {
        return .{ .ring = try gpa.alloc(u8, @as(usize, 24000 * 2) * @min(seconds, 60)) };
    }

    pub fn deinit(m: *Mic, gpa: std.mem.Allocator) void {
        m.stop();
        gpa.free(m.ring);
        m.ring = &.{};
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
        errdefer m.stop();
        if (preferred_uid[0] != 0) {
            if (cf.str(std.mem.sliceTo(&preferred_uid, 0))) |uid| {
                defer cf.CFRelease(uid);
                _ = AudioQueueSetProperty(q.?, k_queue_current_device, &uid, @sizeOf(cf.CFStringRef));
            }
        }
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
        // RMS for local VAD (alignment-safe decoding)
        const count = data.len / 2;
        if (count > 0) {
            var sum: u64 = 0;
            var i: usize = 0;
            while (i + 1 < data.len) : (i += 2) {
                const s: i32 = std.mem.readInt(i16, data[i..][0..2], .little);
                sum += @as(u64, @intCast(s * s));
            }
            m.level.store(@intFromFloat(@sqrt(@as(f64, @floatFromInt(sum / count)))), .release);
        }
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
