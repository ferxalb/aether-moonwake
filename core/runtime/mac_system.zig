//! macOS system services: confirmation alert, Keychain, Screen Recording permission and app launching.
const std = @import("std");
const cf = @import("cf.zig");
const sync = @import("sync.zig");
const app_name = @import("moonwake").app_name;

// ------------------------------------------------------------------------------------------------ confirmation

/// System alert with Allow/Deny, blocking the calling (worker) thread up to `timeout_s`. Works without a window
/// server connection of our own, so headless runs keep human authorization. Timeout or error = deny.
/// `still.ok()` is polled every 250 ms: once it is false (the task was stopped or replaced, or the runtime is shutting
/// down) the alert is withdrawn and the answer is deny, so teardown never waits for a person or the full timeout.
pub fn confirmAlert(title: []const u8, message: []const u8, timeout_s: f64, still: anytype) bool {
    const h = cf.str(title) orelse return false;
    defer cf.CFRelease(h);
    const m = cf.str(message) orelse return false;
    defer cf.CFRelease(m);
    const allow = cf.str("Allow") orelse return false;
    defer cf.CFRelease(allow);
    const deny = cf.str("Deny") orelse return false;
    defer cf.CFRelease(deny);
    // Default (safe) button is Deny; Allow is the alternate button.
    const d = cf.dict(
        &.{ cf.kCFUserNotificationAlertHeaderKey, cf.kCFUserNotificationAlertMessageKey, cf.kCFUserNotificationDefaultButtonTitleKey, cf.kCFUserNotificationAlternateButtonTitleKey },
        &.{ h, m, deny, allow },
    ) orelse return false;
    defer cf.CFRelease(d);
    var err: i32 = 0;
    const n = cf.CFUserNotificationCreate(null, timeout_s, cf.kCFUserNotificationCautionAlertLevel, &err, d) orelse return false;
    defer cf.CFRelease(n);
    const deadline = sync.now() + @as(u64, @intFromFloat(@max(timeout_s, 0) * std.time.ns_per_s));
    var resp: cf.CFOptionFlags = 0;
    while (true) {
        if (cf.CFUserNotificationReceiveResponse(n, 0.25, &resp) == 0) {
            // A response that raced with Stop, replacement or shutdown is not authorization for the new state.
            if (!still.ok()) return false;
            return (resp & 3) == cf.kCFUserNotificationAlternateResponse;
        }
        if (!still.ok() or sync.now() >= deadline) {
            _ = cf.CFUserNotificationCancel(n);
            return false;
        }
    }
}

// ------------------------------------------------------------------------------------------------ keychain

pub const keychain_service = "dev.moonwake.credentials";

pub fn keychainLoad(account: []const u8, out: []u8) ?[]const u8 {
    const svc = cf.str(keychain_service) orelse return null;
    defer cf.CFRelease(svc);
    const acc = cf.str(account) orelse return null;
    defer cf.CFRelease(acc);
    const q = cf.dict(
        &.{ cf.kSecClass, cf.kSecAttrService, cf.kSecAttrAccount, cf.kSecReturnData, cf.kSecMatchLimit },
        &.{ cf.kSecClassGenericPassword, svc, acc, cf.kCFBooleanTrue, cf.kSecMatchLimitOne },
    ) orelse return null;
    defer cf.CFRelease(q);
    var res: ?cf.CFTypeRef = null;
    if (cf.SecItemCopyMatching(q, &res) != cf.errSecSuccess) return null;
    const data = res orelse return null;
    defer cf.CFRelease(data);
    const raw_len = cf.CFDataGetLength(data);
    if (raw_len < 0) return null;
    const n: usize = @intCast(raw_len);
    if (n > out.len) return null;
    if (n > 0) {
        const ptr = cf.CFDataGetBytePtr(data);
        @memcpy(out[0..n], ptr[0..n]);
    }
    return out[0..n];
}

