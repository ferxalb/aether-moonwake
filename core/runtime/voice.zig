//! Streaming voice: microphone (AudioQueue, or PCM pushed by the app) → local energy VAD → OpenAI Realtime
//! transcription session (persistent WebSocket) → transcript → the runtime's local intent parser first, then the
//! agent (new task, follow-up or live correction). No conversational model call sits between speech and action.
//!
//! Local VAD decides turn boundaries so nothing is streamed while the user is silent (eliminate work: no audio
//! egress, no tokens, between utterances) and so barge-in reaches the engine on speech onset without a round trip.
const std = @import("std");
const moonwake = @import("moonwake");
const sync = @import("sync.zig");
const mac = @import("platform.zig");
const net = @import("net.zig");
const Runtime = @import("runtime.zig").Runtime;

const json = moonwake.json;
const openai = moonwake.openai;

pub const Config = struct {
    /// RMS threshold (PCM16) for speech onset; release is 60% of it
    threshold: u32 = 900,
    /// silence that ends a turn
    hangover_ns: u64 = 700 * std.time.ns_per_ms,
    /// audio kept before onset so the first syllable is not cut
    preroll_ms: u32 = 300,
    /// longest single turn (bounded upload)
    max_turn_ns: u64 = 30 * std.time.ns_per_s,
    language: ?[]const u8 = null,
    /// true: the host pushes PCM via push(); false: capture with AudioQueue
    external_audio: bool = false,
};

