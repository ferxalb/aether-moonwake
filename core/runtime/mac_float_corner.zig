//! Pause and play control in the top-right corner of the screen: a system glass button, shown only while a task
//! can be paused (running) or resumed (paused by you or by a takeover). It sits apart from the bar so the
//! control stays in the same place however the bar is moved.
const cf = @import("cf.zig");
const objc = @import("mac_objc.zig");
const glass = @import("mac_glass.zig");

const Id = objc.Id;
const Z = objc.Z;

pub const Kind = enum { hidden, pausable, resumable };

const size: f64 = 32;
const inset: f64 = 14;
const rise: f64 = 4;

const Corner = struct {
    win: Id = null,
    btn: Id = null,
    pause_img: Id = null,
    play_img: Id = null,
    kind: Kind = .hidden,
};

var state: Corner = .{};

/// Builds the control. `action` is sent to `target` on click; the caller reads `current()` to decide.
pub fn init(panel_class: Z, target: Id, action: Z) bool {
    if (state.win != null) return true;
    const alloc = objc.get(objc.cls(panel_class), "alloc") orelse return false;
    const init_fn: *const fn (Id, Id, cf.CGRect, usize, usize, u8) callconv(.c) Id = @ptrCast(&objc.objc_msgSend);
    const rect: cf.CGRect = .{ .origin = .{ .x = 0, .y = 0 }, .size = .{ .width = size, .height = size } };
    const win = init_fn(alloc, objc.sel("initWithContentRect:styleMask:backing:defer:"), rect, objc.style_borderless | objc.style_nonactivating, 2, 0) orelse return false;
    objc.setBool(win, "setOpaque:", false);
    objc.set(win, "setBackgroundColor:", objc.get(objc.cls("NSColor"), "clearColor"));
    objc.setBool(win, "setHasShadow:", true);
    objc.setInt(win, "setLevel:", objc.level_floating);
    objc.setUInt(win, "setCollectionBehavior:", objc.collection_join_all_spaces | objc.collection_full_screen_aux | objc.collection_ignores_cycle);
    objc.setBool(win, "setHidesOnDeactivate:", false);
    objc.setBool(win, "setReleasedWhenClosed:", false);
    objc.setUInt(win, "setSharingType:", 0); // hidden from screen capture

    // A system glass button on macOS 26 and later; before, a borderless symbol button on a blur disc.
    const btn = glass.iconButton(0, 0, size, null, target, action) orelse return false;
    if (glass.liquidAvailable()) {
        objc.set(win, "setContentView:", btn);
    } else {
        const disc = glass.make(0, 0, size, size, size * 0.5, objc.effect_material_hud) orelse return false;
        objc.set(win, "setContentView:", disc.root);
        objc.set(disc.content, "addSubview:", btn);
    }

    state = .{
        .win = win,
        .btn = btn,
        .pause_img = retained(objc.sfSymbol("pause.fill", 12.0, 0.3)),
        .play_img = retained(objc.sfSymbol("play.fill", 12.0, 0.3)),
    };
    return true;
}

pub fn current() Kind {
    return state.kind;
}

/// Shows, swaps or hides the control. Calls AppKit only when the kind changes.
pub fn update(kind: Kind) void {
    if (state.win == null or kind == state.kind) return;
    const was = state.kind;
    state.kind = kind;
    if (kind == .hidden) {
        glass.dismiss(state.win, rise);
        return;
    }
    const pausing = kind == .pausable;
    const img = if (pausing) state.pause_img else state.play_img;
    if (img != null) objc.set(state.btn, "setImage:", img);
    objc.set(state.btn, "setToolTip:", objc.str(if (pausing) "Pause task" else "Resume task"));
    objc.set(state.btn, "setAccessibilityLabel:", objc.str(if (pausing) "Pause task" else "Resume task"));
    if (was == .hidden) {
        const vis = objc.mainScreenVisibleFrame();
        const frame: cf.CGRect = .{
            .origin = .{ .x = vis.origin.x + vis.size.width - size - inset, .y = vis.origin.y + vis.size.height - size - inset },
            .size = .{ .width = size, .height = size },
        };
        glass.present(state.win, frame, rise);
    }
}

fn retained(obj: Id) Id {
    return if (obj != null) objc.get(obj, "retain") else null;
}
