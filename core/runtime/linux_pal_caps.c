/*
 * Session capability probe: X11 extensions, AT-SPI 2 bus, XDG Desktop Portal interfaces and PipeWire runtime.
 * Compiled only into the Linux runtime (never part of sans-I/O libmoonwake_core.a).
 */
#include "linux_pal_internal.h"
#include <dbus/dbus.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

/* Upper bound on each blocking portal property query, in milliseconds. */
#define ODL_PORTAL_TIMEOUT_MS 300

static int dbus_has_name(DBusConnection *conn, const char *name) {
    if (!conn || !name) return 0;
    DBusError err;
    dbus_error_init(&err);
    dbus_bool_t has = dbus_bus_name_has_owner(conn, name, &err);
    if (dbus_error_is_set(&err)) {
        dbus_error_free(&err);
        return 0;
    }
    return has ? 1 : 0;
}

static int dbus_portal_has_iface(DBusConnection *conn, const char *iface) {
    if (!conn || !iface) return 0;
    DBusMessage *msg = dbus_message_new_method_call(
        "org.freedesktop.portal.Desktop",
        "/org/freedesktop/portal/desktop",
        "org.freedesktop.DBus.Properties",
        "Get"
    );
    if (!msg) return 0;
    const char *prop = "version";
    if (!dbus_message_append_args(msg, DBUS_TYPE_STRING, &iface, DBUS_TYPE_STRING, &prop, DBUS_TYPE_INVALID)) {
        dbus_message_unref(msg);
        return 0;
    }
    DBusError err;
    dbus_error_init(&err);
    DBusMessage *reply = dbus_connection_send_with_reply_and_block(conn, msg, ODL_PORTAL_TIMEOUT_MS, &err);
    dbus_message_unref(msg);
    if (dbus_error_is_set(&err)) {
        dbus_error_free(&err);
        if (reply) dbus_message_unref(reply);
        return 0;
    }
    int ok = (reply != NULL && dbus_message_get_type(reply) == DBUS_MESSAGE_TYPE_METHOD_RETURN);
    if (reply) dbus_message_unref(reply);
    return ok;
}

static uint32_t session_type(void) {
    const char *wl = getenv("WAYLAND_DISPLAY");
    const char *disp = getenv("DISPLAY");
    const char *stype = getenv("XDG_SESSION_TYPE");
    int has_wl = (wl && wl[0] != '\0');
    int has_x = (disp && disp[0] != '\0');
    if (has_wl && has_x) return ODL_SESSION_XWAYLAND;
    if (has_wl || (stype && strcmp(stype, "wayland") == 0)) return ODL_SESSION_WAYLAND;
    if (has_x || (stype && strcmp(stype, "x11") == 0)) return ODL_SESSION_X11;
    return ODL_SESSION_HEADLESS;
}

static void probe_x11(odl_caps *out) {
    odl_x11 *x11 = odl_x11_open(0);
    if (!x11) return;
    out->x11_available = 1;
    out->xdamage = (uint8_t)x11->has_damage;
    out->xcomposite = (uint8_t)x11->has_composite;
    out->xtest = (uint8_t)x11->has_xtest;
    out->xshape = (uint8_t)x11->has_shape;
    odl_x11_close(x11);
}

static void probe_dbus(odl_caps *out) {
    DBusError err;
    dbus_error_init(&err);
    DBusConnection *bus = dbus_bus_get(DBUS_BUS_SESSION, &err);
    if (dbus_error_is_set(&err)) {
        dbus_error_free(&err);
        bus = NULL;
    }
    if (!bus) return;
    out->atspi_bus = (uint8_t)dbus_has_name(bus, "org.a11y.Bus");
    out->atspi_events = out->atspi_bus;
    out->portal_desktop = (uint8_t)dbus_has_name(bus, "org.freedesktop.portal.Desktop");
    if (out->portal_desktop) {
        out->portal_screencast = (uint8_t)dbus_portal_has_iface(bus, "org.freedesktop.portal.ScreenCast");
        out->portal_remote_desktop = (uint8_t)dbus_portal_has_iface(bus, "org.freedesktop.portal.RemoteDesktop");
        out->portal_screenshot = (uint8_t)dbus_portal_has_iface(bus, "org.freedesktop.portal.Screenshot");
    }
    dbus_connection_unref(bus);
}

static void probe_pipewire(odl_caps *out) {
    const char *xdg_rt = getenv("XDG_RUNTIME_DIR");
    if (!xdg_rt || !xdg_rt[0]) return;
    char pw_path[256];
    int n = snprintf(pw_path, sizeof(pw_path), "%s/pipewire-0", xdg_rt);
    if (n < 0 || (size_t)n >= sizeof(pw_path)) return; /* a truncated path would name a different file */
    if (access(pw_path, F_OK) == 0) out->pipewire_runtime = 1;
}

void odl_probe_capabilities(odl_caps *out) {
    if (!out) return;
    memset(out, 0, sizeof(*out));
    out->session_type = session_type();
    probe_x11(out);
    probe_dbus(out);
    probe_pipewire(out);
}
