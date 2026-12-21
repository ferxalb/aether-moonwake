/* Thin ARC-enabled Objective-C adapter for fragile AppKit/Foundation calls (see mac_pal_appkit.h).
 * Compiled against the real Apple SDK with `-fobjc-arc -Wall -Wextra -Werror`.
 *
 * AppKit classes are looked up lazily via `objc_getClass` rather than direct class symbols,
 * so linking this object into `moonwake` does NOT map AppKit during headless CLI commands.
 * Typed casts to SDK classes verify every selector signature, argument count, return type
 * (including struct returns) and availability guard at compile time.
 */
#if !__has_feature(objc_arc)
#error "mac_pal_appkit.m must be compiled with -fobjc-arc"
#endif

#include "mac_pal_appkit.h"

#import <AppKit/AppKit.h>
#import <Foundation/Foundation.h>
#import <QuartzCore/QuartzCore.h>
#import <objc/runtime.h>

/* Liquid Glass symbols (NSGlassEffectView, NSBezelStyleGlass, NSButton.borderShape) ship together in the
 * macOS 26 SDK. Detect the SDK by header presence: `__MAC_OS_X_VERSION_MAX_ALLOWED` and `__MAC_26_0` come
 * from the toolchain's bundled libc headers and do not reflect the framework headers in use. `@available`
 * still guards the runtime OS version. */
#if __has_include(<AppKit/NSGlassEffectView.h>)
#define MW_SDK_HAS_LIQUID_GLASS 1
#else
#define MW_SDK_HAS_LIQUID_GLASS 0
#endif

static void *mw_autorelease_out(id obj) {
    if (obj == nil) {
        return NULL;
    }
    __autoreleasing id auto_obj = obj;
    return (__bridge void *)auto_obj;
}

static mw_do_command_cb g_do_command_cb = NULL;

static BOOL mw_can_become_key_imp(id self, SEL _cmd) {
    (void)self;
    (void)_cmd;
    return YES;
}

static BOOL mw_do_command_imp(id self, SEL _cmd, NSControl *control, NSTextView *textView, SEL commandSelector) {
    (void)self;
    (void)_cmd;
    if (g_do_command_cb == NULL) {
        return NO;
    }
    return g_do_command_cb((__bridge void *)control, (__bridge void *)textView, (void *)commandSelector) != 0 ? YES : NO;
}

void mw_window_order_front_regardless(void *win) {
    if (win == NULL) {
        return;
    }
    [(__bridge NSWindow *)win orderFrontRegardless];
}

CGRect mw_window_frame(void *win) {
    if (win == NULL) {
        return CGRectZero;
    }
    return [(__bridge NSWindow *)win frame];
}

void mw_window_set_frame(void *win, CGRect rect, bool display) {
    if (win == NULL) {
        return;
    }
    [(__bridge NSWindow *)win setFrame:rect display:(display ? YES : NO)];
}

CGRect mw_view_frame(void *view) {
    if (view == NULL) {
        return CGRectZero;
    }
    return [(__bridge NSView *)view frame];
}

CGRect mw_screen_frame(void *screen) {
    if (screen == NULL) {
        return CGRectZero;
    }
    return [(__bridge NSScreen *)screen frame];
}

CGRect mw_screen_visible_frame(void *screen) {
    if (screen == NULL) {
        return CGRectZero;
    }
    return [(__bridge NSScreen *)screen visibleFrame];
}

CGRect mw_object_rect(void *obj, void *sel) {
    if (obj == NULL || sel == NULL) {
        return CGRectZero;
    }
    id ns_obj = (__bridge id)obj;
    SEL s = (SEL)sel;
    if (s == @selector(visibleFrame)) {
        Class screen_cls = objc_getClass("NSScreen");
        if (screen_cls != Nil && [ns_obj isKindOfClass:screen_cls]) {
            return [(__bridge NSScreen *)obj visibleFrame];
        }
        return CGRectZero;
    }
    Class win_cls = objc_getClass("NSWindow");
    if (win_cls != Nil && [ns_obj isKindOfClass:win_cls]) {
        return [(__bridge NSWindow *)obj frame];
    }
    Class view_cls = objc_getClass("NSView");
    if (view_cls != Nil && [ns_obj isKindOfClass:view_cls]) {
        return [(__bridge NSView *)obj frame];
    }
    Class screen_cls = objc_getClass("NSScreen");
    if (screen_cls != Nil && [ns_obj isKindOfClass:screen_cls]) {
        return [(__bridge NSScreen *)obj frame];
    }
    return CGRectZero;
}

CGPoint mw_event_mouse_location(void) {
    Class cls = objc_getClass("NSEvent");
    if (cls == Nil) {
        return CGPointZero;
    }
    return [cls mouseLocation];
}

