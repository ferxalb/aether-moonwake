//! Compile-time platform adapter selection for the AETHER Moonwake runtime.
const builtin = @import("builtin");

pub const impl = switch (builtin.os.tag) {
    .macos => @import("mac.zig"),
    .linux => @import("linux.zig"),
    else => @compileError("AETHER Moonwake runtime supports macOS and Linux"),
};

pub const moonwake_tag = impl.moonwake_tag;
pub const Display = impl.Display;
pub const Capturer = impl.Capturer;
pub const Input = impl.Input;
pub const Role = impl.Role;
pub const AxFlag = impl.AxFlag;
pub const Node = impl.Node;
pub const Ax = impl.Ax;
pub const Tap = impl.Tap;
pub const TapEvent = impl.TapEvent;
pub const Mic = impl.Mic;
pub const confirmAlert = impl.confirmAlert;
pub const keychainLoad = impl.keychainLoad;
pub const keychainSave = impl.keychainSave;
pub const keychainDelete = impl.keychainDelete;
pub const screenRecordingGranted = impl.screenRecordingGranted;
pub const requestScreenRecording = impl.requestScreenRecording;
pub const openApp = impl.openApp;
pub const listApps = impl.listApps;
pub const Monitor = impl.Monitor;
pub const OdlRect = impl.OdlRect;
pub const OdlWinInfo = impl.OdlWinInfo;
pub const OdlAxWin = impl.OdlAxWin;
pub const formatCapabilitiesJson = impl.formatCapabilitiesJson;
