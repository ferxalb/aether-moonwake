//! Decode versioned caller buffers and validate limits before sizing engine memory.
const std = @import("std");
const abi = @import("abi.zig");

pub const max_text = 256;

pub fn validate(c: *const abi.Config) bool {
    if (c.abi_version != abi.abi_version) return false;
    if (c.struct_size != @sizeOf(abi.Config) and c.struct_size != abi.config_size_v1) return false;
    if (c.display_w == 0 or c.display_h == 0 or c.display_w > 16384 or c.display_h > 16384) return false;
    if (!std.math.isPowerOfTwo(c.tile_px) or c.tile_px < 8 or c.tile_px > 512) return false;
    if (c.patch_px == 0 or c.patch_px > 1024) return false;
    if (c.max_crops == 0 or c.max_crops > abi.max_obs_rects) return false;
    if (c.max_elements == 0 or c.max_elements > 1 << 20) return false;
    if (c.max_removals > 1 << 20) return false;
    if (c.max_actions == 0 or c.max_actions > 1024) return false;
    if (c.max_inflight_obs == 0 or c.max_inflight_obs > 16) return false;
    if (c.type_chunk == 0 or c.type_chunk > max_text) return false;
    if (c.keyframe_damage_pct > 100) return false;
    if (c.flags & ~abi.ConfigFlag.all != 0) return false;
    if (c.token_burst > 1_000_000) return false;
    return true;
}

/// Revision-2 fields: 0 means "default", so zero-initialised C configs stay valid.
fn applyDefaults(c: *abi.Config) void {
    const d: abi.Config = .{};
    if (c.coalesce_ns == 0) c.coalesce_ns = d.coalesce_ns;
    if (c.noise_refresh_ns == 0) c.noise_refresh_ns = d.noise_refresh_ns;
    if (c.effect_timeout_ns == 0) c.effect_timeout_ns = d.effect_timeout_ns;
    if (c.cosmetic_max_px == 0) c.cosmetic_max_px = d.cosmetic_max_px;
    if (c.ax_audit_every == 0) c.ax_audit_every = d.ax_audit_every;
}

/// Read a caller's config of either revision. A v1-size (128-byte) config gets the revision 1 semantics exactly:
/// revision-2 fields take their defaults and trust_ax is implied. Only struct_size bytes are read.
pub fn readConfig(c: *const abi.Config) ?abi.Config {
    if (c.abi_version != abi.abi_version) return null;
    if (c.struct_size == @sizeOf(abi.Config)) {
        var full = c.*;
        applyDefaults(&full);
        return full;
    }
    if (c.struct_size != abi.config_size_v1) return null;
    var full: abi.Config = .{};
    const src: [*]const u8 = @ptrCast(c);
    @memcpy(std.mem.asBytes(&full)[0..abi.config_size_v1], src[0..abi.config_size_v1]);
    if (full.flags & ~abi.ConfigFlag.no_ax_cover != 0) return null; // v1 knew one flag
    full.flags |= abi.ConfigFlag.trust_ax;
    return full;
}

test "legacy config ignores the extension and rejects newer flags" {
    const defaults: abi.Config = .{};
    var legacy: abi.Config = .{ .struct_size = abi.config_size_v1, .coalesce_ns = 1, .flags = 0 };
    const decoded = readConfig(&legacy).?;
    try std.testing.expectEqual(defaults.coalesce_ns, decoded.coalesce_ns);
    try std.testing.expectEqual(abi.ConfigFlag.trust_ax, decoded.flags);
    legacy.flags = abi.ConfigFlag.trust_ax;
    try std.testing.expect(readConfig(&legacy) == null);
}

test "current config defaults do not mutate the caller or grant AX trust" {
    const defaults: abi.Config = .{};
    const raw: abi.Config = .{ .coalesce_ns = 0, .flags = 0 };
    const decoded = readConfig(&raw).?;
    try std.testing.expectEqual(defaults.coalesce_ns, decoded.coalesce_ns);
    try std.testing.expectEqual(0, raw.coalesce_ns);
    try std.testing.expectEqual(0, decoded.flags);
}
