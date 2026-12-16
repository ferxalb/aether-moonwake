//! `opendive`: headless computer-use engine and its front ends in one small binary.
//!
//!   opendive run "<task>"        perform a task headlessly (exit 0 done, 1 failed, 2 stopped, 3 setup error)
//!   opendive chat [--voice]      interactive: type (or speak) tasks, corrections and local commands
//!   opendive do "<command>"      deterministic local command, no model (open, click, type, press, ...)
//!   opendive mcp                 MCP server over stdio
//!   opendive serve [--idle S]    local service: MCP over a Unix socket, exits when idle
//!   opendive call <tool> [json]  call a tool on the local service (starts it on demand)
//!   opendive key set|status|delete   manage the OpenAI API key in the macOS Keychain
//!   opendive doctor              permissions, key, display and capture/accessibility timings
//!   opendive bench [--runs N]    capture, differencing, encoding and AX snapshot latency
const std = @import("std");
const builtin = @import("builtin");
const dive = @import("dive");
const rtm = @import("runtime.zig");
const mac = @import("platform.zig");
const sync = @import("sync.zig");
const io = @import("stdio.zig");
const mcp = @import("mcp.zig");
const service = @import("service.zig");
const Voice = @import("voice.zig").Voice;

const usage =
    \\opendive {s} — headless desktop automation engine (Research Preview; Linux X11/XWayland, experimental macOS)
    \\
    \\usage: opendive <command> [options] [arguments]
    \\
    \\local commands (no model, no API key):
    \\  doctor                          check display, accessibility, capture and key; exit 0 when ready
    \\  capabilities                    print platform capabilities as JSON (session type, AT-SPI 2, XDamage, portals)
    \\  observe                         print the live desktop map with snapshot-bound refs (alias: desk map)
    \\  find "<query>"                  find controls, e.g. find 'button Open right of "Golf"' (alias: desk find)
    \\  desk "<command>"                desktop map, verified actions and procedures (try: opendive desk help)
    \\  do "<command>"                  one deterministic command: open, click, set, type, press, scroll (try: do help)
    \\  mcp [options]                   MCP server over stdio (tools: opendive_desk, opendive_local, opendive_task, ...)
    \\  serve [--idle SECONDS]          local service: MCP over a per-user Unix socket (mode 0600)
    \\  call <tool> ['<json>']          call a service tool, starting the service on demand
    \\  permissions                     report (Linux) or request (macOS) the access desktop control needs
    \\  bench [--runs N]                measure capture, differencing, encoding and accessibility latency
    \\  version | help
    \\
    \\model-assisted commands (simple intents and trusted procedures still run locally first):
    \\  run [options] "<task>"          perform a task headlessly (exit 0 done, 1 failed, 2 stopped, 3 setup error)
    \\  chat [options]                  interactive session on stdin (--voice: speech, macOS)
    \\  key status|set|delete           API key status (Linux: OPENAI_API_KEY only; macOS: also the Keychain)
    \\
    \\options:
    \\  --target-title TEXT  restrict accessibility tracking to windows whose title contains TEXT
    \\  --target-pid PID     restrict accessibility tracking to one process
    \\  --confirm MODE       dialog (default) | deny   (how consequential steps are confirmed)
    \\  --model NAME         model for escalation (default gpt-6.2-sol; env OPENDIVE_MODEL)
    \\  --effort LEVEL       reasoning effort: none|low|medium|high (default low)
    \\  --width PX           screenshot width in model space (default 1280)
    \\  --max-steps N        model turns per task (default 60)
    \\  --http               use HTTP streaming instead of the WebSocket session
    \\  --json               print events as JSON lines
    \\  --voice              (chat) speak instead of typing
    \\  --legacy-takeover    foreground input; any human input stops the agent
    \\  --no-takeover        do not stop on human input (not recommended)
    \\  --simulate           test mode: synthetic screen, nothing is clicked or typed
    \\
    \\environment: OPENAI_API_KEY (model escalation only), OPENDIVE_MODEL, OPENDIVE_CURSOR_OVERLAY (draw cursor),
    \\  OPENDIVE_RESPONSES_WS_URL, OPENDIVE_RESPONSES_URL, OPENDIVE_REALTIME_URL (endpoint overrides)
    \\
    \\Only escalated model requests leave the machine; see PRIVACY.md. Give MCP access only to trusted clients.
    \\
