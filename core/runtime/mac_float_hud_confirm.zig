//! The structured body of a confirmation: what the action does, the control it targets, the text it carries and a
//! review note, as one styled text block. Built only from the engine's own description of the action
//! (`confirm_meta.Meta`); a confirmation without one keeps its plain request text. Pure presentation, main thread.
const std = @import("std");
const moonwake = @import("moonwake");
const objc = @import("mac_objc.zig");
const glass = @import("mac_glass.zig");
const strings = @import("mac_hud_strings.zig");
const model = @import("mac_hud_model.zig");

const Id = objc.Id;
const cm = moonwake.confirm_meta;

/// Appends `text` to `out` with a font, a colour and the shared paragraph style.
fn run(out: Id, para: Id, text: []const u8, size: f64, weight: f64, color: objc.Z) void {
    var values = [_]Id{ glass.systemColor(color), objc.font(size, weight), para };
    var keys = [_]Id{ objc.str("NSColor"), objc.str("NSFont"), objc.str("NSParagraphStyle") };
    const dict_fn: *const fn (Id, Id, [*]Id, [*]Id, usize) callconv(.c) Id = @ptrCast(&objc.objc_msgSend);
    const dict = dict_fn(objc.cls("NSDictionary"), objc.sel("dictionaryWithObjects:forKeys:count:"), &values, &keys, values.len);
    const init_attr: *const fn (Id, Id, Id, Id) callconv(.c) Id = @ptrCast(&objc.objc_msgSend);
    const attr = init_attr(objc.get(objc.cls("NSAttributedString"), "alloc"), objc.sel("initWithString:attributes:"), objc.strSlice(text), dict);
    objc.set(out, "appendAttributedString:", attr);
    _ = objc.get(attr, "autorelease");
}

/// One row: a small caption, then its value, then a line break unless it is the last row.
fn row(out: Id, para: Id, caption: []const u8, value: []const u8, last: bool) void {
    var buf: [cm.text_cap + 8]u8 = undefined;
    run(out, para, caption, 11.0, 0.3, "secondaryLabelColor");
    // Quotation marks keep an empty or space-padded value visible and mark it as text taken from the screen.
    const quoted = std.fmt.bufPrint(&buf, "  \u{201C}{s}\u{201D}{s}", .{ value, if (last) "" else "\n" }) catch "";
    run(out, para, quoted, 13.0, 0.0, "labelColor");
}

/// The styled block for `meta`, or null when the engine gave no description of the action.
pub fn build(lang: strings.Lang, meta: *const cm.Meta) Id {
    const name = model.actionName(meta.what) orelse return null;
    const out = objc.get(objc.get(objc.cls("NSMutableAttributedString"), "alloc"), "init") orelse return null;
    _ = objc.get(out, "autorelease");
    const para = objc.get(objc.get(objc.cls("NSMutableParagraphStyle"), "alloc"), "init") orelse return null;
    _ = objc.get(para, "autorelease");
    objc.setF64(para, "setParagraphSpacing:", 3);
    run(out, para, strings.tr(lang, name), 13.0, 0.3, "labelColor");
    run(out, para, "\n", 13.0, 0.0, "labelColor");
    if (meta.label_len > 0) row(out, para, strings.tr(lang, .confirm_target), meta.labelSlice(), false);
    if (meta.text_len > 0) row(out, para, strings.tr(lang, .confirm_text), meta.textSlice(), false);
    run(out, para, strings.tr(lang, .confirm_review), 12.0, 0.0, "secondaryLabelColor");
    return out;
}