/// Whether the item exists, without reading the secret: no access prompt, however the item was created.
pub fn keychainExists(account: []const u8) bool {
    const svc = cf.str(keychain_service) orelse return false;
    defer cf.CFRelease(svc);
    const acc = cf.str(account) orelse return false;
    defer cf.CFRelease(acc);
    const q = cf.dict(
        &.{ cf.kSecClass, cf.kSecAttrService, cf.kSecAttrAccount, cf.kSecMatchLimit },
        &.{ cf.kSecClassGenericPassword, svc, acc, cf.kSecMatchLimitOne },
    ) orelse return false;
    defer cf.CFRelease(q);
    return cf.SecItemCopyMatching(q, null) == cf.errSecSuccess;
}

pub fn keychainSave(account: []const u8, secret: []const u8) bool {
    const svc = cf.str(keychain_service) orelse return false;
    defer cf.CFRelease(svc);
    const acc = cf.str(account) orelse return false;
    defer cf.CFRelease(acc);
    const data = cf.CFDataCreate(null, secret.ptr, @intCast(secret.len)) orelse return false;
    defer cf.CFRelease(data);
    const q = cf.dict(&.{ cf.kSecClass, cf.kSecAttrService, cf.kSecAttrAccount }, &.{ cf.kSecClassGenericPassword, svc, acc }) orelse return false;
    defer cf.CFRelease(q);
    const upd = cf.dict(&.{ cf.kSecValueData, cf.kSecAttrAccessible }, &.{ data, cf.kSecAttrAccessibleWhenUnlocked }) orelse return false;
    defer cf.CFRelease(upd);
    const st = cf.SecItemUpdate(q, upd);
    if (st == cf.errSecSuccess) return true;
    if (st != cf.errSecItemNotFound) return false;
    const add = cf.dict(
        &.{ cf.kSecClass, cf.kSecAttrService, cf.kSecAttrAccount, cf.kSecValueData, cf.kSecAttrAccessible },
        &.{ cf.kSecClassGenericPassword, svc, acc, data, cf.kSecAttrAccessibleWhenUnlocked },
    ) orelse return false;
    defer cf.CFRelease(add);
    return cf.SecItemAdd(add, null) == cf.errSecSuccess;
}

pub fn keychainDelete(account: []const u8) bool {
    const svc = cf.str(keychain_service) orelse return false;
    defer cf.CFRelease(svc);
    const acc = cf.str(account) orelse return false;
    defer cf.CFRelease(acc);
    const q = cf.dict(&.{ cf.kSecClass, cf.kSecAttrService, cf.kSecAttrAccount }, &.{ cf.kSecClassGenericPassword, svc, acc }) orelse return false;
    defer cf.CFRelease(q);
    const st = cf.SecItemDelete(q);
    return st == cf.errSecSuccess or st == cf.errSecItemNotFound;
}

// ------------------------------------------------------------------------------------------------ permissions, apps

pub fn screenRecordingGranted() bool {
    return cf.CGPreflightScreenCaptureAccess();
}

pub fn requestScreenRecording() bool {
    return cf.CGRequestScreenCaptureAccess();
}

extern "c" var environ: [*:null]?[*:0]u8;
extern "c" fn posix_spawn_file_actions_init(fa: *anyopaque) c_int;
extern "c" fn posix_spawn_file_actions_destroy(fa: *anyopaque) c_int;
extern "c" fn posix_spawn_file_actions_addopen(fa: *anyopaque, fd: c_int, path: [*:0]const u8, oflag: c_int, mode: c_uint) c_int;

var launched_mu: sync.Mutex = .{};
var launched: [16]std.c.pid_t = @splat(0);

fn reapLaunchedLocked() ?usize {
    var free: ?usize = null;
    for (&launched, 0..) |*p, i| {
        if (p.* > 0) {
            var st: c_int = 0;
            const r = std.c.waitpid(p.*, &st, 1); // WNOHANG
            if (r == p.* or r < 0) p.* = 0;
        }
        if (p.* == 0 and free == null) free = i;
    }
    return free;
}

