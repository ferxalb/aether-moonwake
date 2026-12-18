/*
 * Bounded multi-window AT-SPI 2 snapshot: window selection and priority, canonical X11 window lookup, and
 * per-window walks. Runs on the AX worker thread. Compiled only into the Linux runtime.
 */
#include "linux_pal_ax.h"
#include <X11/Xatom.h>
#include <string.h>

/* Candidate windows considered before the best win_cap are walked. */
#define ODL_MAX_CANDS (ODL_MAX_TRACKED_WINS * 2)
/* Most _NET_CLIENT_LIST entries read per lookup. */
#define ODL_MAX_CLIENT_LIST 1024

typedef struct {
    AtspiAccessible *win; /* owned reference */
    int32_t pid;
    int active;
    int priority;
    char app[64];
    char title[128];
    int win_index;
} cand_win;

/* Selection inputs shared by every window of one snapshot. */
typedef struct {
    int32_t target_pid;
    const char *target_title; /* NULL or "" when absent */
    int32_t matched_title_pid;
} cand_filter;

static void drop_error(GError **err) {
    if (*err) { g_error_free(*err); *err = NULL; }
}

/* Canonical X11 Window XID and screen origin for (pid, title) via _NET_CLIENT_LIST, skipping XIDs in use. */
static int find_x11_window(
    odl_ax *a, int32_t pid, const char *title,
    const uint64_t *used_xids, size_t n_used,
    int *ox, int *oy, uint64_t *out_xwin
) {
    *out_xwin = 0;
    if (!a->xd) {
        XInitThreads();
        XSetErrorHandler(odl_x11_ignore_errors);
        a->xd = XOpenDisplay(NULL);
        if (!a->xd) return 0;
    }
    Display *d = a->xd;
    Window root = DefaultRootWindow(d);
    Atom list = XInternAtom(d, "_NET_CLIENT_LIST", True);
    Atom apid = XInternAtom(d, "_NET_WM_PID", True);
    Atom aname = XInternAtom(d, "_NET_WM_NAME", True);
    Atom utf8 = XInternAtom(d, "UTF8_STRING", True);
    if (list == None) return 0;
    Atom type = None; int fmt = 0; unsigned long n = 0, left = 0; unsigned char *data = NULL;
    if (XGetWindowProperty(d, root, list, 0, ODL_MAX_CLIENT_LIST, False, XA_WINDOW, &type, &fmt, &n, &left, &data) != Success || !data) return 0;
    if (type != XA_WINDOW || fmt != 32) { XFree(data); return 0; }
    Window *ws = (Window *)data;
    int found = 0, best = -1;
    for (unsigned long i = 0; i < n; i++) {
        int already = 0;
        for (size_t u = 0; u < n_used; u++) {
            if (used_xids[u] == (uint64_t)ws[i]) { already = 1; break; }
        }
        if (already) continue;
        if (odl_window_pid(d, apid, ws[i]) != pid) continue;
        int score = 1;
        if (title && title[0]) {
            char tbuf[128];
            uint8_t tlen = 0;
            odl_window_title(d, aname, utf8, ws[i], tbuf, &tlen, sizeof(tbuf) - 1);
            tbuf[tlen] = '\0';
            if (tlen > 0) {
                if (strcmp(tbuf, title) == 0) score = 3;
                else if (strstr(tbuf, title) != NULL || strstr(title, tbuf) != NULL) score = 2;
            }
        }
        if (score > best) {
            Window child = None; int x = 0, y = 0;
            if (XTranslateCoordinates(d, ws[i], root, 0, 0, &x, &y, &child)) {
                *ox = x; *oy = y; *out_xwin = (uint64_t)ws[i]; best = score; found = 1;
            }
        }
    }
    XFree(data);
    return found;
}

/* PID of the first application owning a window whose name contains title, or 0. */
static int32_t find_title_pid(AtspiAccessible *desktop, gint n_apps, const char *title) {
    GError *err = NULL;
    int32_t matched = 0;
    for (gint i = 0; i < n_apps && matched == 0; i++) {
        AtspiAccessible *app = atspi_accessible_get_child_at_index(desktop, i, &err);
        if (err) { drop_error(&err); continue; }
        if (!app) continue;
        gint app_pid = (gint)atspi_accessible_get_process_id(app, &err);
        if (err) { drop_error(&err); app_pid = 0; }
        gint n_wins = atspi_accessible_get_child_count(app, &err);
        if (err) { drop_error(&err); n_wins = 0; }
        for (gint j = 0; j < n_wins && matched == 0; j++) {
            AtspiAccessible *win = atspi_accessible_get_child_at_index(app, j, &err);
            if (err) { drop_error(&err); continue; }
            if (!win) continue;
            gchar *wtitle = atspi_accessible_get_name(win, &err);
            drop_error(&err);
            if (wtitle && strstr(wtitle, title) != NULL) matched = app_pid;
            if (wtitle) g_free(wtitle);
            g_object_unref(win);
        }
        g_object_unref(app);
    }
    return matched;
}