;

const Flags = struct {
    model: []const u8 = "gpt-6.2-sol",
    effort: ?[]const u8 = "low",
    width: u32 = 1280,
    http: bool = false,
    confirm: rtm.ConfirmMode = .dialog,
    max_steps: u32 = 60,
    voice: bool = false,
    json_out: bool = false,
    takeover: bool = true,
    background_first: bool = true,
    target_pid: i32 = 0,
    target_title: []const u8 = "",
    simulate: bool = false,
    idle_s: u64 = 300,
    runs: u32 = 20,
    positional: [8][]const u8 = undefined,
    n_pos: usize = 0,
};

pub fn main(init: std.process.Init) u8 {
    // Runtime memory is allocated once at start-up and lives until exit (no steady-state allocation), so the
    // process allocator is the C heap rather than a leak-checking debug allocator.
    const gpa = std.heap.c_allocator;
    const args = init.minimal.args.toSlice(init.arena.allocator()) catch return 3;
    if (args.len < 2) {
        io.print(2, usage, .{rtm.version});
        return 3;
    }
    const cmd = args[1];
    var f: Flags = .{};
    if (getenv("OPENDIVE_MODEL")) |m| f.model = m;
    var i: usize = 2;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        const next = if (i + 1 < args.len) args[i + 1] else "";
        if (eq(a, "--model")) {
            f.model = next;
            i += 1;
        } else if (eq(a, "--effort")) {
            f.effort = if (eq(next, "none")) null else next;
            i += 1;
        } else if (eq(a, "--width")) {
            f.width = std.fmt.parseInt(u32, next, 10) catch 1280;
            i += 1;
        } else if (eq(a, "--max-steps")) {
            f.max_steps = std.fmt.parseInt(u32, next, 10) catch 60;
            i += 1;
        } else if (eq(a, "--idle")) {
            f.idle_s = std.fmt.parseInt(u64, next, 10) catch 300;
            i += 1;
        } else if (eq(a, "--runs")) {
            f.runs = std.fmt.parseInt(u32, next, 10) catch 20;
            i += 1;
        } else if (eq(a, "--confirm")) {
            f.confirm = if (eq(next, "deny")) .deny else .dialog;
            i += 1;
        } else if (eq(a, "--target-title")) {
            f.target_title = next;
            i += 1;
        } else if (eq(a, "--target-pid")) {
            f.target_pid = std.fmt.parseInt(i32, next, 10) catch 0;
            i += 1;
        } else if (eq(a, "--legacy-takeover")) {
            f.background_first = false;
        } else if (eq(a, "--http")) f.http = true else if (eq(a, "--voice")) f.voice = true else if (eq(a, "--json")) f.json_out = true else if (eq(a, "--no-takeover")) f.takeover = false else if (eq(a, "--simulate")) f.simulate = true else if (eq(a, "-h") or eq(a, "--help")) {
            io.print(1, usage, .{rtm.version});
            return 0;
        } else if (f.n_pos < f.positional.len) {
            f.positional[f.n_pos] = a;
            f.n_pos += 1;
        }
    }

    if (eq(cmd, "key")) return keyCmd(&f);
    if (eq(cmd, "capabilities")) {
        var cb: [1024]u8 = undefined;
        io.print(1, "{s}\n", .{mac.formatCapabilitiesJson(&cb)});
        return 0;
    }
    if (eq(cmd, "doctor")) return doctor(gpa, &f);
    if (eq(cmd, "permissions")) {
        if (builtin.os.tag == .linux) {
            // Linux has no permission prompts: access follows the X11 display and the AT-SPI 2 session bus.
            const r = readiness();
            io.print(1, "accessibility (AT-SPI 2): {s}\nscreen capture and input (X11): {s}\n", .{ if (r.ax) "available" else r.ax_hint, if (r.screen) "available" else r.screen_hint });
            return if (r.ax and r.screen) 0 else 1;
        }
        // Registers this binary in System Settings (Accessibility, Screen Recording) with the system prompts.
        const ax = mac.Ax.requestTrust();
        const sc = mac.screenRecordingGranted() or mac.requestScreenRecording();
        io.print(1, "accessibility: {s}\nscreen recording: {s}\n", .{ if (ax) "granted" else "unavailable", if (sc) "granted" else "unavailable" });
        return if (ax and sc) 0 else 1;
    }
    if (eq(cmd, "bench")) return bench(gpa, &f);
    if (eq(cmd, "desk")) return service.deskCmd(gpa, f.positional[0..f.n_pos], init.minimal.args);
    if (eq(cmd, "observe")) {
        const sub = [_][]const u8{"map"};
        return service.deskCmd(gpa, &sub, init.minimal.args);
    }
    if (eq(cmd, "find")) {
        if (f.n_pos == 0) {
            io.print(2, "opendive find: missing query\n", .{});
            return 3;
        }
        var sub: [9][]const u8 = undefined;
        sub[0] = "find";
        for (f.positional[0..f.n_pos], 0..) |p, idx| sub[1 + idx] = p;
        return service.deskCmd(gpa, sub[0 .. 1 + f.n_pos], init.minimal.args);
    }
    if (eq(cmd, "call")) return service.callCmd(gpa, f.positional[0..f.n_pos], init.minimal.args);
    if (eq(cmd, "-h") or eq(cmd, "--help") or eq(cmd, "help")) {
        io.print(1, usage, .{rtm.version});
        return 0;
    }
    if (eq(cmd, "version") or eq(cmd, "--version")) {
        io.print(1, "opendive {s}\n", .{rtm.version});
        return 0;
    }

    var key_buf: [256]u8 = undefined;
    const key = loadKey(&key_buf);
    const sigset = blockSignals(); // before any runtime thread exists, so all of them inherit the mask
    const rt = rtm.Runtime.create(gpa, .{
        .model = f.model,
        .reasoning_effort = f.effort,
        .max_width = f.width,
        .api_key = key,
        .force_http = f.http,
        .confirm = f.confirm,
        .max_steps = f.max_steps,
        .takeover = f.takeover,
        .background_first = f.background_first,
        .target_pid = f.target_pid,
        .target_title = f.target_title,
        .simulate = f.simulate,
        .responses_ws_url = getenv("OPENDIVE_RESPONSES_WS_URL") orelse "wss://api.openai.com/v1/responses",
        .responses_http_url = getenv("OPENDIVE_RESPONSES_URL") orelse "https://api.openai.com/v1/responses",
        .realtime_url = getenv("OPENDIVE_REALTIME_URL") orelse "wss://api.openai.com/v1/realtime?intent=transcription",
        .environ = init.minimal.environ,
        .env_map = init.environ_map,
    }) catch |e| {
        io.print(2, "opendive: cannot start runtime: {s}\n", .{@errorName(e)});
        return 3;
    };
    defer rt.destroy();
    installSigint(rt, sigset);

    if (eq(cmd, "run")) {
        if (f.n_pos == 0) {
            io.print(2, "opendive run: missing task\n", .{});
            return 3;
        }
        const task = std.mem.join(init.arena.allocator(), " ", f.positional[0..f.n_pos]) catch return 3;
        rt.submit(task, .task);
        // stdin lines ("resume", "stop", corrections) reach the running task, as the pause message promises.
        _ = sync.spawn(stdinToRuntime, .{rt}) catch null;
        return printUntilFinished(rt, &f, false);
    }
    if (eq(cmd, "do")) {
        if (f.n_pos == 0) {
            io.print(2, "opendive do: missing command (try: opendive do help)\n", .{});
            return 3;
        }
        const c = std.mem.join(init.arena.allocator(), " ", f.positional[0..f.n_pos]) catch return 3;
        rt.submit(c, .local);
        return printUntilFinished(rt, &f, true);
    }
    if (eq(cmd, "chat")) return chat(gpa, rt, &f);
    if (eq(cmd, "mcp")) {
        mcp.serve(gpa, rt) catch return 1;
        return 0;
    }
    if (eq(cmd, "serve")) return service.serve(gpa, rt, f.idle_s);
    io.print(2, "opendive: unknown command '{s}'\n\n", .{cmd});
    io.print(2, usage, .{rtm.version});
    return 3;
}

