/*
 * Event-driven X11 monitor: XDamage rectangles plus window lifecycle and focus changes, on its own connection.
 * Compiled only into the Linux runtime (never part of sans-I/O libmoonwake_core.a).
 */
#include "linux_pal_internal.h"
#include <X11/extensions/Xdamage.h>
#include <X11/extensions/Xfixes.h>
#include <errno.h>
#include <fcntl.h>
#include <poll.h>
#include <stdlib.h>
#include <unistd.h>

typedef struct {
    Display *dpy;
    Window root;
    int has_damage;
    int dmg_event_base;
    Damage root_dmg;
    XserverRegion dmg_region;
    Atom atom_client_list;
    Atom atom_client_list_stacking;
    Atom atom_active_window;
    /* Wakes a blocked odl_mon_poll. Non-blocking: a full pipe already guarantees a pending wake.
     * Close-on-exec: spawned applications must not inherit it. */
    int wake_pipe[2];
} odl_x11_mon;

static int set_fd_flags(int fd) {
    int fl = fcntl(fd, F_GETFL);
    if (fl < 0 || fcntl(fd, F_SETFL, fl | O_NONBLOCK) != 0) return 0;
    int fdfl = fcntl(fd, F_GETFD);
    if (fdfl < 0 || fcntl(fd, F_SETFD, fdfl | FD_CLOEXEC) != 0) return 0;
    return 1;
}

static void open_wake_pipe(odl_x11_mon *m) {
    m->wake_pipe[0] = -1;
    m->wake_pipe[1] = -1;
    int p[2];
    if (pipe(p) != 0) return;
    if (!set_fd_flags(p[0]) || !set_fd_flags(p[1])) {
        close(p[0]);
        close(p[1]);
        return;
    }
    m->wake_pipe[0] = p[0];
    m->wake_pipe[1] = p[1];
}

odl_x11_mon *odl_mon_open(void) {
    XInitThreads();
    XSetErrorHandler(odl_x11_ignore_errors);
    Display *dpy = XOpenDisplay(NULL);
    if (!dpy) return NULL;
    odl_x11_mon *m = (odl_x11_mon *)calloc(1, sizeof(odl_x11_mon));
    if (!m) { XCloseDisplay(dpy); return NULL; }
    m->dpy = dpy;
    m->root = DefaultRootWindow(dpy);
    open_wake_pipe(m);
    m->atom_client_list = XInternAtom(dpy, "_NET_CLIENT_LIST", False);
    m->atom_client_list_stacking = XInternAtom(dpy, "_NET_CLIENT_LIST_STACKING", False);
    m->atom_active_window = XInternAtom(dpy, "_NET_ACTIVE_WINDOW", False);

    XSelectInput(dpy, m->root, SubstructureNotifyMask | PropertyChangeMask);
    int err_base = 0;
    if (XDamageQueryExtension(dpy, &m->dmg_event_base, &err_base)) {
        m->root_dmg = XDamageCreate(dpy, m->root, XDamageReportDeltaRectangles);
        m->dmg_region = XFixesCreateRegion(dpy, NULL, 0);
        m->has_damage = (m->root_dmg != None) ? 1 : 0;
    }
    XFlush(dpy);
    return m;
}

void odl_mon_wake(odl_x11_mon *m) {
    if (!m || m->wake_pipe[1] < 0) return;
    uint8_t b = 1;
    ssize_t r = write(m->wake_pipe[1], &b, 1); /* EAGAIN means a wake is already pending */
    (void)r;
}

void odl_mon_close(odl_x11_mon *m) {
    if (!m) return;
    if (m->dpy) {
        if (m->root_dmg != None) XDamageDestroy(m->dpy, m->root_dmg);
        if (m->dmg_region != None) XFixesDestroyRegion(m->dpy, m->dmg_region);
        XCloseDisplay(m->dpy);
    }
    if (m->wake_pipe[0] >= 0) close(m->wake_pipe[0]);
    if (m->wake_pipe[1] >= 0) close(m->wake_pipe[1]);
    free(m);
}