pub const Voice = struct {
    rt: *Runtime,
    cfg: Config,
    mic: mac.Mic,
    thread: ?std.Thread = null,
    running: std.atomic.Value(bool) = .init(false),
    ws: net.WebSocket,
    ws_acc: []u8,
    ws_msg: []u8,
    wbuf: []u8,
    preroll: []u8,
    pre_len: usize = 0,
    pre_head: usize = 0,
    in_speech: bool = false,
    speech_start: u64 = 0,
    last_voice: u64 = 0,
    turns: u64 = 0,
    last_error: [200]u8 = undefined,
    last_error_len: usize = 0,
    scratch: moonwake.provider.Scratch = .{},

    pub fn create(rt: *Runtime, cfg: Config) !*Voice {
        const gpa = rt.gpa;
        const v = try gpa.create(Voice);
        const ws_acc = try gpa.alloc(u8, 256 * 1024);
        const ws_msg = try gpa.alloc(u8, 256 * 1024);
        v.* = .{
            .rt = rt,
            .cfg = cfg,
            .mic = try mac.Mic.init(gpa, 10),
            .ws = net.WebSocket.init(&rt.net, ws_acc, ws_msg),
            .ws_acc = ws_acc,
            .ws_msg = ws_msg,
            .wbuf = try gpa.alloc(u8, 64 * 1024),
            .preroll = try gpa.alloc(u8, 24000 * 2 * cfg.preroll_ms / 1000),
        };
        return v;
    }

    pub fn start(v: *Voice) !void {
        if (v.running.load(.acquire)) return;
        if (!v.cfg.external_audio) try v.mic.start();
        errdefer if (!v.cfg.external_audio) v.mic.stop();
        v.running.store(true, .release);
        v.thread = sync.spawn(loop, .{v}) catch |e| {
            v.running.store(false, .release);
            return e;
        };
        v.rt.voice.store(v, .release);
        v.rt.setVoiceActive(true);
    }

    pub fn stop(v: *Voice) void {
        if (v.running.swap(false, .acq_rel)) {
            if (v.thread) |t| t.join();
            v.thread = null;
        }
        v.mic.stop();
        v.ws.close();
        _ = v.rt.voice.cmpxchgStrong(v, null, .acq_rel, .acquire);
        v.rt.setVoiceActive(false);
    }

    pub fn destroy(v: *Voice) void {
        const gpa = v.rt.gpa;
        v.stop();
        if (@hasField(@TypeOf(v.mic), "ring")) gpa.free(v.mic.ring);
        gpa.free(v.ws_acc);
        gpa.free(v.ws_msg);
        gpa.free(v.wbuf);
        gpa.free(v.preroll);
        gpa.destroy(v);
    }

    /// PCM16 mono 24 kHz from the host (the app's voice-processing I/O). Real-time safe: copies into a ring.
    pub fn push(v: *Voice, pcm: []const u8) void {
        v.mic.write(pcm);
        var sum: u64 = 0;
        const samples = std.mem.bytesAsSlice(i16, pcm[0 .. pcm.len & ~@as(usize, 1)]);
        for (samples) |s| sum += @as(u64, @intCast(@as(i32, s) * @as(i32, s)));
        if (samples.len > 0) v.mic.level.store(@intFromFloat(@sqrt(@as(f64, @floatFromInt(sum / samples.len)))), .release);
    }

    fn setError(v: *Voice, s: []const u8) void {
        const n = @min(s.len, v.last_error.len);
        @memcpy(v.last_error[0..n], s[0..n]);
        v.last_error_len = n;
    }

    fn connect(v: *Voice) bool {
        if (v.ws.open) return true;
        if (v.rt.key_len == 0) return false;
        v.ws.connect(v.rt.opts.realtime_url, v.rt.key_buf[0..v.rt.key_len]) catch |e| {
            v.setError(@errorName(e));
            v.rt.emitWarning("voice: transcription connect failed");
            return false;
        };
        var w = json.Writer.init(v.wbuf);
        openai.writeTranscriptionSession(&w, v.rt.opts.transcribe_model, v.cfg.language);
        if (!w.ok()) return false;
        v.ws.sendText(v.wbuf[0..w.len]) catch return false;
        return true;
    }

    fn sendAudio(v: *Voice, pcm: []const u8) void {
        if (!v.ws.open) return;
        // base64 expands 4/3; chunk so each message fits the buffer
        var off: usize = 0;
        while (off < pcm.len) {
            const n = @min(pcm.len - off, 24 * 1024);
            var w = json.Writer.init(v.wbuf);
            openai.writeAudioAppend(&w, pcm[off .. off + n]);
            if (!w.ok()) return;
            v.ws.sendText(v.wbuf[0..w.len]) catch {
                v.ws.close();
                return;
            };
            off += n;
        }
    }

    fn sendLiteral(v: *Voice, s: []const u8) void {
        if (!v.ws.open) return;
        @memcpy(v.wbuf[0..s.len], s);
        v.ws.sendText(v.wbuf[0..s.len]) catch v.ws.close();
    }

    fn keepPreroll(v: *Voice, pcm: []const u8) void {
        const cap = v.preroll.len;
        for (pcm) |b| {
            v.preroll[(v.pre_head + v.pre_len) % cap] = b;
            if (v.pre_len < cap) v.pre_len += 1 else v.pre_head = (v.pre_head + 1) % cap;
        }
    }

    fn flushPreroll(v: *Voice) void {
        const cap = v.preroll.len;
        var tmp: [4096]u8 = undefined;
        var done: usize = 0;
        while (done < v.pre_len) {
            const n = @min(tmp.len, v.pre_len - done);
            for (0..n) |i| tmp[i] = v.preroll[(v.pre_head + done + i) % cap];
            v.sendAudio(tmp[0..n]);
            done += n;
        }
        v.pre_len = 0;
        v.pre_head = 0;
    }

    fn loop(v: *Voice) void {
        var pcm: [2400]u8 = undefined; // 50 ms
        // Warm the connection up front so the first utterance does not pay the TLS handshake.
        _ = v.connect();
        while (v.running.load(.acquire) and v.rt.running.load(.acquire)) {
            // 1. audio
            const n = v.mic.read(&pcm);
            const now = sync.now();
            if (n > 0) {
                const level = rms(pcm[0..n]);
                const on = level >= v.cfg.threshold;
                const held = level >= v.cfg.threshold * 6 / 10;
                if (!v.in_speech) {
                    v.keepPreroll(pcm[0..n]);
                    if (on) {
                        v.in_speech = true;
                        v.speech_start = now;
                        v.last_voice = now;
                        v.rt.speechOnset(); // barge-in: reaches the engine before any transcription
                        if (v.connect()) {
                            v.sendLiteral(openai.audio_clear);
                            v.flushPreroll();
                        }
                    }
                } else {
                    if (held) v.last_voice = now;
                    v.sendAudio(pcm[0..n]);
                    if (now - v.last_voice >= v.cfg.hangover_ns or now - v.speech_start >= v.cfg.max_turn_ns) {
                        v.in_speech = false;
                        v.turns += 1;
                        v.sendLiteral(openai.audio_commit);
                    }
                }
            }
            // 2. transcripts (non-blocking poll)
            if (v.ws.open) {
                var fds = [_]std.c.pollfd{.{ .fd = v.ws.fd, .events = std.c.POLL.IN, .revents = 0 }};
                const ready = v.ws.hasBuffered() or std.c.poll(&fds, 1, if (n > 0) 0 else 20) > 0;
                if (ready) {
                    v.ws.pump() catch {
                        v.ws.close();
                        continue;
                    };
                    while (true) {
                        const f = (v.ws.next() catch {
                            v.ws.close();
                            break;
                        }) orelse break;
                        switch (openai.decodeRealtimeEvent(f.payload, &v.scratch)) {
                            .transcript_done => |t| {
                                const s = std.mem.trim(u8, t, " \t\r\n");
                                if (s.len > 0) v.rt.transcript(s);
                            },
                            .transcript_delta => |d| v.rt.emitPartial(d),
                            .failed => v.rt.emitWarning("voice: transcription failed"),
                            else => {},
                        }
                    }
                }
            } else if (n == 0) sync.sleepNs(20 * std.time.ns_per_ms);
        }
    }
};

fn rms(pcm: []const u8) u32 {
    const samples = std.mem.bytesAsSlice(i16, pcm[0 .. pcm.len & ~@as(usize, 1)]);
    if (samples.len == 0) return 0;
    var sum: u64 = 0;
    for (samples) |s| sum += @as(u64, @intCast(@as(i32, s) * @as(i32, s)));
    return @intFromFloat(@sqrt(@as(f64, @floatFromInt(sum / samples.len))));
}
