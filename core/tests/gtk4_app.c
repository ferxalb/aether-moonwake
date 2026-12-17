/*
 * GTK4 test application for AETHER Moonwake Linux integration tests:
 * - Increment button with visible counter label
 * - Toggle checkbox (tests state_changed procedure expectation)
 * - No-op button (tests honest unverified-action refusal)
 * - File chooser dialog (tests multi-window tracking and dialog interaction)
 * - Scrolled list (tests mouse wheel scrolling)
 * Writes independent ground truth to a state file.
 */
#include <gtk/gtk.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

typedef struct {
    const char *state_file;
    GtkWidget *win;
    GtkWidget *counter;
    GtkWidget *check;
    GtkAdjustment *vadj;
    int count;
    int checked;
    int noop_clicks;
    int dialog_opened;
    int dialog_closed;
    double scroll_val;
} App;

static App app;

static void flush_state(void) {
    if (!app.state_file) return;
    char tmp[512];
    snprintf(tmp, sizeof(tmp), "%s.tmp", app.state_file);
    FILE *f = fopen(tmp, "w");
    if (!f) return;
    fprintf(f, "count=%d\nchecked=%d\nnoop=%d\ndialog_opened=%d\ndialog_closed=%d\nscroll=%.1f\n",
            app.count, app.checked, app.noop_clicks, app.dialog_opened, app.dialog_closed, app.scroll_val);
    fclose(f);
    rename(tmp, app.state_file);
}

static void on_increment(GtkButton *btn, gpointer d) {
    (void)btn; (void)d;
    app.count++;
    char buf[64];
    snprintf(buf, sizeof(buf), "Count: %d", app.count);
    gtk_label_set_text(GTK_LABEL(app.counter), buf);
    flush_state();
}

static void on_toggle(GtkToggleButton *tb, gpointer d) {
    (void)d;
    app.checked = gtk_toggle_button_get_active(tb) ? 1 : 0;
    flush_state();
}

static void on_noop(GtkButton *btn, gpointer d) {
    /* Deliberately produces no visual or accessibility change. */
    (void)btn; (void)d;
    app.noop_clicks++;
    flush_state();
}

static void on_scroll_changed(GtkAdjustment *adj, gpointer d) {
    (void)d;
    app.scroll_val = gtk_adjustment_get_value(adj);
    flush_state();
}

static void on_dialog_cancel(GtkButton *btn, gpointer d) {
    (void)btn;
    GtkWidget *dlg = GTK_WIDGET(d);
    app.dialog_closed++;
    flush_state();
    gtk_window_destroy(GTK_WINDOW(dlg));
}

static void on_open_file_dialog(GtkButton *btn, gpointer d) {
    (void)btn; (void)d;
    app.dialog_opened++;
    flush_state();

    GtkWidget *dlg = gtk_window_new();
    gtk_window_set_title(GTK_WINDOW(dlg), "Choose File");
    gtk_window_set_transient_for(GTK_WINDOW(dlg), GTK_WINDOW(app.win));
    gtk_window_set_modal(GTK_WINDOW(dlg), TRUE);
    gtk_window_set_default_size(GTK_WINDOW(dlg), 360, 200);

    GtkWidget *box = gtk_box_new(GTK_ORIENTATION_VERTICAL, 8);
    gtk_widget_set_margin_top(box, 12);
    gtk_widget_set_margin_bottom(box, 12);
    gtk_widget_set_margin_start(box, 12);
    gtk_widget_set_margin_end(box, 12);
    gtk_window_set_child(GTK_WINDOW(dlg), box);

    GtkWidget *lbl = gtk_label_new("Select a file to open");
    gtk_box_append(GTK_BOX(box), lbl);

    GtkWidget *entry = gtk_entry_new();
    gtk_editable_set_text(GTK_EDITABLE(entry), "/tmp/sample.txt");
    gtk_box_append(GTK_BOX(box), entry);

    GtkWidget *row = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 8);
    GtkWidget *cancel = gtk_button_new_with_label("Cancel");
    GtkWidget *select = gtk_button_new_with_label("Select");
    gtk_box_append(GTK_BOX(row), cancel);
    gtk_box_append(GTK_BOX(row), select);
    gtk_box_append(GTK_BOX(box), row);

    g_signal_connect(cancel, "clicked", G_CALLBACK(on_dialog_cancel), dlg);
    g_signal_connect(select, "clicked", G_CALLBACK(on_dialog_cancel), dlg);
    gtk_window_present(GTK_WINDOW(dlg));
}

