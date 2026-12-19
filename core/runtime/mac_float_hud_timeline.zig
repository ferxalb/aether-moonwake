//! The activity view of the floating bar: the original instruction, then a compact chronological timeline of the
//! runtime events of the current task. Each row is a semantic SF Symbol and a wrapping label; the newest row is
//! emphasised and earlier rows recede. Rows come from a fixed pool (`act.capacity`), so memory is bounded, and the
//! list scrolls inside a bounded height. Only logged runtime events are shown: nothing is inferred or invented.
const cf = @import("cf.zig");
const objc = @import("mac_objc.zig");
const glass = @import("mac_glass.zig");
const layout = @import("mac_hud_layout.zig");
const act = @import("mac_hud_activity.zig");
const strings = @import("mac_hud_strings.zig");

const Id = objc.Id;
const Z = objc.Z;

/// Height the timeline grows to before it scrolls.
pub const scroll_max: f64 = 132;
const doc_w: f64 = layout.width - 2 * layout.inset;
const rail_x: f64 = layout.glyph_w * 0.5; // centred under the header glyph (document coordinates)
const text_x: f64 = layout.body_x - layout.inset;
const text_w: f64 = layout.body_w;
const row_gap: f64 = 5;
const sym_side: f64 = 14;
const request_max_h: f64 = 48;

/// The symbol and tint of an entry: its event kind, refined by the outcome the runtime reported.
pub const Look = struct { symbol: Z, tint: Z };

pub fn look(e: *const act.Entry) Look {
    return switch (e.kind) {
        .said => .{ .symbol = "text.bubble", .tint = "secondaryLabelColor" },
        .action => .{ .symbol = "cursorarrow.click", .tint = "controlAccentColor" },
        .status => .{ .symbol = "circle.dashed", .tint = "secondaryLabelColor" },
        .warning => .{ .symbol = "exclamationmark.triangle.fill", .tint = "systemOrangeColor" },
        .failure => .{ .symbol = "xmark.octagon.fill", .tint = "systemRedColor" },
        .takeover => .{ .symbol = "hand.raised.fill", .tint = "systemOrangeColor" },
        .result => switch (e.outcome) {
            .done => .{ .symbol = "checkmark.circle.fill", .tint = "systemGreenColor" },
            .failed => .{ .symbol = "xmark.octagon.fill", .tint = "systemRedColor" },
            .stopped => .{ .symbol = "stop.circle.fill", .tint = "secondaryLabelColor" },
            .unverified => .{ .symbol = "questionmark.circle.fill", .tint = "systemOrangeColor" },
            .none => .{ .symbol = "doc.text", .tint = "secondaryLabelColor" },
        },
    };
}

/// The localized word a screen reader hears before the text, where the symbol carries meaning the text lacks.
pub fn spoken(e: *const act.Entry) ?strings.Str {
    return switch (e.kind) {
        .warning => .ev_warning,
        .failure => .ev_failure,
        .takeover => .ev_takeover,
        .result => switch (e.outcome) {
            .done => .ev_done,
            .failed => .ev_failure,
            .stopped => .ev_stopped,
            .unverified => .ev_unverified,
            .none => null,
        },
        else => null,
    };
}

const Row = struct { img: Id, text: Id };

pub const Timeline = struct {
    req_head: Id,
    req_text: Id,
    act_head: Id,
    scroll: Id,
    doc: Id,
    rail: Id,
    rows: [act.capacity]Row,
    task: u64 = 0,
};

pub const Measured = struct { request_h: f64, visible_h: f64 };

fn wrapping(l: Id, lines: isize, mode: isize) void {
    objc.setInt(l, "setMaximumNumberOfLines:", lines);
    objc.setInt(l, "setLineBreakMode:", mode);
    if (objc.get(l, "cell")) |cell| objc.setBool(cell, "setWraps:", true);
}

fn heading(parent: Id) ?Id {
    const l = objc.label(0, 0, layout.body_w, layout.line_h, "", 11.0, 0.3, null) orelse return null;
    objc.set(l, "setTextColor:", glass.systemColor("secondaryLabelColor"));
    objc.setInt(l, "setMaximumNumberOfLines:", 1);
    objc.setInt(l, "setLineBreakMode:", 4);
    objc.set(parent, "addSubview:", l);
    return l;
}