fn eq(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

fn getenv(name: [*:0]const u8) ?[]const u8 {
    const v = std.c.getenv(name) orelse return null;
    const s = std.mem.span(v);
    return if (s.len == 0) null else s;
}

/// Key resolution: OPENAI_API_KEY overrides the Keychain item shared with the app.
pub fn loadKey(buf: []u8) ?[]const u8 {
    if (getenv("OPENAI_API_KEY")) |k| return k;
    return mac.keychainLoad("openai_api_key", buf);
}

// ------------------------------------------------------------------------------------------------ SIGINT

// SIGINT/SIGTERM are blocked in every thread and received by one thread with sigwait, so stopping runs in normal
// context (it may lock and queue). First signal: stop the task (generation bump first, then the agent). Second
// signal within a task: exit.
var sig_rt: ?*rtm.Runtime = null;
var sig_count: std.atomic.Value(u32) = .init(0);

fn blockSignals() std.c.sigset_t {
    var set: std.c.sigset_t = undefined;
    _ = std.c.sigemptyset(&set);
    _ = std.c.sigaddset(&set, std.c.SIG.INT);
    _ = std.c.sigaddset(&set, std.c.SIG.TERM);
    // An inherited SIG_IGN (background jobs of non-interactive shells) would discard the signal even while blocked.
    var dfl: std.c.Sigaction = .{ .handler = .{ .handler = std.c.SIG.DFL }, .mask = std.mem.zeroes(std.c.sigset_t), .flags = 0 };
    _ = std.c.sigaction(std.c.SIG.INT, &dfl, null);
    _ = std.c.sigaction(std.c.SIG.TERM, &dfl, null);
    var old: std.c.sigset_t = undefined;
    _ = std.c.pthread_sigmask(std.c.SIG.BLOCK, &set, &old);
    return set;
}

fn signalThread(set_in: std.c.sigset_t) void {
    var set = set_in;
    while (true) {
        var sig: c_int = 0;
        if (std.c.sigwait(&set, &sig) != 0) continue;
        if (sig == @intFromEnum(std.c.SIG.TERM) or sig_count.fetchAdd(1, .monotonic) >= 1) std.c._exit(130);
        if (sig_rt) |rt| rt.stop();
    }
}

fn installSigint(rt: *rtm.Runtime, set: std.c.sigset_t) void {
    sig_rt = rt;
    _ = sync.spawn(signalThread, .{set}) catch {};
}

// ------------------------------------------------------------------------------------------------ output

fn printEvent(ev: *const rtm.Event, f: *const Flags, t0: u64) void {
    const t = @as(f64, @floatFromInt(ev.t_ns -| t0)) / 1e9;
    if (f.json_out) {
        var buf: [3000]u8 = undefined;
        var w = dive.json.Writer.init(&buf);
        w.print("{{\"t\":{d:.3},\"kind\":\"{s}\",\"id\":{d},\"text\":", .{ t, @tagName(ev.kind), ev.id });
        w.str(ev.textSlice());
        w.raw("}\n");
        if (w.ok()) io.writeAll(1, w.slice());
        return;
    }
    switch (ev.kind) {
        .assistant_delta, .transcript_partial, .speech => return,
        .usage => io.print(2, "  [{d:7.2}s] {s}\n", .{ t, ev.textSlice() }),
        .assistant, .local_result => io.print(1, "[{d:7.2}s] {s}\n", .{ t, ev.textSlice() }),
        .finished => if (ev.id != @intFromEnum(dive.agent.Outcome.done)) io.print(1, "[{d:7.2}s] {s}\n", .{ t, ev.textSlice() }),
        .confirm_request => io.print(2, "[{d:7.2}s] CONFIRM? {s}\n", .{ t, ev.textSlice() }),
        else => io.print(2, "[{d:7.2}s] {s}: {s}\n", .{ t, @tagName(ev.kind), ev.textSlice() }),
    }
}

fn printUntilFinished(rt: *rtm.Runtime, f: *const Flags, local: bool) u8 {
    const t0 = sync.now();
    var ev: rtm.Event = undefined;
    while (rt.nextEvent(std.math.maxInt(u64), &ev)) {
        printEvent(&ev, f, t0);
        if (local and ev.kind == .local_result) {
            return if (ev.id != 0) 1 else 0; // the runtime reports the operation status in the event id
        }
        if (ev.kind == .finished) {
            if (!f.json_out) printStats(rt);
            return switch (@as(dive.agent.Outcome, @enumFromInt(ev.id))) {
                .done => 0,
                .failed => 1,
                .stopped => 2,
                .none => 1,
            };
        }
    }
    return 1;
}

fn stdinToRuntime(rt: *rtm.Runtime) void {
    var line_buf: [4096]u8 = undefined;
    var reader = io.LineReader.init(0, &line_buf);
    while (reader.next()) |line| {
        const t = std.mem.trim(u8, line, " \t");
        if (t.len == 0) continue;
        sig_count.store(0, .monotonic);
        rt.submit(t, .auto);
    }
}

fn printStats(rt: *rtm.Runtime) void {
    var b: [1024]u8 = undefined;
    io.print(2, "stats: {s}\n", .{@import("rpc.zig").statusText(rt, &b)});
}

fn chat(gpa: std.mem.Allocator, rt: *rtm.Runtime, f: *const Flags) u8 {
    io.print(2, "opendive chat — type a task, a correction while it runs, or a local command (help). Ctrl-D exits.\n", .{});
    var voice: ?*Voice = null;
    if (f.voice) {
        voice = Voice.create(rt, .{}) catch null;
        if (voice) |v| v.start() catch {
            io.print(2, "voice: microphone unavailable\n", .{});
            voice = null;
        };
        if (voice != null) io.print(2, "voice: listening (speak a task; say \"stop\" to stop)\n", .{});
    }
    defer if (voice) |v| v.stop();
    // Printer thread: events stream while stdin blocks.
    const printer = sync.spawn(struct {
        fn run(r: *rtm.Runtime, fl: *const Flags) void {
            const t0 = sync.now();
            var ev: rtm.Event = undefined;
            while (r.nextEvent(std.math.maxInt(u64), &ev)) printEvent(&ev, fl, t0);
        }
    }.run, .{ rt, f }) catch return 3;
    _ = printer;
    var line_buf: [4096]u8 = undefined;
    var reader = io.LineReader.init(0, &line_buf);
    while (reader.next()) |line| {
        const t = std.mem.trim(u8, line, " \t");
        if (t.len == 0) continue;
        sig_count.store(0, .monotonic);
        rt.submit(t, .auto);
    }
    _ = gpa;
    return 0;
}

// ------------------------------------------------------------------------------------------------ key

fn keyCmd(f: *const Flags) u8 {
    const sub = if (f.n_pos > 0) f.positional[0] else "status";
    if (builtin.os.tag == .linux and (eq(sub, "set") or eq(sub, "delete"))) {
        // No key store is used on Linux: the key is never written to disk by OpenDive.
        io.print(2, "On Linux the key is read only from the OPENAI_API_KEY environment variable; nothing is stored.\n", .{});
        return if (eq(sub, "delete")) 0 else 3;
    }
    if (eq(sub, "set")) {
        io.print(2, "Paste the OpenAI API key and press Enter (input is read from stdin, not stored in shell history):\n", .{});
        var buf: [512]u8 = undefined;
        var r = io.LineReader.init(0, &buf);
        const line = r.next() orelse return 3;
        const k = std.mem.trim(u8, line, " \t\r\n");
        if (k.len < 20) {
            io.print(2, "That does not look like an API key.\n", .{});
            return 3;
        }
        if (!mac.keychainSave("openai_api_key", k)) {
            io.print(2, "Keychain write failed.\n", .{});
            return 1;
        }
        io.print(2, "Saved to the Keychain (shared with the OpenDive app).\n", .{});
        return 0;
    }
    if (eq(sub, "delete")) {
        _ = mac.keychainDelete("openai_api_key");
        io.print(2, "Deleted.\n", .{});
        return 0;
    }
    var buf: [256]u8 = undefined;
    if (getenv("OPENAI_API_KEY") != null) {
        io.print(1, "key: from OPENAI_API_KEY\n", .{});
    } else if (mac.keychainLoad("openai_api_key", &buf) != null) {
        io.print(1, "key: in Keychain\n", .{});
    } else {
        io.print(1, "key: not configured ({s}; optional, local commands need no key)\n", .{if (builtin.os.tag == .linux) "set OPENAI_API_KEY" else "opendive key set, or OPENAI_API_KEY"});
        return 1;
    }
    return 0;
}

// ------------------------------------------------------------------------------------------------ doctor / bench

/// Platform readiness for local (model-free) desktop work. On Linux the answers come from the capability probe
/// (an X11/XWayland display for capture and input, the AT-SPI 2 bus for accessibility); on macOS from the
/// Accessibility and Screen Recording permissions.
const Readiness = struct { ax: bool, screen: bool, ax_hint: []const u8, screen_hint: []const u8 };

fn readiness() Readiness {
    if (builtin.os.tag == .linux) {
        const c = mac.impl.probeCapabilities();
        return .{
            .ax = c.atspi_bus != 0,
            .screen = c.x11_available != 0,
            .ax_hint = "AT-SPI 2 bus not reachable: install at-spi2-core and run inside a D-Bus desktop session",
            .screen_hint = if (c.session_type == 3) "native Wayland without XWayland is not supported for capture or input" else "no X11 display: set DISPLAY (X11 or XWayland session)",
        };
    }
    return .{
        .ax = mac.Ax.trusted(),
        .screen = mac.screenRecordingGranted(),
        .ax_hint = "grant Accessibility (opendive permissions)",
        .screen_hint = "grant Screen Recording (opendive permissions)",
    };
}

fn doctor(gpa: std.mem.Allocator, f: *const Flags) u8 {
    const r = readiness();
    var kb: [256]u8 = undefined;
    const key = loadKey(&kb) != null;
    io.print(1, "opendive {s} ({s}-{s}, {s})\n", .{ rtm.version, @tagName(builtin.cpu.arch), @tagName(builtin.os.tag), @tagName(builtin.mode) });
    var cap_buf: [1024]u8 = undefined;
    io.print(1, "  capabilities:      {s}\n", .{mac.formatCapabilitiesJson(&cap_buf)});
    if (r.ax) io.print(1, "  accessibility:     ok\n", .{}) else io.print(1, "  accessibility:     NOT available ({s})\n", .{r.ax_hint});
    if (r.screen) io.print(1, "  screen capture:    ok\n", .{}) else io.print(1, "  screen capture:    NOT available ({s})\n", .{r.screen_hint});
    io.print(1, "  api key:           {s}\n", .{if (key) "configured (model escalation enabled)" else "not configured (optional: local commands, desk, observe, find and MCP local tools work without it)"});
    if (!r.screen) {
        io.print(1, "result: NOT READY for desktop control\n", .{});
        return 1;
    }
    const d = mac.Display.main(f.width);
    io.print(1, "  model space:       {d}x{d}\n", .{ d.model_w, d.model_h });
    var cap = mac.Capturer.init(gpa, d) catch {
        io.print(1, "  capture:           FAILED to initialise\nresult: NOT READY\n", .{});
        return 1;
    };
    const t0 = sync.now();
    cap.capture() catch {
        io.print(1, "  capture:           FAILED\nresult: NOT READY\n", .{});
        return 1;
    };
    const t1 = sync.now();
    const jbuf = gpa.alloc(u8, 4 * 1024 * 1024) catch return 1;
    const j = cap.encode(.jpeg, 0.8, jbuf);
    const t2 = sync.now();
    io.print(1, "  capture+scale:     {d:.1} ms (first frame, includes setup)\n", .{@as(f64, @floatFromInt(t1 - t0)) / 1e6});
    io.print(1, "  encode ({s}): {d:.1} ms, {d} KB\n", .{ mac.Capturer.default_mime, @as(f64, @floatFromInt(t2 - t1)) / 1e6, if (j) |x| x.len / 1024 else 0 });
    if (r.ax) {
        var a = mac.Ax.init(gpa, 1024) catch return 1;
        const t3 = sync.now();
        a.snapshot(400 * std.time.ns_per_ms) catch {};
        const t4 = sync.now();
        io.print(1, "  ax snapshot:       {d:.1} ms, {d} elements ({s}){s}\n", .{ @as(f64, @floatFromInt(t4 - t3)) / 1e6, a.n, a.appName(), if (a.timed_out) " [budget hit]" else "" });
    }
    var tap: mac.Tap = .{ .on_input = struct {
        fn cb(_: ?*anyopaque, _: mac.TapEvent) void {}
    }.cb, .ctx = null };
    tap.start();
    io.print(1, "  takeover tap:      {s}\n", .{if (tap.usingTap()) "active" else "unavailable (human takeover detection degraded)"});
    const ready = r.ax and r.screen;
    io.print(1, "result: {s}\n", .{if (ready) "ready for local desktop control" else "NOT READY (see above)"});
    return if (ready) 0 else 1;
}

fn bench(gpa: std.mem.Allocator, f: *const Flags) u8 {
    const d = mac.Display.main(f.width);
    var cap = mac.Capturer.init(gpa, d) catch return 1;
    const jbuf = gpa.alloc(u8, 4 * 1024 * 1024) catch return 1;
    const tiles = ((d.model_w + 15) / 16) * ((d.model_h + 15) / 16);
    const dirty = gpa.alloc(u8, tiles) catch return 1;
    const n = @max(f.runs, 3);
    var cap_ns = gpa.alloc(u64, n) catch return 1;
    var diff_ns = gpa.alloc(u64, n) catch return 1;
    var enc_ns = gpa.alloc(u64, n) catch return 1;
    var ax_ns = gpa.alloc(u64, n) catch return 1;
    var bytes: u64 = 0;
    cap.capture() catch return 1; // warm-up
    var a = mac.Ax.init(gpa, 1024) catch return 1;
    const ax_ok = mac.Ax.trusted();
    var ax_elems: usize = 0;
    for (0..n) |k| {
        const t0 = sync.now();
        cap.capture() catch return 1;
        const t1 = sync.now();
        _ = dive.framediff.diffTiles(cap.previous(), cap.current(), d.model_w, d.model_h, cap.stride, 16, dirty);
        const t2 = sync.now();
        const j = cap.encode(.jpeg, 0.8, jbuf);
        const t3 = sync.now();
        bytes += if (j) |x| x.len else 0;
        cap_ns[k] = t1 - t0;
        diff_ns[k] = t2 - t1;
        enc_ns[k] = t3 - t2;
        if (ax_ok) {
            const t4 = sync.now();
            a.snapshot(400 * std.time.ns_per_ms) catch {};
            ax_ns[k] = sync.now() - t4;
            ax_elems = a.n;
        } else ax_ns[k] = 0;
    }
    io.print(1, "opendive bench — {d} runs, model space {d}x{d}, {s}\n", .{ n, d.model_w, d.model_h, @tagName(@import("builtin").mode) });
    report("capture+scale", cap_ns);
    report("tile diff (SIMD)", diff_ns);
    report(mac.Capturer.default_mime, enc_ns);
    if (ax_ok) report("ax snapshot", ax_ns);
    if (builtin.os.tag == .macos) {
        // Window-server list: what the macOS window monitor pays per poll.
        var wl_ns = gpa.alloc(u64, n) catch return 1;
        var wins: usize = 0;
        for (0..n) |k| {
            const t0 = sync.now();
            wins = mac.impl.windowCount();
            wl_ns[k] = sync.now() - t0;
        }
        report("window list", wl_ns);
        io.print(1, "  application windows listed: {d}\n", .{wins});
    }
    io.print(1, "  mean encoded size ({s}): {d} KB; ax elements: {d}\n", .{ mac.Capturer.default_mime, bytes / n / 1024, ax_elems });
    return 0;
}

fn report(name: []const u8, xs: []u64) void {
    std.mem.sort(u64, xs, {}, std.sort.asc(u64));
    const p = struct {
        fn at(v: []const u64, q: f64) f64 {
            const idx: usize = @min(v.len - 1, @as(usize, @intFromFloat(@ceil(q * @as(f64, @floatFromInt(v.len))))) -| 1);
            return @as(f64, @floatFromInt(v[idx])) / 1e6;
        }
    };
    io.print(1, "  {s:<18} p50 {d:7.2} ms  p95 {d:7.2} ms  max {d:7.2} ms\n", .{ name, p.at(xs, 0.5), p.at(xs, 0.95), @as(f64, @floatFromInt(xs[xs.len - 1])) / 1e6 });
}

test {
    // Platform adapter tests (pure helpers such as the launch allowlist and text mapping) run with the runtime tests.
    if (@import("builtin").os.tag == .linux) _ = @import("linux.zig");
    if (@import("builtin").os.tag == .macos) _ = @import("mac.zig");
    _ = rtm;
}
