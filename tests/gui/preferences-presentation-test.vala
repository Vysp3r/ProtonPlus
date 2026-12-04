using ProtonPlus;

delegate bool WidgetPredicate (Gtk.Widget widget);

void settle () {
    var loop = new MainLoop ();
    Timeout.add (200, () => { loop.quit (); return Source.REMOVE; });
    loop.run ();
}

Gtk.Widget? find_widget (Gtk.Widget root, WidgetPredicate matches) {
    if (matches (root))
        return root;

    for (var child = root.get_first_child (); child != null; child = child.get_next_sibling ()) {
        var found = find_widget (child, matches);
        if (found != null)
            return found;
    }
    return null;
}

bool has_row (Gtk.Widget root, string title) {
    return find_widget (root, (widget) => widget.get_mapped () && widget is Adw.PreferencesRow &&
        ((Adw.PreferencesRow) widget).title == title) != null;
}

void click_button (Gtk.Widget root, string label) {
    var button = find_widget (root, (widget) => widget is Gtk.Button &&
        ((Gtk.Button) widget).label == label) as Gtk.Button;
    assert (button != null);
    button.clicked ();
}

int main (string[] args) {
    Environment.set_variable ("GSETTINGS_BACKEND", "memory", true);
    if (!Gtk.init_check ())
        return 77;
    Adw.init ();
    Gtk.Settings.get_default ().gtk_enable_animations = false;

    try {
        return check_preferences (DirUtils.make_tmp ("protonplus-preferences-XXXXXX"));
    } catch (Error e) {
        error ("%s", e.message);
    }
}

int check_preferences (string root) throws Error {
    var data = Environment.get_variable ("PROTONPLUS_TEST_DATA");
    var compiler = new Subprocess (SubprocessFlags.NONE, "glib-compile-schemas", "--targetdir", root, data);
    assert (compiler.wait_check ());
    var source = new SettingsSchemaSource.from_directory (root, null, false);
    Globals.SETTINGS = new Settings.full (source.lookup ("com.vysp3r.ProtonPlus.State", false), null, null);
    Globals.CACHE_PATH = Path.build_filename (root, "cache");
    assert (DirUtils.create (Globals.CACHE_PATH, 0700) == 0);
    var cached_file = Path.build_filename (Globals.CACHE_PATH, "fixture");
    FileUtils.set_contents (cached_file, "cached data");

    var launchers = new Gee.LinkedList<Models.Launcher> ();
    launchers.add (new Models.Launchers.Steam (Models.Launcher.InstallationTypes.SYSTEM));
    launchers.add (new Models.Launchers.Steam (Models.Launcher.InstallationTypes.FLATPAK));

    var window = new Adw.Window () {
        default_width = 420,
        default_height = 680,
        content = new Gtk.Box (Gtk.Orientation.VERTICAL, 0)
    };
    window.present ();
    settle ();
    var dialog = new Widgets.Preferences.PreferencesDialog (launchers);
    dialog.present (window);
    settle ();

    var search_button = find_widget (dialog, (widget) => widget is Gtk.ToggleButton &&
        ((Gtk.Buildable) widget).get_buildable_id () == "search_button") as Gtk.ToggleButton;
    assert (search_button != null);
    search_button.active = true;
    settle ();
    var search_entry = find_widget (dialog, (widget) => widget is Gtk.SearchEntry &&
        widget.get_ancestor (typeof (Adw.HeaderBar)) != null) as Gtk.SearchEntry;
    assert (search_entry != null);
    search_entry.text = "Download Speed Limit";
    search_entry.search_changed ();
    settle ();
    assert (has_row (dialog, "Download Speed Limit"));
    search_button.active = false;

    dialog.visible_page_name = "tools";
    settle ();
    assert (has_row (dialog, "When ProtonPlus Starts"));
    assert (has_row (dialog, "Migrate Default Prefix"));

    dialog.visible_page_name = "steam";
    settle ();
    assert (find_widget (dialog, (widget) => widget is Adw.PreferencesGroup &&
        ((Adw.PreferencesGroup) widget).title == "Steam (System)") != null);
    assert (find_widget (dialog, (widget) => widget is Adw.PreferencesGroup &&
        ((Adw.PreferencesGroup) widget).title == "Steam (Flatpak)") != null);

    dialog.visible_page_name = "advanced";
    settle ();
    var cache_row = find_widget (dialog, (widget) => widget is Widgets.Preferences.DeleteCacheRow)
        as Widgets.Preferences.DeleteCacheRow;
    assert (cache_row != null);
    var cache_button = find_widget (cache_row, (widget) => widget is Gtk.Button &&
        ((Gtk.Button) widget).icon_name == "user-trash-symbolic") as Gtk.Button;
    assert (cache_button != null && cache_button.get_mapped ());
    cache_button.clicked ();
    settle ();
    var confirmation = window.visible_dialog as Adw.AlertDialog;
    assert (confirmation != null && confirmation.get_default_response () == "cancel");
    click_button (confirmation, "Cancel");
    settle ();
    assert (FileUtils.test (cached_file, FileTest.IS_REGULAR));

    cache_button.clicked ();
    settle ();
    confirmation = window.visible_dialog as Adw.AlertDialog;
    assert (confirmation != null);
    bool cleared = false;
    cache_row.clear_finished.connect ((success) => cleared = success);
    click_button (confirmation, "Clear cache");
    for (int attempt = 0; attempt < 30 && !cleared; attempt++)
        settle ();
    assert (cleared && !FileUtils.test (cached_file, FileTest.EXISTS));

    dialog.close ();
    window.destroy ();
    var cleanup = new MainLoop ();
    Utils.Filesystem.delete_directory.begin (root, (obj, result) => {
        assert (Utils.Filesystem.delete_directory.end (result));
        cleanup.quit ();
    });
    cleanup.run ();
    return 0;
}