pub fn build(canvas: Id) ?Timeline {
    const req_head = heading(canvas) orelse return null;
    const req_text = objc.label(0, 0, text_w, 32, "", 13.0, 0.0, null) orelse return null;
    objc.set(req_text, "setTextColor:", glass.systemColor("labelColor"));
    objc.setBool(req_text, "setSelectable:", true);
    wrapping(req_text, 3, 4); // an over-long instruction ends in an ellipsis instead of overflowing
    objc.set(canvas, "addSubview:", req_text);
    const act_head = heading(canvas) orelse return null;

    const scroll = objc.view("NSScrollView", 0, 0, doc_w, 40) orelse return null;
    objc.setBool(scroll, "setHasVerticalScroller:", true);
    objc.setBool(scroll, "setHasHorizontalScroller:", false);
    objc.setBool(scroll, "setAutohidesScrollers:", true);
    objc.setInt(scroll, "setScrollerStyle:", 1); // overlay
    objc.setUInt(scroll, "setBorderType:", 0);
    objc.setBool(scroll, "setDrawsBackground:", false);
    const doc = objc.view("NSView", 0, 0, doc_w, 40) orelse return null;
    objc.set(scroll, "setDocumentView:", doc);
    objc.set(canvas, "addSubview:", scroll);

    const rail = objc.view("NSBox", 0, 0, 1, 10) orelse return null;
    objc.setUInt(rail, "setBoxType:", 4); // custom: a dynamic fill colour, so it follows the appearance
    objc.setUInt(rail, "setTitlePosition:", 0);
    objc.setF64(rail, "setBorderWidth:", 0);
    objc.set(rail, "setFillColor:", glass.systemColor("separatorColor"));
    objc.setBool(rail, "setAccessibilityElement:", false);
    objc.set(doc, "addSubview:", rail);

    var t: Timeline = .{ .req_head = req_head, .req_text = req_text, .act_head = act_head, .scroll = scroll, .doc = doc, .rail = rail, .rows = undefined };
    for (&t.rows) |*r| {
        const img = objc.view("NSImageView", 0, 0, sym_side, sym_side) orelse return null;
        objc.setBool(img, "setAccessibilityElement:", false);
        objc.set(doc, "addSubview:", img);
        const l = objc.label(0, 0, text_w, 16, "", 12.0, 0.0, null) orelse return null;
        objc.setBool(l, "setSelectable:", true);
        wrapping(l, 0, 0);
        objc.set(doc, "addSubview:", l);
        r.* = .{ .img = img, .text = l };
    }
    return t;
}

fn textH(label: Id, w: f64, cap: f64) f64 {
    const cell = objc.get(label, "cell");
    const send: *const fn (Id, Id, cf.CGRect) callconv(.c) cf.CGSize = @ptrCast(&objc.objc_msgSend);
    const sz = send(cell, objc.sel("cellSizeForBounds:"), .{ .origin = .{ .x = 0, .y = 0 }, .size = .{ .width = w, .height = 10000 } });
    return @min(cap, @ceil(sz.height));
}

