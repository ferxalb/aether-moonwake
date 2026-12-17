//! Records shared by the macOS adapter modules and the runtime (the same records the Linux adapter uses, from pal_abi.zig).

/// Tag carried in eventSourceUserData by every synthetic event (XOR the generation), so the takeover tap can tell
/// our input from the human's.
pub const moonwake_tag: i64 = 0x0D17E_0000_0000;

const pal_abi = @import("pal_abi.zig");
pub const OdlRect = pal_abi.OdlRect;
pub const OdlWinInfo = pal_abi.OdlWinInfo;
pub const OdlAxWin = pal_abi.OdlAxWin;
