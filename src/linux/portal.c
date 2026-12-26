#include "clot.h"
#include <errno.h>
#include <fcntl.h>
#include <gio/gunixfdlist.h>
#include <glib/gstdio.h>
#include <unistd.h>

#define BUS "org.freedesktop.portal.Desktop"
#define PATH "/org/freedesktop/portal/desktop"
#define CAST "org.freedesktop.portal.ScreenCast"

static GDBusConnection *Bus(void) {
    static GDBusConnection *bus;
    if (!bus) bus = g_bus_get_sync(G_BUS_TYPE_SESSION, NULL, NULL);
    return bus;
}

void Pump(double seconds) {
    double until = Now() + seconds;
    do {
        while (g_main_context_iteration(NULL, FALSE)) {}
        double left = until - Now();
        if (left > 0) g_usleep((gulong)(fmin(left, .002) * 1e6));
    } while (Now() < until);
}

typedef struct { bool done; guint32 code; GVariant *results; } Reply;

static void Response(GDBusConnection *c, const char *s, const char *p, const char *i, const char *n, GVariant *v, gpointer data) {
    Reply *r = data;
    if (r->done) return;
    g_variant_get(v, "(u@a{sv})", &r->code, &r->results);
    r->done = true;
}

// Portal calls answer through a Request object whose path is predictable, so
// subscribe before calling and no response can be missed.
static GVariant *Ask(const char *method, const char *session, const char *parent, GVariantBuilder *options, double timeout, char **error) {
    static unsigned serial;
    g_autofree char *token = g_strdup_printf("clot%d_%u", getpid(), ++serial);
    g_autofree char *sender = g_strdelimit(g_strdup(g_dbus_connection_get_unique_name(Bus()) + 1), ".", '_');
    g_autofree char *path = g_strdup_printf(PATH "/request/%s/%s", sender, token);
    g_variant_builder_add(options, "{sv}", "handle_token", g_variant_new_string(token));
    Reply reply = {0};
    guint sub = g_dbus_connection_signal_subscribe(Bus(), BUS, "org.freedesktop.portal.Request", "Response", path, NULL,
                                                   G_DBUS_SIGNAL_FLAGS_NONE, Response, &reply, NULL);
    GVariant *args = !session ? g_variant_new("(a{sv})", options)
                   : parent   ? g_variant_new("(osa{sv})", session, parent, options)
                              : g_variant_new("(oa{sv})", session, options);
    g_autoptr(GError) issue = NULL;
    g_autoptr(GVariant) handle = g_dbus_connection_call_sync(Bus(), BUS, PATH, CAST, method, args, NULL, 0, 30000, NULL, &issue);
    if (!handle) {
        *error = g_strdup_printf("Screen sharing portal: %s", issue->message);
    } else {
        double until = Now() + timeout;
        while (!reply.done && !ClotInterrupted && Now() < until) Pump(.01);
        if (ClotInterrupted) *error = g_strdup("Recording cancelled before start.");
        else if (!reply.done) *error = g_strdup("Nobody answered the screen sharing dialog.");
        else if (reply.code) *error = g_strdup(reply.code == 1 ? "The screen sharing dialog was cancelled." : "The desktop refused screen sharing.");
        if (!reply.done)
            g_dbus_connection_call(Bus(), BUS, path, "org.freedesktop.portal.Request", "Close", NULL, NULL, 0, 1000, NULL, NULL, NULL);
    }
    g_dbus_connection_signal_unsubscribe(Bus(), sub);
    if (*error) {
        if (reply.results) g_variant_unref(reply.results);
        return NULL;
    }
    return reply.results;
}

PortalInfo PortalProbe(void) {
    PortalInfo info = {0};
    if (!Bus()) return info;
    g_autoptr(GVariant) all = g_dbus_connection_call_sync(Bus(), BUS, PATH, "org.freedesktop.DBus.Properties", "GetAll",
        g_variant_new("(s)", CAST), G_VARIANT_TYPE("(a{sv})"), 0, 3000, NULL, NULL);
    if (!all) return info;
    g_autoptr(GVariant) d = g_variant_get_child_value(all, 0);
    g_variant_lookup(d, "version", "u", &info.version);
    g_variant_lookup(d, "AvailableCursorModes", "u", &info.cursors);
    g_variant_lookup(d, "AvailableSourceTypes", "u", &info.sources);
    info.screencast = info.sources != 0;
    return info;
}

