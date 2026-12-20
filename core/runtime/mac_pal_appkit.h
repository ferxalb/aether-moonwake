/* Thin C11 interface over the SDK-compiled AppKit/Foundation Objective-C adapter (mac_pal_appkit.m).
 *
 * Design:
 * - Compiled against the real Apple SDK (`-fobjc-arc -Wall -Wextra -Werror`) so selector signatures,
 *   argument counts, return conventions (including struct returns on x86_64 vs arm64), `BOOL` encodings
 *   and availability guards are compiler-verified.
 * - AppKit is NOT eagerly linked into headless CLI executables: classes are resolved dynamically after
 *   AppKit is loaded, keeping headless startup free of AppKit mapping overhead.
 *
 * Ownership contract:
 * - Object pointers passed in are borrowed (`__bridge`) for the duration of the call.
 * - Returned object pointers (`mw_glass_make`, `mw_attributed_string_create`) are autoreleased in the
 *   caller's active autorelease pool; callers that store them must retain them explicitly.
 */
#ifndef MOONWAKE_MAC_PAL_APPKIT_H
#define MOONWAKE_MAC_PAL_APPKIT_H

#include <CoreGraphics/CGGeometry.h>
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/* Orders `win` front regardless of app activation state (0-arg `-[NSWindow orderFrontRegardless]`). */
void mw_window_order_front_regardless(void *win);

/* Window and view geometry (eliminates manual objc_msgSend_stret branching on x86_64). */
CGRect mw_window_frame(void *win);
void mw_window_set_frame(void *win, CGRect rect, bool display);
CGRect mw_view_frame(void *view);
CGRect mw_screen_frame(void *screen);
CGRect mw_screen_visible_frame(void *screen);
/* Dispatches SDK-typed `frame` (NSWindow/NSView/NSScreen) or `visibleFrame` (NSScreen) without manual stret casts. */
CGRect mw_object_rect(void *obj, void *sel);
CGPoint mw_event_mouse_location(void);
CGSize mw_cell_size_for_bounds(void *cell, CGRect bounds);
void mw_view_set_frame(void *view, CGRect rect);
void mw_view_scroll_point(void *view, CGPoint point);

/* Animation context and delayed selector scheduling. */
void mw_anim_begin_group(double duration_s);
void mw_anim_end_group(void);
void mw_object_perform_after_delay(void *target, void *sel, double delay_s);
void mw_object_cancel_perform(void *target, void *sel);

/* Activates `app` using `-[NSApplication activate]` on macOS 14+ with `activateIgnoringOtherApps:` fallback. */
void mw_app_activate(void *app);

/* Liquid Glass (macOS 26+) runtime-checked construction and button bezel styling. */
bool mw_glass_class_available(void);
bool mw_glass_make(double x, double y, double w, double h, double radius, void **out_root, void **out_content);
void mw_glass_style_button(void *button, bool prominent);

/* CoreAnimation fade transition and AppKit SF Symbol bounce (macOS 14+). */
void mw_layer_add_fade(void *layer, double duration_s, const char *key);
void mw_image_view_add_bounce(void *image_view);

/* Creates an autoreleased NSAttributedString with optional NSColor, NSFont and NSParagraphStyle attributes. */
void *mw_attributed_string_create(const char *utf8, size_t len, void *color, void *font, void *paragraph_style);

/* SDK-verified Objective-C BOOL subclass/delegate registration helpers (fixes `"c"` vs `"B"` encoding on arm64). */
void *mw_register_float_panel_class(void);

typedef uint8_t (*mw_do_command_cb)(void *control, void *text_view, void *cmd_sel);
bool mw_class_add_do_command(void *cls, mw_do_command_cb cb);

/* Authoritative `@encode(BOOL)` strings from the Apple SDK for the target architecture. */
const char *mw_encode_objc_bool(void);
const char *mw_encode_bool_noarg(void);
const char *mw_encode_do_command(void);

/* Authoritative SDK enum constants (verified against headers at compile time). */
intptr_t mw_const_ns_bezel_glass(void);
intptr_t mw_const_ns_border_capsule(void);
intptr_t mw_const_ns_glass_style_regular(void);

#ifdef __cplusplus
}
#endif

#endif