/// Writes the request and the rows of `task` into the views and returns the heights the layout needs. Row 0 is the
/// oldest event and the last row the newest, so the list reads in time order and the newest sits at the bottom.
pub fn fill(t: *Timeline, a: *const act.Activity, task: u64, lang: strings.Lang) Measured {
    objc.set(t.req_head, "setStringValue:", objc.strSlice(strings.tr(lang, .request)));
    objc.set(t.act_head, "setStringValue:", objc.strSlice(strings.tr(lang, .activity)));
    const req = a.requestOf(task);
    objc.set(t.req_text, "setStringValue:", objc.strSlice(req));
    const request_h = if (req.len > 0) textH(t.req_text, text_w, request_max_h) else 0;

    const n = a.countFor(task);
    const rows = @max(n, 1);
    var heights: [act.capacity]f64 = undefined;
    var total: f64 = 0;
    for (0..act.capacity) |i| {
        const on = i < rows;
        objc.setBool(t.rows[i].text, "setHidden:", !on);
        objc.setBool(t.rows[i].img, "setHidden:", !on or n == 0);
        if (!on) continue;
        const current = n > 0 and i == n - 1;
        const label = t.rows[i].text;
        const text: []const u8 = if (n == 0) strings.tr(lang, .activity_empty) else act.Activity.textOf(a.at(n - 1 - i));
        objc.set(label, "setStringValue:", objc.strSlice(text));
        objc.set(label, "setFont:", objc.font(if (current) 12.5 else 12.0, if (current) 0.23 else 0.0));
        objc.set(label, "setTextColor:", glass.systemColor(if (current) "labelColor" else "secondaryLabelColor"));
        heights[i] = @max(layout.line_h, textH(label, text_w, 80));
        total += heights[i] + (if (i > 0) row_gap else 0);
    }
    var y: f64 = 0;
    var first_c: f64 = 0;
    var last_c: f64 = 0;
    for (0..rows) |i| {
        const h = heights[i];
        const fy = total - y - h; // AppKit's origin is bottom-left
        objc.setFrame(t.rows[i].text, .{ .origin = .{ .x = text_x, .y = fy }, .size = .{ .width = text_w, .height = h } });
        if (n > 0) {
            const e = a.at(n - 1 - i);
            const lk = look(e);
            if (objc.sfSymbol(lk.symbol, 11.0, 0.3)) |img| objc.set(t.rows[i].img, "setImage:", img);
            // Earlier actions recede to a neutral tint; warnings, failures and outcomes keep their colour.
            const recede = i != n - 1 and e.kind == .action;
            objc.set(t.rows[i].img, "setContentTintColor:", glass.systemColor(if (recede) "secondaryLabelColor" else lk.tint));
            objc.setF64(t.rows[i].img, "setAlphaValue:", if (i == n - 1) 1.0 else 0.85);
            const cy = fy + h - 8; // the symbol centres on the first line of its text
            objc.setFrame(t.rows[i].img, .{ .origin = .{ .x = rail_x - sym_side * 0.5, .y = cy - sym_side * 0.5 }, .size = .{ .width = sym_side, .height = sym_side } });
            // VoiceOver hears what the symbol says when the text alone would not.
            const say: []const u8 = if (spoken(e)) |s| strings.tr(lang, s) else "";
            objc.set(t.rows[i].text, "setAccessibilityLabel:", objc.strSlice(joinSpoken(say, act.Activity.textOf(e))));
            if (i == 0) first_c = cy;
            last_c = cy;
        }
        y += h + row_gap;
    }
    const show_rail = n > 1;
    objc.setBool(t.rail, "setHidden:", !show_rail);
    if (show_rail) objc.setFrame(t.rail, .{ .origin = .{ .x = rail_x - 0.5, .y = last_c }, .size = .{ .width = 1, .height = first_c - last_c } });
    objc.setFrame(t.doc, .{ .origin = .{ .x = 0, .y = 0 }, .size = .{ .width = doc_w, .height = total } });
    if (task != t.task) { // a new task starts at its newest row (the bottom of the unflipped document)
        const send: *const fn (Id, Id, cf.CGPoint) callconv(.c) void = @ptrCast(&objc.objc_msgSend);
        send(t.doc, objc.sel("scrollPoint:"), .{ .x = 0, .y = 0 });
        t.task = task;
    }
    return .{ .request_h = request_h, .visible_h = @min(total, scroll_max) };
}

var spoken_buf: [act.text_cap + 40]u8 = undefined;

fn joinSpoken(prefix: []const u8, text: []const u8) []const u8 {
    if (prefix.len == 0) return text;
    const sep = ": ";
    const n = @min(prefix.len, 32);
    @memcpy(spoken_buf[0..n], prefix[0..n]);
    @memcpy(spoken_buf[n..][0..sep.len], sep);
    @memcpy(spoken_buf[n + sep.len ..][0..text.len], text);
    return spoken_buf[0 .. n + sep.len + text.len];
}
