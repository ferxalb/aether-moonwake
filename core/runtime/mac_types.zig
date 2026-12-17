//! Records shared by the macOS adapter modules and the runtime (field-compatible with the Linux adapter's).

/// Tag carried in eventSourceUserData by every synthetic event (XOR the generation), so the takeover tap can tell
/// our input from the human's.
pub const moonwake_tag: i64 = 0x0D17E_0000_0000;

pub const OdlRect = extern struct { x: i32 = 0, y: i32 = 0, w: i32 = 0, h: i32 = 0 };
pub const OdlWinInfo = extern struct {
    window_id: u64 = 0,
    pid: i32 = 0,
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
