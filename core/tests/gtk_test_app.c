/*
 * Minimal GTK3 graphical test application for AETHER Moonwake Linux integration tests.
 * Exposes real X11 window + AT-SPI 2 accessibility tree (buttons, text entry, disabled control)
 * and persists app-owned state to a status file on every interaction.
 */
#include <gtk/gtk.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

typedef struct {
    int count;
    int submits;
    GtkWidget *entry;
    GtkWidget *counter_label;
    const char *state_file;
} AppState;

static void flush_state(AppState *st) {
    if (!st->state_file) return;
    const char *txt = gtk_entry_get_text(GTK_ENTRY(st->entry));
    char tmp[512];
    snprintf(tmp, sizeof(tmp), "%s.tmp", st->state_file);
    FILE *f = fopen(tmp, "w");
    if (!f) return;
    fprintf(f, "count=%d\nsubmits=%d\ntext=%s\n", st->count, st->submits, txt ? txt : "");
    fclose(f);
    rename(tmp, st->state_file);
}

static void on_increment(GtkWidget *w, gpointer data) {
    (void)w;
    AppState *st = (AppState *)data;
    st->count++;
    char buf[64];
    snprintf(buf, sizeof(buf), "Count: %d", st->count);
    gtk_label_set_text(GTK_LABEL(st->counter_label), buf);
    flush_state(st);
}

static void on_submit(GtkWidget *w, gpointer data) {
    (void)w;
    AppState *st = (AppState *)data;
    st->submits++;
    flush_state(st);
}

static void on_entry_changed(GtkEditable *ed, gpointer data) {
    (void)ed;
    flush_state((AppState *)data);
}

int main(int argc, char **argv) {
    gtk_init(&argc, &argv);
    const char *title = (argc > 1) ? argv[1] : "AETHER Moonwake Test App";
    int wx = (argc > 2) ? atoi(argv[2]) : 40;
    int wy = (argc > 3) ? atoi(argv[3]) : 40;
    const char *state_file = (argc > 4) ? argv[4] : NULL;

    AppState st = { .count = 0, .submits = 0, .entry = NULL, .counter_label = NULL, .state_file = state_file };

    GtkWidget *win = gtk_window_new(GTK_WINDOW_TOPLEVEL);
    gtk_window_set_title(GTK_WINDOW(win), title);
    gtk_window_set_default_size(GTK_WINDOW(win), 420, 300);
    gtk_window_move(GTK_WINDOW(win), wx, wy);
    g_signal_connect(win, "destroy", G_CALLBACK(gtk_main_quit), NULL);

    GtkWidget *box = gtk_box_new(GTK_ORIENTATION_VERTICAL, 10);
    gtk_container_set_border_width(GTK_CONTAINER(box), 16);
    gtk_container_add(GTK_CONTAINER(win), box);

    st.counter_label = gtk_label_new("Count: 0");
    gtk_box_pack_start(GTK_BOX(box), st.counter_label, FALSE, FALSE, 0);

    GtkWidget *inc_btn = gtk_button_new_with_label("Increment");
    g_signal_connect(inc_btn, "clicked", G_CALLBACK(on_increment), &st);
    gtk_box_pack_start(GTK_BOX(box), inc_btn, FALSE, FALSE, 0);

    st.entry = gtk_entry_new();
    atk_object_set_name(gtk_widget_get_accessible(st.entry), "Notes");
    gtk_entry_set_placeholder_text(GTK_ENTRY(st.entry), "Notes");
    g_signal_connect(st.entry, "changed", G_CALLBACK(on_entry_changed), &st);
    gtk_box_pack_start(GTK_BOX(box), st.entry, FALSE, FALSE, 0);

    GtkWidget *sub_btn = gtk_button_new_with_label("Submit");
    g_signal_connect(sub_btn, "clicked", G_CALLBACK(on_submit), &st);
    gtk_box_pack_start(GTK_BOX(box), sub_btn, FALSE, FALSE, 0);

    GtkWidget *dis_btn = gtk_button_new_with_label("Disabled Action");
    gtk_widget_set_sensitive(dis_btn, FALSE);
    gtk_box_pack_start(GTK_BOX(box), dis_btn, FALSE, FALSE, 0);

    flush_state(&st);
    gtk_widget_show_all(win);
    gtk_main();
    return 0;
}
