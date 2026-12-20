//! Non-secret defaults shared by the menu and newly launched CLI processes.
const std = @import("std");
const cf = @import("cf.zig");
const prefs_domain = @import("prefs_domain.zig");
const Ref = cf.CFStringRef;

pub const models = [_][:0]const u8{ "gpt-6.2-sol", "gpt-6.3-astra", "gpt-6.1-terra", "gpt-6-luna" };
pub const model_labels = [_][:0]const u8{
    "GPT-6.2 Sol (Balanced)",
    "GPT-6.3 Astra (Flagship)",
    "GPT-6.1 Terra (Fast)",
    "GPT-6 Luna (Lightweight)",
};
pub const model_short = [_][:0]const u8{ "Sol", "Astra", "Terra", "Luna" };
pub const efforts = [_][:0]const u8{ "low", "medium", "high", "xhigh", "max", "none" };
pub const effort_labels = [_][:0]const u8{ "Low", "Medium", "High", "XHigh", "Max", "None" };

/// Native OpenAI real-time streaming transcription model (lowest latency, highest accuracy).
pub const voice_model: [:0]const u8 = "gpt-live-transcribe";

pub const Choice = struct {
    model: usize = 0,
    effort: usize = 0,

    pub fn supportsNone(model_idx: usize) bool {
        return model_idx >= 2 and model_idx < models.len;
    }

    pub fn valid(self: Choice) bool {
        return self.model < models.len and self.effort < efforts.len and
            (supportsNone(self.model) or !std.mem.eql(u8, efforts[self.effort], "none"));
    }

    pub fn normalized(self: Choice) Choice {
        var c = self;
        if (c.model >= models.len) c.model = 0;
        if (c.effort >= efforts.len) c.effort = 0;
        if (!supportsNone(c.model) and std.mem.eql(u8, efforts[c.effort], "none")) c.effort = 0;
        return c;
    }

    pub fn effortOption(self: Choice) ?[]const u8 {
        const c = self.normalized();
        const e = efforts[c.effort];
        return if (std.mem.eql(u8, e, "none")) null else e;
    }

    pub fn badge(self: Choice, out: []u8) [:0]const u8 {
        if (out.len < 2) return "Sol · low";
        const c = self.normalized();
        const s = std.fmt.bufPrint(out[0 .. out.len - 1], "{s} · {s}", .{ model_short[c.model], efforts[c.effort] }) catch return "Sol · low";
        out[s.len] = 0;
        return out[0..s.len :0];
    }
};

extern "c" fn CFPreferencesCopyAppValue(key: Ref, domain: Ref) ?cf.CFTypeRef;
extern "c" fn CFPreferencesSetAppValue(key: Ref, value: Ref, domain: Ref) void;
extern "c" fn CFPreferencesAppSynchronize(domain: Ref) cf.Boolean;

fn parse(value: []const u8) Choice {
    const split = std.mem.indexOfScalar(u8, value, '/') orelse return .{};
    for (models, 0..) |model, i| {
        if (!std.mem.eql(u8, model, value[0..split])) continue;
        for (efforts, 0..) |effort, j| {
            const choice: Choice = .{ .model = i, .effort = j };
            if (choice.valid() and std.mem.eql(u8, effort, value[split + 1 ..])) return choice;
        }
    }
    return .{};
}

const setting = "OpenAIModelAndEffort";

pub fn load() Choice {
    const domain = cf.str(prefs_domain.name()) orelse return .{};
    defer cf.CFRelease(domain);
    const key = cf.str(setting) orelse return .{};
    defer cf.CFRelease(key);
    const value = CFPreferencesCopyAppValue(key, domain) orelse return .{};
    defer cf.CFRelease(value);
    var buf: [64]u8 = undefined;
    return parse(cf.toUtf8(value, &buf));
}

pub fn save(choice: Choice) bool {
    if (!choice.valid()) return false;
    const domain = cf.str(prefs_domain.name()) orelse return false;
    defer cf.CFRelease(domain);
    const key = cf.str(setting) orelse return false;
    defer cf.CFRelease(key);
    var buf: [64]u8 = undefined;
    const pair = std.fmt.bufPrint(&buf, "{s}/{s}", .{ models[choice.model], efforts[choice.effort] }) catch return false;
    const value = cf.str(pair) orelse return false;
    defer cf.CFRelease(value);
    CFPreferencesSetAppValue(key, value, domain);
    return CFPreferencesAppSynchronize(domain) != 0;
}

pub fn apply(flags: anytype) void {
    const choice = if (@import("builtin").os.tag == .macos) load() else Choice{};
    resolve(flags, choice);
}

fn resolve(flags: anytype, choice: Choice) void {
    if (flags.model.len == 0) flags.model = models[choice.model];
    const explicit = flags.effort orelse return;
    if (explicit.len != 0) return;
    const saved = efforts[choice.effort];
    const supports_none = std.mem.eql(u8, flags.model, models[2]) or std.mem.eql(u8, flags.model, models[3]);
    flags.effort = if (!supports_none and std.mem.eql(u8, saved, "none")) "low" else saved;
}

pub fn validKey(key: []const u8) bool {
    if (key.len < 20 or key.len > 256 or !std.mem.startsWith(u8, key, "sk-")) return false;
    for (key) |c| if (c < 33 or c > 126) return false;
    return true;
}

test "only known model and reasoning pairs survive preference loading" {
    const expect = std.testing.expect;
    try expect(parse("gpt-6.3-astra/max").effort == 4);
    try expect(parse("gpt-6-luna/none").effort == 5);
    try expect(parse("gpt-6.3-astra/none").model == 0);
    try expect(parse("unknown/high").effort == 0);
    try expect(parse("gpt-6.1-terra/bad").model == 0);
    try expect(!(Choice{ .model = models.len }).valid());
    try expect(!(Choice{ .effort = efforts.len }).valid());
}

test "secure field validates the entire key against the runtime buffer" {
    var buf: [257]u8 = @splat('a');
    @memcpy(buf[0..3], "sk-");
    try std.testing.expect(validKey(buf[0..256]));
    try std.testing.expect(!validKey(&buf));
    try std.testing.expect(!validKey(buf[0..19]));
    buf[12] = '\n';
    try std.testing.expect(!validKey(buf[0..20]));
}

test "explicit options override defaults without carrying none to Astra" {
    var flags = struct { model: []const u8 = "", effort: ?[]const u8 = "" }{};
    const choice = parse("gpt-6-luna/none");
    resolve(&flags, choice);
    try std.testing.expectEqualStrings("gpt-6-luna", flags.model);
    try std.testing.expectEqualStrings("none", flags.effort.?);
    flags = .{ .model = "gpt-6.3-astra" };
    resolve(&flags, choice);
    try std.testing.expectEqualStrings("low", flags.effort.?);
    flags = .{ .effort = "max" };
    resolve(&flags, choice);
    try std.testing.expectEqualStrings("max", flags.effort.?);

    var badge_buf: [48]u8 = undefined;
    try std.testing.expectEqualStrings("Astra · low", (Choice{ .model = 1, .effort = 5 }).badge(&badge_buf));
    try std.testing.expect((Choice{ .model = 3, .effort = 5 }).effortOption() == null);
    try std.testing.expectEqualStrings("low", (Choice{ .model = 0, .effort = 5 }).effortOption().?);
}