/// Launches or activates an application by name with /usr/bin/open (LaunchServices resolves the name). Waits up
/// to `timeout_ns` for open(1) to exit. Returns false if the app does not exist or the name is unsafe.
pub fn openApp(name: []const u8, timeout_ns: u64) bool {
    if (name.len == 0 or name.len > 200 or name[0] == '-') return false;
    for (name) |ch| if (ch < 0x20 or ch == 0x7F or ch == '/') return false;
    launched_mu.lock();
    const slot = reapLaunchedLocked();
    launched_mu.unlock();
    var fa: [256]u8 align(16) = undefined;
    if (posix_spawn_file_actions_init(&fa) != 0) return false;
    defer _ = posix_spawn_file_actions_destroy(&fa);
    if (posix_spawn_file_actions_addopen(&fa, 0, "/dev/null", 0, 0) != 0 or
        posix_spawn_file_actions_addopen(&fa, 1, "/dev/null", 1, 0) != 0 or
        posix_spawn_file_actions_addopen(&fa, 2, "/dev/null", 1, 0) != 0)
    {
        return false;
    }
    var nbuf: [256]u8 = undefined;
    @memcpy(nbuf[0..name.len], name);
    nbuf[name.len] = 0;
    const argv = [_:null]?[*:0]const u8{ "/usr/bin/open", "-a", @ptrCast(&nbuf), null };
    var pid: std.c.pid_t = 0;
    if (std.c.posix_spawn(&pid, "/usr/bin/open", @ptrCast(&fa), null, @ptrCast(&argv), @ptrCast(environ)) != 0) return false;
    const deadline = sync.now() + timeout_ns;
    while (true) {
        var status: c_int = 0;
        const r = std.c.waitpid(pid, &status, 1); // WNOHANG
        if (r == pid) return (status & 0x7f) == 0 and ((status >> 8) & 0xff) == 0;
        if (sync.now() > deadline) {
            if (slot) |idx| {
                launched_mu.lock();
                if (launched[idx] == 0) launched[idx] = pid;
                launched_mu.unlock();
            }
            return true; // still running: LaunchServices is slow, the launch is under way
        }
        sync.sleepNs(5 * std.time.ns_per_ms);
    }
}

/// Folders whose top-level bundles LaunchServices knows by name; ~/Applications is added from $HOME.
const app_dirs = [_][:0]const u8{ "/Applications", "/Applications/Utilities", "/System/Applications", "/System/Applications/Utilities" };
/// Directory entries read per listApps call across all folders, so a huge folder cannot stall the worker.
const max_app_entries = 4096;

/// Offers every installed application's name ("Calculator" for Calculator.app) to `best`. Reads directory
/// entries only (no bundle is opened) and stops after `max_app_entries`.
pub fn listApps(best: *app_name.Best) void {
    var budget: usize = max_app_entries;
    for (app_dirs) |d| scanApps(d, best, &budget);
    const home = std.c.getenv("HOME") orelse return;
    var buf: [512]u8 = undefined;
    const p = std.fmt.bufPrintSentinel(&buf, "{s}/Applications", .{std.mem.sliceTo(home, 0)}, 0) catch return;
    scanApps(p, best, &budget);
}

fn scanApps(dir: [*:0]const u8, best: *app_name.Best, budget: *usize) void {
    const d = std.c.opendir(dir) orelse return;
    defer _ = std.c.closedir(d);
    while (budget.* > 0) {
        const ent = std.c.readdir(d) orelse return;
        budget.* -= 1;
        const name = std.mem.sliceTo(&ent.name, 0);
        if (name.len > 4 and name[0] != '.' and std.mem.endsWith(u8, name, ".app")) best.consider(name[0 .. name.len - 4]);
    }
}