CGSize mw_cell_size_for_bounds(void *cell, CGRect bounds) {
    if (cell == NULL) {
        return CGSizeZero;
    }
    return [(__bridge NSCell *)cell cellSizeForBounds:bounds];
}

void mw_view_set_frame(void *view, CGRect rect) {
    if (view == NULL) {
        return;
    }
    [(__bridge NSView *)view setFrame:rect];
}

void mw_view_scroll_point(void *view, CGPoint point) {
    if (view == NULL) {
        return;
    }
    [(__bridge NSView *)view scrollPoint:point];
}

@protocol MWAnimationContextClass
+ (NSAnimationContext *)currentContext;
@end

void mw_anim_begin_group(double duration_s) {
    Class cls = objc_getClass("NSAnimationContext");
    if (cls == Nil) {
        return;
    }
    [cls beginGrouping];
    NSAnimationContext *cur = [(id<MWAnimationContextClass>)cls currentContext];
    cur.duration = duration_s;
}

void mw_anim_end_group(void) {
    Class cls = objc_getClass("NSAnimationContext");
    if (cls == Nil) {
        return;
    }
    [cls endGrouping];
}

void mw_object_perform_after_delay(void *target, void *sel, double delay_s) {
    if (target == NULL || sel == NULL) {
        return;
    }
    [(__bridge NSObject *)target performSelector:(SEL)sel withObject:nil afterDelay:delay_s];
}

void mw_object_cancel_perform(void *target, void *sel) {
    if (target == NULL || sel == NULL) {
        return;
    }
    Class cls = objc_getClass("NSObject");
    if (cls == Nil) {
        return;
    }
    [cls cancelPreviousPerformRequestsWithTarget:(__bridge id)target selector:(SEL)sel object:nil];
}

void mw_app_activate(void *app) {
    if (app == NULL) {
        return;
    }
    NSApplication *ns_app = (__bridge NSApplication *)app;
    if (@available(macOS 14.0, *)) {
        [ns_app activate];
    } else {
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
        [ns_app activateIgnoringOtherApps:YES];
#pragma clang diagnostic pop
    }
}

bool mw_glass_class_available(void) {
    return objc_getClass("NSGlassEffectView") != Nil;
}

bool mw_glass_make(double x, double y, double w, double h, double radius, void **out_root, void **out_content) {
    if (out_root == NULL || out_content == NULL) {
        return false;
    }
#if MW_SDK_HAS_LIQUID_GLASS
    if (@available(macOS 26.0, *)) {
        Class glass_cls = objc_getClass("NSGlassEffectView");
        Class view_cls = objc_getClass("NSView");
        if (glass_cls == Nil || view_cls == Nil) {
            return false;
        }
        NSRect frame = NSMakeRect(x, y, w, h);
        NSGlassEffectView *glass = [[glass_cls alloc] initWithFrame:frame];
        NSView *content = [[view_cls alloc] initWithFrame:NSMakeRect(0, 0, w, h)];
        if (glass == nil || content == nil) {
            return false;
        }
        content.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
        glass.contentView = content;
        glass.cornerRadius = radius;
        if ([glass respondsToSelector:@selector(setStyle:)]) {
            glass.style = NSGlassEffectViewStyleRegular;
        }
        /* Return autoreleased pointers matching mac_objc.zig's convention (caller adds root to window). */
        *out_root = mw_autorelease_out(glass);
        *out_content = mw_autorelease_out(content);
        return true;
    }
#else
    (void)x;
    (void)y;
    (void)w;
    (void)h;
    (void)radius;
#endif
    return false;
}

void mw_glass_style_button(void *button, bool prominent) {
    if (button == NULL) {
        return;
    }
    NSButton *btn = (__bridge NSButton *)button;
#if MW_SDK_HAS_LIQUID_GLASS
    if (@available(macOS 26.0, *)) {
        if (mw_glass_class_available() && [btn respondsToSelector:@selector(setBorderShape:)]) {
            btn.bezelStyle = NSBezelStyleGlass;
            btn.borderShape = NSControlBorderShapeCapsule;
        } else {
            btn.bezelStyle = NSBezelStyleRounded;
        }
    } else {
        btn.bezelStyle = NSBezelStyleRounded;
    }
#else
    btn.bezelStyle = NSBezelStyleRounded;
#endif
    if (prominent) {
        Class color_cls = objc_getClass("NSColor");
        if (color_cls != Nil) {
            btn.bezelColor = [color_cls controlAccentColor];
        }
    }
}