/* Priority of a window under the filter, or 0 to skip it. Higher is walked first:
 * 5 title match, 4 active window of the target PID, 3 other window of the target app, 2 active, 1 showing. */
static int window_priority(const cand_filter *f, int32_t app_pid, const char *wtitle, int is_active, int is_showing) {
    int has_title = (f->target_title && f->target_title[0]);
    int has_filter = (f->target_pid > 0) || has_title;
    if (!has_filter) return (is_active || is_showing) ? (is_active ? 2 : 1) : 0;
    int title_match = (has_title && wtitle && strstr(wtitle, f->target_title) != NULL) ? 1 : 0;
    if (f->target_pid > 0) {
        if (app_pid != f->target_pid) return 0;
        if (!has_title) return is_active ? 4 : 3;
        if (title_match) return 5;
        return (is_showing || is_active) ? 3 : 0;
    }
    if (title_match) return 5;
    if (f->matched_title_pid > 0 && app_pid == f->matched_title_pid && is_showing) return 3;
    return 0;
}

/* Keeps the ODL_MAX_CANDS highest-priority windows; on a full set, replaces the lowest only if prio is higher. */
static void add_candidate(cand_win *cands, size_t *n_cands, AtspiAccessible *win, int32_t pid, int is_active,
                          int prio, int win_index, const char *app, const char *title) {
    size_t dst = *n_cands;
    if (*n_cands < ODL_MAX_CANDS) {
        (*n_cands)++;
    } else {
        size_t worst = 0;
        for (size_t k = 1; k < ODL_MAX_CANDS; k++) {
            if (cands[k].priority < cands[worst].priority) worst = k;
        }
        if (prio <= cands[worst].priority) return;
        if (cands[worst].win) g_object_unref(cands[worst].win);
        dst = worst;
    }
    cand_win *cw = &cands[dst];
    memset(cw, 0, sizeof(*cw));
    cw->win = win;
    g_object_ref(cw->win);
    cw->pid = pid;
    cw->active = is_active;
    cw->priority = prio;
    cw->win_index = win_index;
    if (app) strncpy(cw->app, app, sizeof(cw->app) - 1);
    if (title) strncpy(cw->title, title, sizeof(cw->title) - 1);
}

static void window_state(AtspiAccessible *win, int *is_active, int *is_showing) {
    *is_active = 0;
    *is_showing = 1;
    AtspiStateSet *ss = atspi_accessible_get_state_set(win);
    if (!ss) return;
    if (atspi_state_set_contains(ss, ATSPI_STATE_ACTIVE)) *is_active = 1;
    if (!atspi_state_set_contains(ss, ATSPI_STATE_SHOWING) &&
        !atspi_state_set_contains(ss, ATSPI_STATE_VISIBLE)) *is_showing = 0;
    g_object_unref(ss);
}

static size_t collect_candidates(AtspiAccessible *desktop, gint n_apps, const cand_filter *f, cand_win *cands) {
    GError *err = NULL;
    size_t n_cands = 0;
    for (gint i = 0; i < n_apps; i++) {
        AtspiAccessible *app = atspi_accessible_get_child_at_index(desktop, i, &err);
        if (err) { drop_error(&err); continue; }
        if (!app) continue;
        gint app_pid = (gint)atspi_accessible_get_process_id(app, &err);
        if (err) { drop_error(&err); app_pid = 0; }
        gchar *aname = atspi_accessible_get_name(app, &err);
        drop_error(&err);
        gint n_wins = atspi_accessible_get_child_count(app, &err);
        if (err) { drop_error(&err); n_wins = 0; }
        for (gint j = 0; j < n_wins; j++) {
            AtspiAccessible *win = atspi_accessible_get_child_at_index(app, j, &err);
            if (err) { drop_error(&err); continue; }
            if (!win) continue;
            gchar *wtitle = atspi_accessible_get_name(win, &err);
            drop_error(&err);
            int is_active = 0, is_showing = 1;
            window_state(win, &is_active, &is_showing);
            int prio = window_priority(f, app_pid, wtitle, is_active, is_showing);
            if (prio > 0) add_candidate(cands, &n_cands, win, app_pid, is_active, prio, (int)j, aname, wtitle);
            if (wtitle) g_free(wtitle);
            g_object_unref(win);
        }
        if (aname) g_free(aname);
        g_object_unref(app);
    }
    return n_cands;
}

