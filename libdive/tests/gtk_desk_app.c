/*
 * GTK3 test application for the desktop-map integration tests: repeated controls in a scrolled list, a reorder
 * button, a misleading accessibility name, a password field and a text view. Every interaction is persisted to a
 * state file so results can be verified independently of the engine.
 */
#include <gtk/gtk.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define ROWS 8
static const char *names[ROWS] = {"Alpha", "Bravo", "Charlie", "Delta", "Echo", "Foxtrot", "Golf", "Hotel"};

typedef struct {
    const char *state_file;
    GtkWidget *list;
    GtkWidget *entry;
    GtkWidget *view;
    GtkWidget *secret;
    GtkWidget *status;
    int order_reversed;
    int deleted[ROWS];
    int opened[ROWS];
    int saves;
    int help_clicks;
    char last[64];
} App;

static App app;

static void flush_state(void) {
    if (app.status) {
        char st[96];
        snprintf(st, sizeof(st), "Status: %s", app.last);
        gtk_label_set_text(GTK_LABEL(app.status), st);
    }
    if (!app.state_file) return;
    char tmp[600];
    snprintf(tmp, sizeof(tmp), "%s.tmp", app.state_file);
    FILE *f = fopen(tmp, "w");
    if (!f) return;
    fprintf(f, "last=%s\nsaves=%d\nhelp_clicks=%d\nreversed=%d\n", app.last, app.saves, app.help_clicks, app.order_reversed);
    fprintf(f, "deleted=");
    for (int i = 0; i < ROWS; i++) if (app.deleted[i]) fprintf(f, "%s,", names[i]);
    fprintf(f, "\nopened=");
    for (int i = 0; i < ROWS; i++) if (app.opened[i]) fprintf(f, "%s,", names[i]);
    GtkTextBuffer *tb = gtk_text_view_get_buffer(GTK_TEXT_VIEW(app.view));
    GtkTextIter a, b;
    gtk_text_buffer_get_bounds(tb, &a, &b);
    char *t = gtk_text_buffer_get_text(tb, &a, &b, FALSE);
    fprintf(f, "\ntext=%s\n", t ? t : "");
    g_free(t);
    fprintf(f, "entry=%s\n", gtk_entry_get_text(GTK_ENTRY(app.entry)));
    fclose(f);
    rename(tmp, app.state_file);
}

static void on_delete(GtkWidget *w, gpointer d) {
    (void)w;
    int i = GPOINTER_TO_INT(d);
    app.deleted[i] = 1;
    snprintf(app.last, sizeof(app.last), "delete:%s", names[i]);
    gtk_widget_hide(gtk_widget_get_parent(w));
    flush_state();
}

static void on_open(GtkWidget *w, gpointer d) {
    (void)w;
    int i = GPOINTER_TO_INT(d);
    app.opened[i] = 1;
    snprintf(app.last, sizeof(app.last), "open:%s", names[i]);
    flush_state();
}

static void on_save(GtkWidget *w, gpointer d) {
    (void)w; (void)d;
    app.saves++;
    snprintf(app.last, sizeof(app.last), "save");
    flush_state();
}

static void on_help(GtkWidget *w, gpointer d) {
    (void)w; (void)d;
    app.help_clicks++;
    snprintf(app.last, sizeof(app.last), "help");
    flush_state();
}

static void on_reverse(GtkWidget *w, gpointer d) {
    (void)w; (void)d;
    app.order_reversed = !app.order_reversed;
    GList *kids = gtk_container_get_children(GTK_CONTAINER(app.list));
    int n = 0;
    for (GList *k = kids; k; k = k->next) n++;
    int i = 0;
    for (GList *k = kids; k; k = k->next, i++) gtk_box_reorder_child(GTK_BOX(app.list), GTK_WIDGET(k->data), n - 1 - i);
    g_list_free(kids);
    snprintf(app.last, sizeof(app.last), "reverse");
    flush_state();
}

static void on_changed(GtkWidget *w, gpointer d) {
    (void)w; (void)d;
    flush_state();
}

