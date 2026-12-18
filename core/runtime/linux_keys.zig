//! Linux key translation and typed-text echo tracking.
const std = @import("std");
const moonwake = @import("moonwake");
const sync = @import("sync.zig");
const overlay_x11 = @import("linux_overlay.zig");
const pal_abi = @import("pal_abi.zig");
const OdlRect = pal_abi.OdlRect;
const OdlWinInfo = pal_abi.OdlWinInfo;
const OdlAxNode = pal_abi.OdlAxNode;
const OdlAxWin = pal_abi.OdlAxWin;
const hub_linux = @import("linux.zig");

const echo = hub_linux.echo;
const Point = hub_linux.Point;

pub fn safeCoord(v: f64) i32 {
    if (!std.math.isFinite(v)) return 0;
    return @intFromFloat(std.math.clamp(v, -32768.0, 32767.0));
}

/// Record a synthetic pointer move/scroll post so the takeover monitor does not mistake it for the user.
pub fn noteEcho(p: Point) void {
    echo.global.notePointer(safeCoord(p.x), safeCoord(p.y), sync.now());
}

/// Record a synthetic click post so click echo suppression never hides a human click after a move.
pub fn noteClickEcho(p: Point) void {
    echo.global.noteClick(safeCoord(p.x), safeCoord(p.y), sync.now());
}

/// True when every byte of `text` maps to an X11 keysym (printable ASCII, Return, Tab, BackSpace, Escape).
pub fn textTypeable(text: []const u8) bool {
    for (text) |ch| if (asciiToKeysym(ch) == 0) return false;
    return true;
}

test "text with unmappable bytes is refused as a whole" {
    try std.testing.expect(textTypeable("Hello, world!\n"));
    try std.testing.expect(!textTypeable("caf\xc3\xa9"));
    try std.testing.expect(!textTypeable("a\x00b"));
}

pub fn asciiToKeysym(ch: u8) u32 {
    return switch (ch) {
        '\n', '\r' => 0xFF0D, // XK_Return
        '\t' => 0xFF09, // XK_Tab
        0x08 => 0xFF08, // XK_BackSpace
        0x1B => 0xFF1B, // XK_Escape
        0x20...0x7E => ch, // X11 Latin-1 KeySyms match ASCII 0x20..0x7E directly; Shift handled by keysym_needs_shift
        else => 0,
    };
}

/// Complete mapping from portable virtual key codes (src/keys.zig & src/intent.zig) to X11 KeySyms.
pub fn macCodeToKeysym(code: u16) u32 {
    return switch (code) {
        // Control & navigation
        0x24 => 0xFF0D, // Return
        0x30 => 0xFF09, // Tab
        0x31 => 0x0020, // Space
        0x33 => 0xFF08, // BackSpace
        0x75 => 0xFFFF, // Delete (ForwardDelete)
        0x35 => 0xFF1B, // Escape
        0x7B => 0xFF51, // Left
        0x7C => 0xFF53, // Right
        0x7D => 0xFF54, // Down
        0x7E => 0xFF52, // Up
        0x73 => 0xFF50, // Home
        0x77 => 0xFF57, // End
        0x74 => 0xFF55, // Page_Up
        0x79 => 0xFF56, // Page_Down
        // Function keys
        0x7A => 0xFFBE, // F1
        0x78 => 0xFFBF, // F2
        0x63 => 0xFFC0, // F3
        0x76 => 0xFFC1, // F4
        0x60 => 0xFFC2, // F5
        0x61 => 0xFFC3, // F6
        0x62 => 0xFFC4, // F7
        0x64 => 0xFFC5, // F8
        0x65 => 0xFFC6, // F9
        0x6D => 0xFFC7, // F10
        0x67 => 0xFFC8, // F11
        0x6F => 0xFFC9, // F12
        // Letters a..z
        0x00 => 'a',
        0x0B => 'b',
        0x08 => 'c',
        0x02 => 'd',
        0x0E => 'e',
        0x03 => 'f',
        0x05 => 'g',
        0x04 => 'h',
        0x22 => 'i',
        0x26 => 'j',
        0x28 => 'k',
        0x25 => 'l',
        0x2E => 'm',
        0x2D => 'n',
        0x1F => 'o',
        0x23 => 'p',
        0x0C => 'q',
        0x0F => 'r',
        0x01 => 's',
        0x11 => 't',
        0x20 => 'u',
        0x09 => 'v',
        0x0D => 'w',
        0x07 => 'x',
        0x10 => 'y',
        0x06 => 'z',
        // Digits 0..9
        0x1D => '0',
        0x12 => '1',
        0x13 => '2',
        0x14 => '3',
        0x15 => '4',
        0x17 => '5',
        0x16 => '6',
        0x1A => '7',
        0x1C => '8',
        0x19 => '9',
        // Punctuation
        0x1B => '-',
        0x18 => '=',
        0x21 => '[',
        0x1E => ']',
        0x29 => ';',
        0x27 => '\'',
        0x2B => ',',
        0x2F => '.',
        0x2C => '/',
        0x2A => '\\',
        0x32 => '`',
        else => 0,
    };
}

// ------------------------------------------------------------------------------------------------ accessibility (AT-SPI 2)
