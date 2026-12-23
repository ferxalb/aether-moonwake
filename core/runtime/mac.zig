//! macOS platform adapter in Zig over plain C APIs: display capture, synthetic input, accessibility, window
//! monitor, takeover tap, confirmation alert, Keychain, permissions and app launching. One implementation serves
//! the CLI, the service, MCP and the app (which links the same runtime), so there is no second PAL to keep in sync.
//! This file is the adapter's interface (the same names as linux.zig); each concern lives in its own module.
//!
//! Threading: every function here may block for at most the documented bound and is called only from the runtime's
//! worker threads, never from the decision loop. AX calls run only on the AX worker.
const types = @import("mac_types.zig");
const capture = @import("mac_capture.zig");
const input = @import("mac_input.zig");
const ax_attr = @import("mac_ax_attr.zig");
const ax = @import("mac_ax.zig");
const tap = @import("mac_tap.zig");
const system = @import("mac_system.zig");
const mic = @import("mac_mic.zig");
const monitor = @import("mac_monitor.zig");

pub const moonwake_tag = types.moonwake_tag;
pub const OdlRect = types.OdlRect;
pub const OdlWinInfo = types.OdlWinInfo;
pub const OdlAxWin = types.OdlAxWin;

pub const Display = capture.Display;
pub const Capturer = capture.Capturer;

pub const Input = input.Input;

pub const Role = ax_attr.Role;
pub const Node = ax_attr.Node;
pub const AxFlag = ax_attr.AxFlag;
pub const max_ax_wins = ax_attr.max_ax_wins;
pub const Ax = ax.Ax;

pub const Tap = tap.Tap;
pub const TapEvent = tap.TapEvent;

pub const confirmAlert = system.confirmAlert;
pub const keychain_service = system.keychain_service;
pub const keychainLoad = system.keychainLoad;
pub const keychainSave = system.keychainSave;
pub const keychainDelete = system.keychainDelete;
pub const screenRecordingGranted = system.screenRecordingGranted;
pub const requestScreenRecording = system.requestScreenRecording;
pub const openApp = system.openApp;
pub const listApps = system.listApps;

pub const Mic = mic.Mic;
pub const hasInputDevice = mic.hasInputDevice;

pub const Monitor = monitor.Monitor;
pub const formatCapabilitiesJson = monitor.formatCapabilitiesJson;
pub const windowCount = monitor.windowCount;

test {
    @import("std").testing.refAllDecls(@This());
    inline for (.{ types, capture, input, ax_attr, ax, tap, system, mic, monitor, @import("mac_win.zig"), @import("mac_cursor_feed.zig"), @import("mac_sck.zig"), @import("mac_observer.zig") }) |m| {
        @import("std").testing.refAllDecls(m);
    }
}