// The restore token only lets clot reopen a source this user already approved.
// It exists only after --remember.
static char *TokenPath(bool display) {
    g_autofree char *dir = g_build_filename(g_get_user_state_dir(), "clot", NULL);
    g_mkdir_with_parents(dir, 0700);
    return g_build_filename(dir, display ? "display.token" : "window.token", NULL);
}

// A slow frame can keep the main loop busy, so note the time on the D-Bus
// thread, as the message arrives. Closed() then acts on it from the main loop.
struct Arrival { char *session; gint64 at; }; // shared with that thread, at is atomic
static void FreeArrival(gpointer data) { g_free(((struct Arrival *)data)->session); }
static void DropArrival(gpointer data) { g_atomic_rc_box_release_full(data, FreeArrival); }
static GDBusMessage *Arrived(GDBusConnection *c, GDBusMessage *m, gboolean incoming, gpointer data) {
    struct Arrival *a = data;
    gint64 none = 0;
    if (incoming && g_dbus_message_get_message_type(m) == G_DBUS_MESSAGE_TYPE_SIGNAL && !g_strcmp0(g_dbus_message_get_member(m), "Closed") &&
        !g_strcmp0(g_dbus_message_get_path(m), a->session))
        __atomic_compare_exchange_n(&a->at, &none, g_get_monotonic_time(), false, __ATOMIC_SEQ_CST, __ATOMIC_SEQ_CST);
    return m;
}
static void Closed(GDBusConnection *c, const char *s, const char *p, const char *i, const char *n, GVariant *v, gpointer data) {
    Grant *g = data;
    gint64 at = __atomic_load_n(&g->arrival->at, __ATOMIC_SEQ_CST);
    if (!g->closed) g->closed = at ? at / 1e6 : Now();
}