static void union_into(odl_rect *r, const odl_rect *nr) {
    int32_t x0 = nr->x < r->x ? nr->x : r->x;
    int32_t y0 = nr->y < r->y ? nr->y : r->y;
    int32_t x1 = (nr->x + nr->w) > (r->x + r->w) ? (nr->x + nr->w) : (r->x + r->w);
    int32_t y1 = (nr->y + nr->h) > (r->y + r->h) ? (nr->y + nr->h) : (r->y + r->h);
    r->x = x0; r->y = y0; r->w = x1 - x0; r->h = y1 - y0;
}

/* Merges nr into the first touching rect, else appends, else grows the last rect (never drops damage).
 * X11 coordinates are 16-bit, so the int32 sums cannot overflow. */
static void add_damage(odl_rect *rects, size_t max_rects, size_t *n, odl_rect nr) {
    for (size_t i = 0; i < *n; i++) {
        odl_rect *r = &rects[i];
        if (nr.x <= r->x + r->w && r->x <= nr.x + nr.w && nr.y <= r->y + r->h && r->y <= nr.y + nr.h) {
            union_into(r, &nr);
            return;
        }
    }
    if (*n < max_rects) {
        rects[(*n)++] = nr;
    } else {
        union_into(&rects[max_rects - 1], &nr);
    }
}

/* Blocks on the X11 socket via poll() up to timeout_ms (0 = non-blocking).
 * Drains XDamage rects into out_rects and sets *out_win_changed when window lifecycle/focus changes. */
int odl_mon_poll(
    odl_x11_mon *m,
    int timeout_ms,
    odl_rect *out_rects,
    size_t max_rects,
    size_t *out_n_rects,
    int *out_win_changed
) {
    *out_n_rects = 0;
    *out_win_changed = 0;
    if (!m || !m->dpy) return 0;

    if (XPending(m->dpy) == 0 && timeout_ms != 0) {
        struct pollfd fds[2];
        int nfds = 1;
        fds[0].fd = ConnectionNumber(m->dpy);
        fds[0].events = POLLIN;
        fds[0].revents = 0;
        if (m->wake_pipe[0] >= 0) {
            fds[1].fd = m->wake_pipe[0];
            fds[1].events = POLLIN;
            fds[1].revents = 0;
            nfds = 2;
        }
        int rc = poll(fds, (nfds_t)nfds, timeout_ms);
        if (rc == 0) return 0;
        if (rc < 0) return (errno == EINTR) ? 0 : -1;
        if (fds[0].revents & (POLLERR | POLLHUP | POLLNVAL)) return -1;
        if (nfds == 2 && (fds[1].revents & POLLIN)) {
            uint8_t tmp[64];
            while (read(m->wake_pipe[0], tmp, sizeof(tmp)) == (ssize_t)sizeof(tmp)) {
            }
        }
    }

    int got_damage = 0;
    int drained = 0;
    while (drained < 256 && XPending(m->dpy) > 0) {
        drained++;
        XEvent ev;
        XNextEvent(m->dpy, &ev);
        if (m->has_damage && ev.type == m->dmg_event_base + XDamageNotify) {
            XDamageNotifyEvent *de = (XDamageNotifyEvent *)&ev;
            got_damage = 1;
            if (max_rects > 0 && de->area.width > 0 && de->area.height > 0) {
                odl_rect nr = { de->area.x, de->area.y, de->area.width, de->area.height };
                add_damage(out_rects, max_rects, out_n_rects, nr);
            }
        } else if (ev.type == PropertyNotify) {
            Atom a = ev.xproperty.atom;
            if (a == m->atom_client_list || a == m->atom_client_list_stacking || a == m->atom_active_window) {
                *out_win_changed = 1;
            }
        } else if (ev.type == CreateNotify || ev.type == DestroyNotify ||
                   ev.type == MapNotify || ev.type == UnmapNotify || ev.type == ConfigureNotify) {
            *out_win_changed = 1;
        }
    }
    if (got_damage && m->root_dmg != None) {
        XDamageSubtract(m->dpy, m->root_dmg, None, None);
        XFlush(m->dpy);
    }
    return (*out_n_rects > 0 || *out_win_changed) ? 1 : 0;
}