void mw_layer_add_fade(void *layer, double duration_s, const char *key) {
    if (layer == NULL) {
        return;
    }
    Class tr_cls = objc_getClass("CATransition");
    if (tr_cls == Nil) {
        return;
    }
    CATransition *tr = [tr_cls animation];
    if (tr == nil) {
        return;
    }
    tr.type = @"fade";
    tr.duration = duration_s;
    Class str_cls = objc_getClass("NSString");
    NSString *ns_key = (key != NULL && str_cls != Nil) ? [str_cls stringWithUTF8String:key] : @"mode";
    [(__bridge CALayer *)layer addAnimation:tr forKey:ns_key];
}

void mw_image_view_add_bounce(void *image_view) {
    if (image_view == NULL) {
        return;
    }
    if (@available(macOS 14.0, *)) {
        Class eff_cls = objc_getClass("NSSymbolBounceEffect");
        NSImageView *iv = (__bridge NSImageView *)image_view;
        if (eff_cls == Nil || ![eff_cls respondsToSelector:@selector(effect)] || ![iv respondsToSelector:@selector(addSymbolEffect:)]) {
            return;
        }
        [iv addSymbolEffect:[eff_cls effect]];
    }
}

void *mw_attributed_string_create(const char *utf8, size_t len, void *color, void *font, void *paragraph_style) {
    if (utf8 == NULL) {
        return NULL;
    }
    Class str_cls = objc_getClass("NSString");
    Class attr_cls = objc_getClass("NSAttributedString");
    Class dict_cls = objc_getClass("NSMutableDictionary");
    if (str_cls == Nil || attr_cls == Nil || dict_cls == Nil) {
        return NULL;
    }
    NSString *text = [[str_cls alloc] initWithBytes:utf8 length:len encoding:NSUTF8StringEncoding];
    if (text == nil) {
        return NULL;
    }
    NSMutableDictionary *attrs = [dict_cls dictionaryWithCapacity:3];
    if (color != NULL) {
        attrs[@"NSColor"] = (__bridge id)color;
    }
    if (font != NULL) {
        attrs[@"NSFont"] = (__bridge id)font;
    }
    if (paragraph_style != NULL) {
        attrs[@"NSParagraphStyle"] = (__bridge id)paragraph_style;
    }
    NSAttributedString *out = [[attr_cls alloc] initWithString:text attributes:attrs];
    return mw_autorelease_out(out);
}

void *mw_register_float_panel_class(void) {
    Class existing = objc_getClass("MoonwakeFloatPanel");
    if (existing != Nil) {
        return (__bridge void *)existing;
    }
    Class base = objc_getClass("NSPanel");
    if (base == Nil) {
        return NULL;
    }
    Class cls = objc_allocateClassPair(base, "MoonwakeFloatPanel", 0);
    if (cls == Nil) {
        return NULL;
    }
    if (!class_addMethod(cls, @selector(canBecomeKeyWindow), (IMP)mw_can_become_key_imp, mw_encode_bool_noarg())) {
        objc_disposeClassPair(cls);
        return NULL;
    }
    objc_registerClassPair(cls);
    return (__bridge void *)cls;
}

bool mw_class_add_do_command(void *cls, mw_do_command_cb cb) {
    if (cls == NULL || cb == NULL) {
        return false;
    }
    g_do_command_cb = cb;
    return class_addMethod(
               (__bridge Class)cls,
               @selector(control:textView:doCommandBySelector:),
               (IMP)mw_do_command_imp,
               mw_encode_do_command()) != NO;
}

const char *mw_encode_objc_bool(void) {
    return @encode(BOOL);
}

const char *mw_encode_bool_noarg(void) {
    /* On arm64 macOS BOOL is `_Bool` ("B"); on x86_64 macOS BOOL is `signed char` ("c"). */
    return @encode(BOOL)[0] == 'B' ? "B@:" : "c@:";
}

const char *mw_encode_do_command(void) {
    return @encode(BOOL)[0] == 'B' ? "B@:@@:" : "c@:@@:";
}

intptr_t mw_const_ns_bezel_glass(void) {
#if MW_SDK_HAS_LIQUID_GLASS
    if (@available(macOS 26.0, *)) {
        return (intptr_t)NSBezelStyleGlass;
    }
#endif
    return 16;
}

intptr_t mw_const_ns_border_capsule(void) {
#if MW_SDK_HAS_LIQUID_GLASS
    if (@available(macOS 26.0, *)) {
        return (intptr_t)NSControlBorderShapeCapsule;
    }
#endif
    return 1;
}

intptr_t mw_const_ns_glass_style_regular(void) {
#if MW_SDK_HAS_LIQUID_GLASS
    if (@available(macOS 26.0, *)) {
        return (intptr_t)NSGlassEffectViewStyleRegular;
    }
#endif
    return 0;
}