/* Stable insertion sort by priority, descending; equal priorities keep discovery order. */
static void sort_candidates(cand_win *cands, size_t n) {
    for (size_t i = 1; i < n; i++) {
        cand_win cur = cands[i];
        size_t j = i;
        while (j > 0 && cands[j - 1].priority < cur.priority) {
            cands[j] = cands[j - 1];
            j--;
        }
        cands[j] = cur;
    }
}

/* Bounded multi-window AT-SPI 2 snapshot:
 * - If target_pid > 0 or target_title is non-empty: captures matching windows plus sibling dialogs and
 *   file choosers of the same application PID.
 * - Otherwise: captures up to win_cap visible top-level windows (active window first). */
size_t odl_ax_snapshot_multi(
    odl_ax *a,
    int32_t target_pid,
    const char *target_title,
    odl_ax_node *out_nodes,
    size_t node_cap,
    odl_ax_win *out_wins,
    size_t win_cap,
    size_t *out_n_wins
) {
    *out_n_wins = 0;
    if (!a || !a->initialized || !out_nodes || !out_wins || node_cap == 0 || win_cap == 0) return 0;
    if (win_cap > ODL_MAX_TRACKED_WINS) win_cap = ODL_MAX_TRACKED_WINS;
    odl_ax_clear_refs(a);
    AtspiAccessible *desktop = atspi_get_desktop(0);
    if (!desktop) return 0;

    GError *err = NULL;
    gint n_apps = atspi_accessible_get_child_count(desktop, &err);
    if (err) { g_error_free(err); g_object_unref(desktop); return 0; }

    cand_filter f = { target_pid, target_title, 0 };
    if (target_title && target_title[0] != '\0' && target_pid <= 0) {
        f.matched_title_pid = find_title_pid(desktop, n_apps, target_title);
    }
    cand_win cands[ODL_MAX_CANDS];
    size_t n_cands = collect_candidates(desktop, n_apps, &f, cands);
    g_object_unref(desktop);
    sort_candidates(cands, n_cands);

    size_t n_nodes = 0;
    size_t w_count = 0;
    uint64_t used_xids[ODL_MAX_CANDS]; /* one per candidate visited, including windows that yield no nodes */
    size_t n_used_xids = 0;
    for (size_t i = 0; i < n_cands && w_count < win_cap && n_nodes < node_cap; i++) {
        cand_win *cw = &cands[i];
        uint64_t xwin = 0;
        a->have_origin = find_x11_window(a, cw->pid, cw->title, used_xids, n_used_xids, &a->ox, &a->oy, &xwin);
        if (xwin != 0 && n_used_xids < ODL_MAX_CANDS) used_xids[n_used_xids++] = xwin;
        /* Canonical X11 Window ID stays stable across title changes; fallback is stable per (pid, win_index). */
        uint64_t wid = (xwin != 0) ? xwin : odl_mix64(((uint64_t)(uint32_t)cw->pid << 32) ^ (uint64_t)(uint32_t)cw->win_index ^ 0xA75B1ULL);

        uint32_t start = (uint32_t)n_nodes;
        odl_ax_walk(a, cw->win, 0, cw->pid, (uint8_t)w_count, out_nodes, node_cap, &n_nodes, 0);
        uint32_t added = (uint32_t)n_nodes - start;
        if (added > 0) {
            odl_ax_win *ow = &out_wins[w_count++];
            memset(ow, 0, sizeof(*ow));
            ow->window_id = wid;
            ow->pid = cw->pid;
            ow->x = out_nodes[start].x;
            ow->y = out_nodes[start].y;
            ow->w = out_nodes[start].w;
            ow->h = out_nodes[start].h;
            ow->node_start = start;
            ow->node_count = added;
            ow->active = (uint8_t)cw->active;
            odl_copy_trunc(ow->app, &ow->app_len, sizeof(ow->app), cw->app);
            odl_copy_trunc(ow->title, &ow->title_len, sizeof(ow->title), cw->title);
        }
    }
    for (size_t i = 0; i < n_cands; i++) {
        if (cands[i].win) g_object_unref(cands[i].win);
    }
    *out_n_wins = w_count;
    return n_nodes;
}