static void on_activate(GtkApplication *gapp, gpointer d) {
    (void)d;
    app.win = gtk_application_window_new(gapp);
    gtk_window_set_title(GTK_WINDOW(app.win), "GTK4 Test App");
    gtk_window_set_default_size(GTK_WINDOW(app.win), 440, 420);

    GtkWidget *root = gtk_box_new(GTK_ORIENTATION_VERTICAL, 8);
    gtk_widget_set_margin_top(root, 10);
    gtk_widget_set_margin_bottom(root, 10);
    gtk_widget_set_margin_start(root, 10);
    gtk_widget_set_margin_end(root, 10);
    gtk_window_set_child(GTK_WINDOW(app.win), root);

    app.counter = gtk_label_new("Count: 0");
    gtk_box_append(GTK_BOX(root), app.counter);

    GtkWidget *bar = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 6);
    GtkWidget *inc = gtk_button_new_with_label("Increment");
    GtkWidget *noop = gtk_button_new_with_label("No-op");
    GtkWidget *choose = gtk_button_new_with_label("Choose File");
    gtk_box_append(GTK_BOX(bar), inc);
    gtk_box_append(GTK_BOX(bar), noop);
    gtk_box_append(GTK_BOX(bar), choose);
    gtk_box_append(GTK_BOX(root), bar);

    g_signal_connect(inc, "clicked", G_CALLBACK(on_increment), NULL);
    g_signal_connect(noop, "clicked", G_CALLBACK(on_noop), NULL);
    g_signal_connect(choose, "clicked", G_CALLBACK(on_open_file_dialog), NULL);

    app.check = gtk_toggle_button_new_with_label("Enable feature");
    gtk_box_append(GTK_BOX(root), app.check);
    g_signal_connect(app.check, "toggled", G_CALLBACK(on_toggle), NULL);

    GtkWidget *sw = gtk_scrolled_window_new();
    gtk_widget_set_vexpand(sw, TRUE);
    gtk_widget_set_size_request(sw, -1, 180);
    GtkWidget *list = gtk_box_new(GTK_ORIENTATION_VERTICAL, 4);
    for (int i = 1; i <= 24; i++) {
        char item[32];
        snprintf(item, sizeof(item), "Row %02d", i);
        gtk_box_append(GTK_BOX(list), gtk_label_new(item));
    }
    gtk_scrolled_window_set_child(GTK_SCROLLED_WINDOW(sw), list);
    gtk_box_append(GTK_BOX(root), sw);

    app.vadj = gtk_scrolled_window_get_vadjustment(GTK_SCROLLED_WINDOW(sw));
    g_signal_connect(app.vadj, "value-changed", G_CALLBACK(on_scroll_changed), NULL);

    flush_state();
    gtk_window_present(GTK_WINDOW(app.win));
}

int main(int argc, char **argv) {
    if (argc > 1) app.state_file = argv[1];
    GtkApplication *gapp = gtk_application_new("dev.moonwake.gtk4test", G_APPLICATION_NON_UNIQUE);
    g_signal_connect(gapp, "activate", G_CALLBACK(on_activate), NULL);
    int rc = g_application_run(G_APPLICATION(gapp), 1, argv);
    g_object_unref(gapp);
    return rc;
}