static bool Negotiate(Grant *g, unsigned how, char **error) {
    bool display = how & PickDisplay, again = how & PickAgain, keep = how & (PickAgain | PickRemember);
    // Test hook: record a node on the user's own PipeWire remote, such as a generated pattern.
    const char *node = g_getenv("CLOT_TEST_NODE");
    if (node) {
        g->node = (uint32_t)atoi(node);
        return true;
    }
    PortalInfo info = PortalProbe();
    unsigned type = display ? 1 : 2;
    if (!info.screencast) *error = g_strdup("No screen sharing portal is running. Install xdg-desktop-portal and your desktop's backend.");
    else if (!(info.sources & type)) *error = g_strdup(display ? "This desktop cannot share a display." : "This desktop cannot share single windows. Use --display.");
    g_autofree char *tokenPath = TokenPath(display);
    g_autofree char *token = NULL;
    if (!*error && again) {
        g_file_get_contents(tokenPath, &token, NULL, NULL);
        if (!token || !*token) *error = g_strdup("Nothing saved to reuse. Choose a source once with --remember.");
    }
    if (!*error && keep && info.version < 4) *error = g_strdup("This desktop cannot remember a source.");
    // Metadata (4) keeps the pointer out of the picture, so clot can draw a smooth one. Embedded (2) paints it
    // into the picture, where it cannot be removed: good enough for a person's take, never for one without a pointer.
    unsigned modes = info.cursors ?: 1, mode = how & PickNoPointer ? (modes & 1 ? 1 : modes & 4) : modes & 4 ? 4 : modes & 2 ? 2 : 1;
    if (!*error && !mode) *error = g_strdup("This desktop always draws its pointer into the picture, so clot cannot hide it.");
    if (*error) return false;

    GVariantBuilder o;
    g_variant_builder_init(&o, G_VARIANT_TYPE_VARDICT);
    g_autofree char *name = g_strdup_printf("clot%d", getpid());
    g_variant_builder_add(&o, "{sv}", "session_handle_token", g_variant_new_string(name));
    g_autoptr(GVariant) made = Ask("CreateSession", NULL, NULL, &o, 10, error);
    if (!made) return false;
    if (!g_variant_lookup(made, "session_handle", "s", &g->session)) {
        *error = g_strdup("The portal returned no session.");
        return false;
    }
    g->arrival = g_atomic_rc_box_new0(struct Arrival);
    g->arrival->session = g_strdup(g->session);
    g->closedFilter = g_dbus_connection_add_filter(Bus(), Arrived, g_atomic_rc_box_acquire(g->arrival), DropArrival);
    g->closedSignal = g_dbus_connection_signal_subscribe(Bus(), BUS, "org.freedesktop.portal.Session", "Closed", g->session, NULL, 0, Closed, g, NULL);

    g_variant_builder_init(&o, G_VARIANT_TYPE_VARDICT);
    g_variant_builder_add(&o, "{sv}", "types", g_variant_new_uint32(type));
    g_variant_builder_add(&o, "{sv}", "multiple", g_variant_new_boolean(FALSE));
    if (info.cursors) g_variant_builder_add(&o, "{sv}", "cursor_mode", g_variant_new_uint32(mode));
    // Without persist_mode the desktop forgets this permission when the take ends.
    if (keep) {
        g_variant_builder_add(&o, "{sv}", "persist_mode", g_variant_new_uint32(2));
        if (token) g_variant_builder_add(&o, "{sv}", "restore_token", g_variant_new_string(token));
    }
    g_autoptr(GVariant) selected = Ask("SelectSources", g->session, NULL, &o, 10, error);
    if (!selected) return false;

    g_variant_builder_init(&o, G_VARIANT_TYPE_VARDICT);
    g_autoptr(GVariant) started = Ask("Start", g->session, "", &o, 600, error);
    if (!started) return false;
    g_autofree char *fresh = NULL;
    if (keep && !(g_variant_lookup(started, "restore_token", "s", &fresh) &&
                  g_file_set_contents_full(tokenPath, fresh, -1, G_FILE_SET_CONTENTS_CONSISTENT, 0600, NULL))) {
        // A token works once, and an old one could reopen another window. Empty the file if it cannot be removed.
        if (g_unlink(tokenPath) && errno != ENOENT) {
            int fd = open(tokenPath, O_WRONLY | O_TRUNC | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC);
            if (fd < 0) fprintf(stderr, "clot: could not clear %s.\n", tokenPath);
            else close(fd);
        }
        fprintf(stderr, "clot: this choice was not saved, so --again cannot reuse it.\n");
    }
    g_autoptr(GVariant) streams = g_variant_lookup_value(started, "streams", G_VARIANT_TYPE("a(ua{sv})"));
    if (!streams || !g_variant_n_children(streams)) {
        *error = g_strdup("The portal shared no source.");
        return false;
    }
    g_autoptr(GVariant) props = NULL;
    g_variant_get_child(streams, 0, "(u@a{sv})", &g->node, &props);
    guint32 kind = 0;
    g_variant_lookup(props, "size", "(ii)", &g->width, &g->height);
    g_variant_lookup(props, "source_type", "u", &kind);
    g->monitor = kind == 1;

    g_autoptr(GUnixFDList) fds = NULL;
    g_autoptr(GError) issue = NULL;
    g_variant_builder_init(&o, G_VARIANT_TYPE_VARDICT);
    g_autoptr(GVariant) remote = g_dbus_connection_call_with_unix_fd_list_sync(Bus(), BUS, PATH, CAST, "OpenPipeWireRemote",
        g_variant_new("(oa{sv})", g->session, &o), G_VARIANT_TYPE("(h)"), 0, 10000, NULL, &fds, NULL, &issue);
    if (remote) {
        gint32 index;
        g_variant_get(remote, "(h)", &index);
        g->fd = g_unix_fd_list_get(fds, index, NULL);
    }
    if (g->fd < 0) {
        *error = g_strdup_printf("PipeWire: %s", issue ? issue->message : "no connection");
        return false;
    }
    return true;
}

Grant *PortalPick(unsigned how, char **error) {
    Grant *g = g_new0(Grant, 1);
    g->fd = -1;
    if (Negotiate(g, how, error)) return g;
    PortalRelease(g);
    return NULL;
}

void PortalRelease(Grant *g) {
    if (!g) return;
    if (g->closedSignal) g_dbus_connection_signal_unsubscribe(Bus(), g->closedSignal);
    if (g->closedFilter) g_dbus_connection_remove_filter(Bus(), g->closedFilter);
    if (g->arrival) DropArrival(g->arrival);
    if (g->session && !g->closed) {
        GVariant *r = g_dbus_connection_call_sync(Bus(), BUS, g->session, "org.freedesktop.portal.Session", "Close", NULL, NULL, 0, 1000, NULL, NULL);
        if (r) g_variant_unref(r);
    }
    if (g->fd >= 0) close(g->fd);
    g_free(g->session);
    g_free(g);
}
