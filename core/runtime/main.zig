//! `moonwake`: headless computer-use engine and its front ends in one small binary.
//!
//!   moonwake run "<task>"        perform a task headlessly (exit 0 done, 1 failed, 2 stopped, 3 setup error)
//!   moonwake chat [--voice]      interactive: type (or speak) tasks, corrections and local commands
//!   moonwake do "<command>"      deterministic local command, no model (open, click, type, press, ...)
//!   moonwake mcp                 MCP server over stdio
//!   moonwake serve [--idle S]    local service: MCP over a Unix socket, exits when idle
//!   moonwake call <tool> [json]  call a tool on the local service (starts it on demand)
//!   moonwake key set|status|delete   manage the OpenAI API key in the macOS Keychain
//!   moonwake doctor              permissions, key, display and capture/accessibility timings
//!   moonwake bench [--runs N]    capture, differencing, encoding and AX snapshot latency
const std = @import("std");
const builtin = @import("builtin");
const moonwake = @import("moonwake");
const rtm = @import("runtime.zig");
const mac = @import("platform.zig");
const sync = @import("sync.zig");
const signals = @import("main_signal.zig");
const pump_mod = @import("main_pump.zig");
const io = @import("stdio.zig");
const mcp = @import("mcp.zig");
const service = @import("service.zig");
const diag = @import("diag.zig");
const identity = @import("mac_identity.zig");
const permissions = @import("mac_permissions.zig");
const Voice = @import("voice.zig").Voice;

const usage =
    \\AETHER Moonwake {s} — headless desktop automation engine (Research Preview; Linux X11/XWayland, experimental macOS)
    \\
    \\usage: moonwake <command> [options] [arguments]
    \\
    \\local commands (no model, no API key):
    \\  doctor                          check display, accessibility, capture and key; exit 0 when ready
    \\  capabilities                    print platform capabilities as JSON (session type, AT-SPI 2, XDamage, portals)
    \\  observe                         print the live desktop map with snapshot-bound refs (alias: desk map)
    \\  find "<query>"                  find controls, e.g. find 'button Open right of "Golf"' (alias: desk find)
    \\  desk "<command>"                desktop map, verified actions and procedures (try: moonwake desk help)
    \\  do "<command>"                  one deterministic command: open, click, set, type, press, scroll (try: do help)
    \\  mcp [options]                   MCP server over stdio (tools: moonwake_desk, moonwake_local, moonwake_task, ...)
    \\  serve [--idle SECONDS]          local service: MCP over a per-user Unix socket (mode 0600)
    \\  call <tool> ['<json>']          call a service tool, starting the service on demand
    \\  permissions [status]            report (Linux) or request and wait for (macOS) the access desktop control needs
    \\  bench [--runs N]                measure capture, differencing, encoding and accessibility latency
    \\  version | help
    \\
    \\model-assisted commands (simple intents and trusted procedures still run locally first):
    \\  run [options] "<task>"          perform a task headlessly (exit 0 done, 1 failed, 2 stopped, 3 setup error)
    \\  chat [options]                  interactive session on stdin (--voice: speech, macOS)
    \\  app                             launch the macOS floating voice assistant & quick settings
    \\  key status|set|delete           API key status (Linux: OPENAI_API_KEY only; macOS: also the Keychain)
    \\
    \\options:
    \\  --target-title TEXT  restrict accessibility tracking to windows whose title contains TEXT
    \\  --target-pid PID     restrict accessibility tracking to one process
    \\  --confirm MODE       auto (default: ask only before severe actions) | ask (every
    \\                       consequential step) | deny (refuse what ask would confirm)
    \\  --model NAME         model for escalation (default gpt-6.2-sol; env MOONWAKE_MODEL)
    \\  --effort LEVEL       reasoning effort: none|low|medium|high|xhigh|max (default low)
    \\  --width PX           screenshot width in model space (default 1280)
    \\  --max-steps N        model turns per task (default 60)
    \\  --context-window N   model context window in tokens (default: assumed 128000, stated in each task)
    \\  --max-input N        independent input cap in tokens (default none)
    \\  --max-output N       model output cap in tokens (default none)
    \\  --http               use HTTP streaming instead of the WebSocket session
    \\  --json               print events as JSON lines
    \\  --voice              (chat) speak instead of typing
    \\  --legacy-takeover    foreground input; any human input stops the agent
    \\  --no-takeover        do not stop on human input (not recommended)
    \\  --simulate           test mode: synthetic screen, nothing is clicked or typed
    \\
    \\environment: OPENAI_API_KEY (model escalation only), MOONWAKE_MODEL, MOONWAKE_CURSOR_OVERLAY=0 (hide cursor),
    \\  MOONWAKE_RESPONSES_WS_URL, MOONWAKE_RESPONSES_URL, MOONWAKE_REALTIME_URL (endpoint overrides)
    \\
    \\Only escalated model requests leave the machine; see PRIVACY.md. Give MCP access only to trusted clients.
    \\
