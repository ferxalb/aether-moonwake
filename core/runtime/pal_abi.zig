//! Records exchanged with the Linux C shims (runtime/linux_pal_types.h) and shared by both platform adapters.
//! Every size and offset asserted here is asserted identically with _Static_assert in linux_pal_types.h.

pub const OdlRect = extern struct { x: i32 = 0, y: i32 = 0, w: i32 = 0, h: i32 = 0 };

pub const OdlWinInfo = extern struct {
    window_id: u64 = 0,
    pid: i32 = 0,
    /// bit 0 visible, bit 3 closed
    flags: u32 = 0,
    x: i32 = 0,
    y: i32 = 0,
    w: i32 = 0,
    h: i32 = 0,
    z: u16 = 0,
    title_len: u8 = 0,
    app_len: u8 = 0,
    title: [128]u8 = undefined,
    app: [64]u8 = undefined,
};

pub const OdlAxNode = extern struct {
    id: u64,
    parent: u64,
    role: u32,
    flags: u32,
    x: i32,
    y: i32,
    w: i32,
    h: i32,
    label: [64]u8,
    label_len: u8,
    value: [96]u8,
    value_len: u8,
    actionable: u8,
    win_idx: u8,
};

pub const OdlAxWin = extern struct {
    window_id: u64 = 0,
    pid: i32 = 0,
    x: i32 = 0,
    y: i32 = 0,
    w: i32 = 0,
    h: i32 = 0,
    node_start: u32 = 0,
    node_count: u32 = 0,
    active: u8 = 0,
    app_len: u8 = 0,
    title_len: u8 = 0,
    app: [64]u8 = undefined,
    title: [128]u8 = undefined,
};

pub const Capabilities = extern struct {
    /// 0=headless, 1=x11, 2=xwayland, 3=wayland
    session_type: u32 = 0,
    x11_available: u8 = 0,
    xdamage: u8 = 0,
    xcomposite: u8 = 0,
    xtest: u8 = 0,
    xshape: u8 = 0,
    atspi_bus: u8 = 0,
    atspi_events: u8 = 0,
    portal_desktop: u8 = 0,
    portal_screencast: u8 = 0,
    portal_remote_desktop: u8 = 0,
    portal_screenshot: u8 = 0,
    pipewire_runtime: u8 = 0,

    pub fn sessionName(c: Capabilities) []const u8 {
        return switch (c.session_type) {
            1 => "x11",
            2 => "xwayland",
            3 => "wayland",
            else => "headless",
        };
    }
};

fn expectLayout(comptime T: type, comptime size: usize, comptime fields: []const struct { []const u8, usize }) void {
    if (@sizeOf(T) != size) @compileError(@typeName(T) ++ ": size differs from linux_pal_types.h");
    for (fields) |f| {
        if (@offsetOf(T, f[0]) != f[1]) @compileError(@typeName(T) ++ "." ++ f[0] ++ ": offset differs from linux_pal_types.h");
    }
}

comptime {
    expectLayout(OdlRect, 16, &.{ .{ "x", 0 }, .{ "y", 4 }, .{ "w", 8 }, .{ "h", 12 } });
    expectLayout(OdlWinInfo, 232, &.{
        .{ "pid", 8 },        .{ "flags", 12 },   .{ "x", 16 },     .{ "h", 28 },    .{ "z", 32 },
        .{ "title_len", 34 }, .{ "app_len", 35 }, .{ "title", 36 }, .{ "app", 164 },
    });
    expectLayout(OdlAxNode, 208, &.{
        .{ "parent", 8 },    .{ "role", 16 },       .{ "flags", 20 },  .{ "x", 24 },          .{ "h", 36 },
        .{ "label", 40 },    .{ "label_len", 104 }, .{ "value", 105 }, .{ "value_len", 201 }, .{ "actionable", 202 },
        .{ "win_idx", 203 },
    });
    expectLayout(OdlAxWin, 232, &.{
        .{ "pid", 8 },     .{ "x", 12 },       .{ "h", 24 },         .{ "node_start", 28 }, .{ "node_count", 32 },
        .{ "active", 36 }, .{ "app_len", 37 }, .{ "title_len", 38 }, .{ "app", 39 },        .{ "title", 103 },
    });
    expectLayout(Capabilities, 16, &.{ .{ "x11_available", 4 }, .{ "pipewire_runtime", 15 } });
    if (@alignOf(OdlWinInfo) != 8 or @alignOf(OdlAxNode) != 8 or @alignOf(OdlAxWin) != 8) {
        @compileError("Linux PAL record alignment differs from linux_pal_types.h");
    }
}
