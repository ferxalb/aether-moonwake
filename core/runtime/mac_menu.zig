//! Main-thread AppKit entry point for the Finder-launched bundle.
const Id = ?*anyopaque;
const Z = [*:0]const u8;
extern "c" fn dlopen(path: Z, flags: c_int) Id;
extern "c" fn objc_getClass(name: Z) Id;
extern "c" fn sel_registerName(name: Z) Id;
extern "c" fn objc_msgSend() void;
extern "c" fn objc_autoreleasePoolPush() Id;
extern "c" fn objc_autoreleasePoolPop(pool: Id) void;

fn get(obj: Id, selector: Z) Id {
    const send: *const fn (Id, Id) callconv(.c) Id = @ptrCast(&objc_msgSend);
    return send(obj, sel_registerName(selector));
}

fn set(obj: Id, selector: Z, value: Id) void {
    const send: *const fn (Id, Id, Id) callconv(.c) void = @ptrCast(&objc_msgSend);
    send(obj, sel_registerName(selector), value);
}

fn string(value: Z) Id {
    const send: *const fn (Id, Id, Z) callconv(.c) Id = @ptrCast(&objc_msgSend);
    return send(objc_getClass("NSString"), sel_registerName("stringWithUTF8String:"), value);
}

pub fn run() u8 {
    // Keep AppKit out of headless startup. The framework stays loaded until exit.
    const rtld_now = 2;
    _ = dlopen("/System/Library/Frameworks/AppKit.framework/AppKit", rtld_now) orelse return 3;
    const pool = objc_autoreleasePoolPush();
    defer objc_autoreleasePoolPop(pool);
    const app = get(objc_getClass("NSApplication"), "sharedApplication") orelse return 3;
    const named: *const fn (Id, Id, Id) callconv(.c) Id = @ptrCast(&objc_msgSend);
    const image = named(objc_getClass("NSImage"), sel_registerName("imageNamed:"), string("MoonwakeTemplate")) orelse return 3;
    const bar = get(objc_getClass("NSStatusBar"), "systemStatusBar");
    const create: *const fn (Id, Id, f64) callconv(.c) Id = @ptrCast(&objc_msgSend);
    const square_length = -2.0;
    const item = create(bar, sel_registerName("statusItemWithLength:"), square_length) orelse return 3;
    const button = get(item, "button") orelse return 3;
    set(button, "setImage:", image);
    set(button, "setToolTip:", string("AETHER Moonwake"));
    const menu = get(objc_getClass("NSMenu"), "new") orelse return 3;
    const add: *const fn (Id, Id, Id, Id, Id) callconv(.c) Id = @ptrCast(&objc_msgSend);
    const quit = add(menu, sel_registerName("addItemWithTitle:action:keyEquivalent:"), string("Quit Moonwake"), sel_registerName("terminate:"), string("q")) orelse return 3;
    set(quit, "setTarget:", app);
    set(item, "setMenu:", menu);
    const invoke: *const fn (Id, Id) callconv(.c) void = @ptrCast(&objc_msgSend);
    invoke(app, sel_registerName("run"));
    return 0;
}
