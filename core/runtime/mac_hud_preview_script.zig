//! Scripted interaction for the Debug preview (`MOONWAKE_HUD_SCRIPT=step,step,...`). Steps drive the real controls
//! (`performClick:`) and real key events (`NSWindow sendEvent:`), then assert the shown mode, so keyboard, mouse,
//! cancellation and rapid-transition behaviour is exercised without a person. Prints one PASS or FAIL line per
//! assertion and exits non-zero on the first failure. Steps: click:<control>  key:return|esc|tab  type:<text>
//! expect:<mode>  field:<text>  wait:<ticks>  hide  show  repeat:<n>:<control>  (controls as in `previewControl`).
const std = @import("std");
const objc = @import("mac_objc.zig");
const hud = @import("mac_float_hud.zig");

const Id = objc.Id;

extern "c" fn exit(code: c_int) noreturn;

var steps: []const u8 = "";
var pos: usize = 0;
var wait_left: u32 = 0;
var failed: bool = false;

pub fn load() bool {
    const s = std.c.getenv("MOONWAKE_HUD_SCRIPT") orelse return false;
    steps = std.mem.span(s);
    return true;
}

fn say(ok: bool, what: []const u8, detail: []const u8) void {
    std.debug.print("{s} {s} {s}\n", .{ if (ok) "PASS" else "FAIL", what, detail });
    if (!ok) failed = true;
}

fn sendKey(chars: [*:0]const u8, code: u16) void {
    const win = hud.previewWindow_();
    objc.invoke(win, "makeKeyWindow");
    const Make = *const fn (Id, Id, usize, @import("cf.zig").CGPoint, usize, f64, isize, Id, Id, Id, u8, u16) callconv(.c) Id;
    const make: Make = @ptrCast(&objc.objc_msgSend);
    const ev = make(objc.cls("NSEvent"), objc.sel("keyEventWithType:location:modifierFlags:timestamp:windowNumber:context:characters:charactersIgnoringModifiers:isARepeat:keyCode:"), 10, .{ .x = 0, .y = 0 }, 0, 0, hud.previewWindowNumber(), null, objc.str(chars), objc.str(chars), 0, code) orelse return;
    objc.set(win, "sendEvent:", ev);
}

fn run(step: []const u8) void {
    var it = std.mem.splitScalar(u8, step, ':');
    const verb = it.next() orelse return;
    const arg = it.rest();
    const eq = std.mem.eql;
    if (eq(u8, verb, "click")) {
        const c = hud.previewControl(arg);
        if (c == null) return say(false, step, "no such control");
        objc.set(c, "performClick:", null);
    } else if (eq(u8, verb, "repeat")) {
        var p = std.mem.splitScalar(u8, arg, ':');
        const n = std.fmt.parseInt(u32, p.next() orelse "0", 10) catch 0;
        const c = hud.previewControl(p.rest());
        for (0..n) |_| objc.set(c, "performClick:", null);
    } else if (eq(u8, verb, "key")) {
        if (eq(u8, arg, "return")) sendKey("\r", 36) else if (eq(u8, arg, "esc")) sendKey("\x1b", 53) else if (eq(u8, arg, "tab")) sendKey("\t", 48);
    } else if (eq(u8, verb, "type")) {
        const f = hud.previewControl("field");
        objc.invoke(hud.previewWindow_(), "makeKeyWindow");
        objc.set(hud.previewWindow_(), "makeFirstResponder:", f);
        objc.set(f, "setStringValue:", objc.strSlice(arg));
    } else if (eq(u8, verb, "expect")) {
        say(eq(u8, hud.previewMode(), arg), step, hud.previewMode());
    } else if (eq(u8, verb, "field")) {
        var b: [256]u8 = undefined;
        const got = hud.previewFieldText(&b);
        say(eq(u8, got, arg), step, got);
    } else if (eq(u8, verb, "wait")) {
        wait_left = std.fmt.parseInt(u32, arg, 10) catch 1;
    } else if (eq(u8, verb, "hide")) {
        hud.hide();
    } else if (eq(u8, verb, "show")) {
        hud.show(.prompt, true);
    } else {
        say(false, step, "unknown step");
    }
}

/// Advances the script by one step per tick. Exits when the script ends.
pub fn tick() void {
    if (steps.len == 0) return;
    if (wait_left > 0) {
        wait_left -= 1;
        return;
    }
    if (pos >= steps.len) {
        std.debug.print("{s}\n", .{if (failed) "SCRIPT FAILED" else "SCRIPT PASSED"});
        exit(if (failed) 1 else 0);
    }
    const rest = steps[pos..];
    const end = std.mem.indexOfScalar(u8, rest, ',') orelse rest.len;
    run(rest[0..end]);
    pos += @min(rest.len, end + 1);
    if (pos >= steps.len) pos = steps.len;
}