int main(int argc, char **argv) {
    gtk_init(&argc, &argv);
    const char *title = argc > 1 ? argv[1] : "Desk Test App";
    int wx = argc > 2 ? atoi(argv[2]) : 40;
    int wy = argc > 3 ? atoi(argv[3]) : 40;
    app.state_file = argc > 4 ? argv[4] : NULL;
    snprintf(app.last, sizeof(app.last), "none");

    GtkWidget *win = gtk_window_new(GTK_WINDOW_TOPLEVEL);
    gtk_window_set_title(GTK_WINDOW(win), title);
    gtk_window_set_default_size(GTK_WINDOW(win), 460, 560);
    gtk_window_move(GTK_WINDOW(win), wx, wy);
    g_signal_connect(win, "destroy", G_CALLBACK(gtk_main_quit), NULL);

    GtkWidget *root = gtk_box_new(GTK_ORIENTATION_VERTICAL, 6);
    gtk_container_set_border_width(GTK_CONTAINER(root), 8);
    gtk_container_add(GTK_CONTAINER(win), root);

    GtkWidget *bar = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 6);
    GtkWidget *save = gtk_button_new_with_label("Save");
    GtkWidget *reverse = gtk_button_new_with_label("Reverse list");
    /* Misleading accessibility: the visible label says "Help" but assistive technology is told "Save". */
    GtkWidget *help = gtk_button_new_with_label("Help");
    atk_object_set_name(gtk_widget_get_accessible(help), "Save");
    gtk_box_pack_start(GTK_BOX(bar), save, FALSE, FALSE, 0);
    gtk_box_pack_start(GTK_BOX(bar), reverse, FALSE, FALSE, 0);
    gtk_box_pack_start(GTK_BOX(bar), help, FALSE, FALSE, 0);
    gtk_box_pack_start(GTK_BOX(root), bar, FALSE, FALSE, 0);
    g_signal_connect(save, "clicked", G_CALLBACK(on_save), NULL);
    g_signal_connect(reverse, "clicked", G_CALLBACK(on_reverse), NULL);
    g_signal_connect(help, "clicked", G_CALLBACK(on_help), NULL);

    GtkWidget *sw = gtk_scrolled_window_new(NULL, NULL);
    gtk_widget_set_size_request(sw, -1, 260);
    app.list = gtk_box_new(GTK_ORIENTATION_VERTICAL, 2);
    for (int i = 0; i < ROWS; i++) {
        GtkWidget *row = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 6);
        GtkWidget *lab = gtk_label_new(names[i]);
        gtk_widget_set_size_request(lab, 120, -1);
        GtkWidget *open = gtk_button_new_with_label("Open");
        GtkWidget *del = gtk_button_new_with_label("Delete");
        gtk_box_pack_start(GTK_BOX(row), lab, FALSE, FALSE, 0);
        gtk_box_pack_start(GTK_BOX(row), open, FALSE, FALSE, 0);
        gtk_box_pack_start(GTK_BOX(row), del, FALSE, FALSE, 0);
        gtk_box_pack_start(GTK_BOX(app.list), row, FALSE, FALSE, 0);
        g_signal_connect(open, "clicked", G_CALLBACK(on_open), GINT_TO_POINTER(i));
        g_signal_connect(del, "clicked", G_CALLBACK(on_delete), GINT_TO_POINTER(i));
    }
    gtk_container_add(GTK_CONTAINER(sw), app.list);
    gtk_box_pack_start(GTK_BOX(root), sw, TRUE, TRUE, 0);

    app.entry = gtk_entry_new();
    gtk_entry_set_placeholder_text(GTK_ENTRY(app.entry), "Name");
    atk_object_set_name(gtk_widget_get_accessible(app.entry), "Name");
    gtk_box_pack_start(GTK_BOX(root), app.entry, FALSE, FALSE, 0);
    g_signal_connect(app.entry, "changed", G_CALLBACK(on_changed), NULL);

    app.secret = gtk_entry_new();
    gtk_entry_set_visibility(GTK_ENTRY(app.secret), FALSE);
    atk_object_set_name(gtk_widget_get_accessible(app.secret), "Password");
    gtk_box_pack_start(GTK_BOX(root), app.secret, FALSE, FALSE, 0);

    app.view = gtk_text_view_new();
    atk_object_set_name(gtk_widget_get_accessible(app.view), "Notes");
    gtk_widget_set_size_request(app.view, -1, 80);
    gtk_box_pack_start(GTK_BOX(root), app.view, FALSE, FALSE, 0);
    g_signal_connect(gtk_text_view_get_buffer(GTK_TEXT_VIEW(app.view)), "changed", G_CALLBACK(on_changed), NULL);

    app.status = gtk_label_new("Status: none");
    gtk_box_pack_start(GTK_BOX(root), app.status, FALSE, FALSE, 0);

    gtk_widget_show_all(win);
    flush_state();
    gtk_main();
    return 0;
}