;

const Flags = struct {
    model: []const u8 = "",
    effort: ?[]const u8 = "",
    width: u32 = 1280,
    http: bool = false,
    confirm: rtm.ConfirmMode = .dialog,
    approval: rtm.ApprovalPolicy = .auto,
    max_steps: u32 = 60,
    context_window: u32 = 0,
    max_input: u32 = 0,
    max_output: u32 = 0,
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
    signals.ignoreSigpipe();
    const gpa = std.heap.c_allocator;
    const args = init.minimal.args.toSlice(init.arena.allocator()) catch return 3;
    if (args.len < 2) {
        if (builtin.os.tag == .macos and args.len == 1 and identity.bundleOf(args[0]) != null and std.c.isatty(0) == 0) return @import("mac_menu.zig").run();
        io.print(2, usage, .{rtm.version});
        return 3;
    }
    const cmd = args[1];
    // Inside the bundle the app runs in this process (no re-exec); the only option picks a fixture preferences domain.
    if (builtin.os.tag == .macos and eq(cmd, "app") and identity.bundleOf(args[0]) != null) return @import("mac_menu.zig").runWithArgs(args[2..]);
    // macOS: run as our own responsible process so permissions belong to AETHER Moonwake, not to the launching app.
    const info = eq(cmd, "version") or eq(cmd, "--version") or eq(cmd, "help") or eq(cmd, "-h") or eq(cmd, "--help");
    if (builtin.os.tag == .macos and !info) {
        if (identity.becomeResponsible(gpa, init.minimal.args.vector)) |rc| return rc;
    }
    var f: Flags = .{};
    if (getenv("MOONWAKE_MODEL")) |m| f.model = m;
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
        } else if (eq(a, "--context-window")) {
            f.context_window = std.fmt.parseInt(u32, next, 10) catch 0;
            i += 1;
        } else if (eq(a, "--max-input")) {
            f.max_input = std.fmt.parseInt(u32, next, 10) catch 0;
            i += 1;
        } else if (eq(a, "--max-output")) {
            f.max_output = std.fmt.parseInt(u32, next, 10) catch 0;
            i += 1;
        } else if (eq(a, "--idle")) {
            f.idle_s = std.fmt.parseInt(u64, next, 10) catch 300;
            i += 1;
        } else if (eq(a, "--runs")) {
            f.runs = std.fmt.parseInt(u32, next, 10) catch 20;
            i += 1;
        } else if (eq(a, "--confirm")) {
            f.confirm = if (eq(next, "deny")) .deny else .dialog;
            f.approval = if (eq(next, "deny") or eq(next, "ask") or eq(next, "dialog")) .ask else .auto;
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
    if (eq(cmd, "app")) return if (builtin.os.tag == .macos) @import("mac_menu.zig").run() else 3;
    if (eq(cmd, "capabilities")) {
        var cb: [1024]u8 = undefined;
        io.print(1, "{s}\n", .{mac.formatCapabilitiesJson(&cb)});
        return 0;
    }
    if (eq(cmd, "doctor")) {
        var kb: [256]u8 = undefined;
        return diag.doctor(gpa, f.width, loadKey(&kb) != null);
    }
    if (eq(cmd, "permissions")) {
        if (builtin.os.tag == .linux) {
            // Linux has no permission prompts: access follows the X11 display and the AT-SPI 2 session bus.
            const r = diag.readiness();
            io.print(1, "accessibility (AT-SPI 2): {s}\nscreen capture and input (X11): {s}\n", .{ if (r.ax) "available" else r.ax_hint, if (r.screen) "available" else r.screen_hint });
            return if (r.ax and r.screen) 0 else 1;
        }
        if (f.n_pos > 0 and eq(f.positional[0], "status")) return permissions.status();
        return permissions.request(std.c.isatty(1) != 0);
    }
    if (eq(cmd, "bench")) return diag.bench(gpa, f.width, f.runs);
    if (eq(cmd, "desk")) return service.deskCmd(gpa, f.positional[0..f.n_pos], init.minimal.args);
    if (eq(cmd, "observe")) {
        const sub = [_][]const u8{"map"};
        return service.deskCmd(gpa, &sub, init.minimal.args);
    }
    if (eq(cmd, "find")) {
        if (f.n_pos == 0) {
            io.print(2, "moonwake find: missing query\n", .{});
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
        io.print(1, "moonwake {s}\n", .{rtm.version});
        return 0;
    }

    @import("model_preferences.zig").apply(&f);
    var key_buf: [256]u8 = undefined;
    defer std.crypto.secureZero(u8, &key_buf);
    const key = loadKey(&key_buf);
    const sigset = signals.blockSignals(); // before any runtime thread exists, so all of them inherit the mask
    const rt = rtm.Runtime.create(gpa, .{
        .model = f.model,
        .reasoning_effort = f.effort,
        .max_width = f.width,
        .api_key = key,
        .force_http = f.http,
        .confirm = f.confirm,
        .approval = f.approval,
        .max_steps = f.max_steps,
        .context_window = f.context_window,
        .max_input_tokens = f.max_input,
        .max_output_tokens = f.max_output,
        .takeover = f.takeover,
        .background_first = f.background_first,
        .target_pid = f.target_pid,
        .target_title = f.target_title,
        .simulate = f.simulate,
        .responses_ws_url = getenv("MOONWAKE_RESPONSES_WS_URL") orelse "wss://api.openai.com/v1/responses",
        .responses_http_url = getenv("MOONWAKE_RESPONSES_URL") orelse "https://api.openai.com/v1/responses",
        .realtime_url = getenv("MOONWAKE_REALTIME_URL") orelse "wss://api.openai.com/v1/realtime?intent=transcription",
        .environ = init.minimal.environ,
        .env_map = init.environ_map,
    }) catch |e| {
        signals.unblockSignals(sigset);
        io.print(2, "moonwake: cannot start runtime: {s}\n", .{@errorName(e)});
        return 3;
    };
    defer {
        signals.clear();
        rt.destroy();
    }
    signals.install(rt, sigset);

    if (eq(cmd, "run")) {
        if (f.n_pos == 0) {
            io.print(2, "moonwake run: missing task\n", .{});
            return 3;
        }
        const task = std.mem.join(init.arena.allocator(), " ", f.positional[0..f.n_pos]) catch return 3;
        rt.submit(task, .task);
        // stdin lines ("resume", "stop", corrections) reach the running task, as the pause message promises.
        var pump: pump_mod.Pump = .{};
        defer pump.join(); // before the runtime is destroyed: the reader holds it
        pump.startStdin(rt, submitLine);
        return printUntilFinished(rt, &f, false);
    }
    if (eq(cmd, "do")) {
        if (f.n_pos == 0) {
            io.print(2, "moonwake do: missing command (try: moonwake do help)\n", .{});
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
    io.print(2, "moonwake: unknown command '{s}'\n\n", .{cmd});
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

// ------------------------------------------------------------------------------------------------ output

fn printEvent(ev: *const rtm.Event, f: *const Flags, t0: u64) void {
    const t = @as(f64, @floatFromInt(ev.t_ns -| t0)) / 1e9;
    if (f.json_out) {
        var buf: [8192]u8 = undefined;
        var w = moonwake.json.Writer.init(&buf);
        w.print("{{\"t\":{d:.3},\"kind\":\"{s}\",\"id\":{d},\"text\":", .{ t, @tagName(ev.kind), ev.id });
        w.str(ev.textSlice());
        w.raw("}\n");
        if (w.ok()) io.writeAll(1, w.slice());
        return;
    }
    switch (ev.kind) {
        .assistant_delta, .transcript_partial, .speech, .admitted => return,
        .usage => io.print(2, "  [{d:7.2}s] {s}\n", .{ t, ev.textSlice() }),
        .assistant, .local_result => io.print(1, "[{d:7.2}s] {s}\n", .{ t, ev.textSlice() }),
        .finished => if (ev.id != @backingInt(moonwake.agent.Outcome.done)) io.print(1, "[{d:7.2}s] {s}\n", .{ t, ev.textSlice() }),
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
            return switch (@as(moonwake.agent.Outcome, @fromBackingInt(@intCast(ev.id)))) {
                .done => 0,
                .failed => 1,
                .stopped => 2,
                .none => 1,
            };
        }
    }
    return 1;
}

fn submitLine(rt: *rtm.Runtime, line: []const u8) void {
    signals.count.store(0, .monotonic);
    rt.submit(line, .auto);
}

fn printStats(rt: *rtm.Runtime) void {
    var b: [1536]u8 = undefined;
    io.print(2, "stats: {s}\n", .{@import("rpc.zig").statusText(rt, &b)});
}

fn chat(gpa: std.mem.Allocator, rt: *rtm.Runtime, f: *const Flags) u8 {
    io.print(2, "moonwake chat — type a task, a correction while it runs, or a local command (help). Ctrl-D exits.\n", .{});
    var voice: ?*Voice = null;
    if (f.voice) {
        voice = Voice.create(rt, .{}) catch null;
        if (voice) |v| v.start() catch {
            v.destroy();
            io.print(2, "voice: microphone unavailable\n", .{});
            voice = null;
        };
        if (voice != null) io.print(2, "voice: listening (speak a task; say \"stop\" to stop)\n", .{});
    }
    defer if (voice) |v| v.destroy();
    // Printer thread: events stream while stdin blocks. Joined before return, so the caller may destroy the runtime.
    var pump: pump_mod.Pump = .{};
    pump.startPrinter(rt, f, printEvent) catch return 3;
    defer pump.join();
    var line_buf: [4096]u8 = undefined;
    var reader = io.LineReader.init(0, &line_buf);
    reader.stop = &signals.stop_flag;
    while (reader.next()) |line| {
        if (signals.stop_flag.load(.acquire)) break;
        const t = std.mem.trim(u8, line, " \t");
        if (t.len == 0) continue;
        signals.count.store(0, .monotonic);
        rt.submit(t, .auto);
    }
    _ = gpa;
    return 0;
}

// ------------------------------------------------------------------------------------------------ key

fn keyCmd(f: *const Flags) u8 {
    const sub = if (f.n_pos > 0) f.positional[0] else "status";
    if (builtin.os.tag == .linux and (eq(sub, "set") or eq(sub, "delete"))) {
        // No key store is used on Linux: the key is never written to disk by AETHER Moonwake.
        io.print(2, "On Linux the key is read only from the OPENAI_API_KEY environment variable; nothing is stored.\n", .{});
        return if (eq(sub, "delete")) 0 else 3;
    }
    if (eq(sub, "set")) {
        io.print(2, "Paste the OpenAI API key and press Enter (read from stdin, not shell history):\n", .{});
        var buf: [512]u8 = undefined;
        defer std.crypto.secureZero(u8, &buf);
        var r = io.LineReader.init(0, &buf);
        const k = std.mem.trim(u8, r.next() orelse return 3, " \t\r\n");
        if (k.len < 20) {
            io.print(2, "That does not look like an API key.\n", .{});
            return 3;
        }
        if (!mac.keychainSave("openai_api_key", k)) {
            io.print(2, "Keychain write failed.\n", .{});
            return 1;
        }
        io.print(2, "Saved to Keychain (shared with Moonwake.app).\n", .{});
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
        io.print(1, "key: not configured ({s}; optional, local commands need no key)\n", .{if (builtin.os.tag == .linux) "set OPENAI_API_KEY" else "moonwake key set, or OPENAI_API_KEY"});
        return 1;
    }
    return 0;
}

test {
    if (@import("builtin").os.tag == .linux) _ = @import("linux.zig");
    if (@import("builtin").os.tag == .macos) _ = .{ @import("mac.zig"), @import("mac_float_place.zig"), @import("mac_float_history.zig"), @import("mac_hotkey.zig"), @import("mac_hud_test.zig"), @import("mac_session_events.zig") };
    _ = .{ rtm, identity, permissions, diag, @import("net_tunnel.zig"), @import("press_seq.zig"), @import("model_preferences.zig"), @import("app_launch.zig"), @import("mac_hud_model.zig"), @import("mac_hud_strings.zig"), @import("mac_hud_activity.zig"), @import("mac_hud_layout.zig"), @import("mac_hud_wave.zig"), @import("mac_hud_moon.zig"), @import("lifecycle_regression_test.zig"), @import("voice_slot.zig"), @import("lifecycle_race_test.zig"), @import("lifecycle_confirm_test.zig"), @import("lifecycle_admission_test.zig"), @import("lifecycle_linearize_test.zig"), @import("lifecycle_local_only_test.zig"), @import("app_settings.zig"), @import("mac_app_strings.zig"), @import("prefs_domain.zig"), @import("mac_login_item.zig"), @import("mac_permission_status.zig"), @import("mac_audio_devices.zig") };
}
