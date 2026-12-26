using ProtonPlus;

delegate bool WidgetPredicate (Gtk.Widget widget);

class EmptyAwacySource : Object, Models.Games.AwacyGameSource {
    public async Gee.HashMap<uint, Models.Games.Steam.AwacyGame?>? load (Cancellable? cancellable) {
        return new Gee.HashMap<uint, Models.Games.Steam.AwacyGame?> ();
    }
}

class ClearStorageProcessQuery : Object, Services.CompatibilityProcessQueryBackend {
    public async Services.CompatibilityProcessInspectionResult inspect_processes () {
        return Services.CompatibilityProcessInspectionResult.clear ();
    }
}

const string FIRST_PROFILE = "76561197960265729";
const string SECOND_PROFILE = "76561197960265730";

Models.Launchers.Steam steam_fixture (string root, Models.Launcher.InstallationTypes kind) throws Error {
    var launcher = new Models.Launchers.Steam (kind, new Models.Games.AwacyGameCatalog (new EmptyAwacySource ()));
    launcher.directory = root;
    assert (DirUtils.create_with_parents (Path.build_filename (root, "config"), 0700) == 0);
    FileUtils.set_contents (Path.build_filename (root, "config", "config.vdf"),
        "\"InstallConfigStore\" { \"Software\" { \"Valve\" { \"Steam\" {} } } }");
    FileUtils.set_contents (Path.build_filename (root, "config", "libraryfolders.vdf"), "\"libraryfolders\" {}");
    FileUtils.set_contents (Path.build_filename (root, "config", "loginusers.vdf"),
        "\"users\" { \"%s\" { \"PersonaName\" \"First\" } \"%s\" { \"PersonaName\" \"Second\" } }"
            .printf (FIRST_PROFILE, SECOND_PROFILE));
    foreach (var account in new string[] { "1", "2" }) {
        var config = Path.build_filename (root, "userdata", account, "config");
        assert (DirUtils.create_with_parents (config, 0700) == 0);
        FileUtils.set_contents (Path.build_filename (config, "localconfig.vdf"),
            "\"UserLocalConfigStore\" { \"Software\" { \"Valve\" { \"Steam\" { \"apps\" {} } } } }");
    }
    return launcher;
}

void wait_for_collections (Adw.Dialog review) {
    var loading = find_widget (review, (widget) => widget is Gtk.Label &&
        ((Gtk.Label) widget).label == "Finding launcher collections…");
    assert (loading != null);
    for (int attempt = 0; attempt < 20 && loading.is_visible (); attempt++)
        settle ();
    assert (!loading.is_visible ());
    settle ();
}

void load_profiles (Models.Launchers.Steam launcher) {
    var loop = new MainLoop ();
    launcher.load_profile_library.begin ((obj, result) => {
        assert (launcher.load_profile_library.end (result));
        loop.quit ();
    });
    loop.run ();
}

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

void snapshot_storage (Adw.Window window, Gtk.Widget widget, string name = "tool-storage-move") {
    var directory = Environment.get_variable ("PROTONPLUS_UI_SNAPSHOTS");
    if (directory == null)
        return;
    var paintable = new Gtk.WidgetPaintable (widget);
    var capture = new Gtk.Snapshot ();
    paintable.snapshot (capture, widget.get_width (), widget.get_height ());
    var node = capture.free_to_node ();
    assert (node != null);
    var texture = window.get_renderer ().render_texture (node, null);
    assert (texture.save_to_png (Path.build_filename (directory, name + ".png")));
}

bool has_row (Gtk.Widget root, string title) {
    return find_widget (root, (widget) => widget.get_mapped () && widget is Adw.PreferencesRow &&
        ((Adw.PreferencesRow) widget).title == title) != null;
}

Gtk.Button? find_button (Gtk.Widget root, string label) {
    return find_widget (root, (widget) => widget is Gtk.Button &&
        ((Gtk.Button) widget).label == label) as Gtk.Button;
}

void click_button (Gtk.Widget root, string label) {
    var button = find_button (root, label);
    assert (button != null);
    button.clicked ();
}

Gtk.CheckButton? storage_checkbox (Gtk.Widget root, string title) {
    return find_widget (root, (widget) => {
        var checkbox = widget as Gtk.CheckButton;
        var child = checkbox?.child;
        if (child is Gtk.Box)
            child = child.get_first_child ();
        var label = child as Gtk.Label;
        return label?.label == title;
    }) as Gtk.CheckButton;
}

void write_storage_build (Models.Tools.ProviderTool tool, string path, string tag, bool shareable = false) throws Error {
    var build = Path.build_filename (path, tag);
    assert (DirUtils.create_with_parents (build, 0700) == 0);
    var legacy = new Utils.Metadata () { runner_endpoint = tool.endpoint, runner_title = tool.title, tag = tag };
    assert (legacy.save (build));
    if (shareable) {
        var prefix = Path.build_filename (build, "files", "share", "default_pfx");
        assert (DirUtils.create_with_parents (prefix, 0755) == 0);
        FileUtils.set_contents (Path.build_filename (prefix, "system.reg"), "System registry fixture");
        FileUtils.set_contents (Path.build_filename (prefix, "user.reg"), "User registry fixture");
        FileUtils.set_contents (Path.build_filename (build, "version"), "123 " + tag + "\n");
        FileUtils.set_contents (Path.build_filename (build, "toolmanifest.vdf"), "\"manifest\" { \"require_tool_appid\" \"4183110\" }");
        var proton = Path.build_filename (build, "proton");
        FileUtils.set_contents (proton, "#!/bin/sh\nexit 0\n");
        assert (Posix.chmod (proton, 0755) == 0);
    }
}

void add_storage_launchers (Gee.LinkedList<Models.Launcher> launchers, Models.Providers.ProviderDefinition definition,
    string root) throws Error {
    for (int i = 1; i <= 12; i++) {
        var name = "zz-launcher-%02d".printf (i);
        var path = Path.build_filename (root, name, "compatibilitytools.d");
        assert (DirUtils.create_with_parents (path, 0700) == 0);
        string[] names = { "Heroic Games Launcher", "Lutris", "Bottles", "Heroic Games Launcher", "Lutris" };
        string title = i <= names.length ? names[i - 1] : "Launcher %02d".printf (i);
        var kind = i == 1 || i == 3 || i == 5
            ? Models.Launcher.InstallationTypes.FLATPAK : Models.Launcher.InstallationTypes.SYSTEM;
        var family = i == 2 ? Models.Launchers.Lutris.FAMILY_ID : name;
        var launcher = new Models.Launcher (title, kind, "", { Path.get_dirname (path) }, name, null, null, family);
        var group = new Models.Group ("Proton", "", "/compatibilitytools.d", launcher, "proton");
        group.tools = new Gee.LinkedList<Models.Tool> ();
        var tool = Models.Providers.ProviderCatalog.create_tool (definition, group);
        assert (tool != null);
        group.tools.add ((!) tool);
        launcher.groups = { group };
        launchers.add (launcher);
        write_storage_build ((!) tool, path, "GE-Proton9-12", i == 2);
    }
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
    var native_steam = steam_fixture (Path.build_filename (root, "native"), Models.Launcher.InstallationTypes.SYSTEM);
    var flatpak_steam = steam_fixture (Path.build_filename (root, "flatpak"), Models.Launcher.InstallationTypes.FLATPAK);
    launchers.add (native_steam);
    launchers.add (flatpak_steam);
    assert (Globals.SETTINGS.set_string ("steam-selected-profile-id", SECOND_PROFILE));
    load_profiles (native_steam);
    load_profiles (flatpak_steam);
    assert (native_steam.profile.steam_id == SECOND_PROFILE);
    assert (flatpak_steam.profile.steam_id == SECOND_PROFILE);

    string denied_root = "";
    string inspect_progress_root = "";
    Mutex progress_mutex = Mutex ();
    Cond progress_released = Cond ();
    bool inspect_progress = true;
    var storage = new Services.ToolStorage (Path.build_filename (root, "app-data"), (collection, executable) => {
        if (collection.root == denied_root)
            throw new IOError.PERMISSION_DENIED ("Fixture storage access denied");
        if (collection.root == inspect_progress_root) {
            progress_mutex.lock ();
            while (inspect_progress)
                progress_released.wait (progress_mutex);
            progress_mutex.unlock ();
        }
    });
    var sdcard = Path.build_filename (root, "SD card");
    assert (DirUtils.create (sdcard, 0700) == 0);
    storage.set_preferred_folder (sdcard);
    var group = new Models.Group ("Proton", "", "/compatibilitytools.d", native_steam, "proton");
    group.tools = new Gee.LinkedList<Models.Tool> ();
    var definition = new Models.Providers.ProviderRegistry ().get_by_id ("proton-ge");
    var tool = Models.Providers.ProviderCatalog.create_tool ((!) definition, group);
    assert (tool != null);
    group.tools.add ((!) tool);
    native_steam.groups = { group };
    add_storage_launchers (launchers, (!) definition, root);
    var collections = Services.ToolStorage.bind (launchers, storage);
    assert (collections.size == 13);
    var collection = collections[0];
    var tool_root = Path.build_filename (collection.root, "GE-Proton9-12");
    foreach (var tag in new string[] { "GE-Proton9-12", "GE-Proton9-13", "GE-Proton9-14" })
        write_storage_build ((!) tool, collection.root, tag, tag == "GE-Proton9-12");
    assert (DirUtils.create (Path.build_filename (collection.root, "Custom build"), 0700) == 0);
    foreach (var name in new string[] { "Custom runner", "Extra files" })
        assert (DirUtils.create (Path.build_filename (collections[2].root, name), 0700) == 0);
    Services.InstallationService.instance.configure_compatibility_process_guard (
        new Services.CompatibilityProcessGuard (new ClearStorageProcessQuery ()));

    var window = new Adw.Window () {
        default_width = 900,
        default_height = 740,
        content = new Gtk.Box (Gtk.Orientation.VERTICAL, 0)
    };
    window.present ();
    settle ();
    var dialog = new Widgets.Preferences.PreferencesDialog (launchers, storage);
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

    dialog.visible_page_name = "storage";
    settle ();
    var storage_row = find_widget (dialog, (widget) => widget is Adw.ActionRow &&
        ((Adw.ActionRow) widget).title == "Tool storage folder") as Adw.ActionRow;
    assert (storage_row != null && storage_row.get_mapped () && storage_row.subtitle == sdcard);
    var choose = find_button (storage_row, "Choose…");
    var use_default = find_button (storage_row, "Use default");
    assert (choose != null && choose.get_mapped () && storage_row.activatable_widget == choose);
    assert (use_default != null && use_default.get_mapped ());
    var move = find_widget (dialog, (widget) => widget is Adw.ActionRow &&
        ((Adw.ActionRow) widget).title == "Move installed tools…") as Adw.ActionRow;
    assert (move != null && move.get_mapped ());
    assert (move.subtitle == "Move existing tools without downloading them again.");
    snapshot_storage (window, dialog, "tool-storage-preferences");
    move.activated ();
    var review = window.visible_dialog;
    assert (review != null && review.title == "Move installed tools");
    assert (find_widget (review, (widget) => widget is Gtk.Label &&
        ((Gtk.Label) widget).label == "Finding launcher collections…" && widget.is_visible ()) != null);
    assert (find_button (review, "Cancel").sensitive && !review.get_default_widget ().sensitive);
    wait_for_collections (review);
    assert (review.child.get_width () >= 640);
    var long_review_height = review.child.get_height ();
    assert (long_review_height <= 590);
    assert (find_widget (review, (widget) => widget is Gtk.Label &&
        ((Gtk.Label) widget).label == "Destination: SD card") != null);
    assert (find_widget (review, (widget) => widget is Gtk.Label &&
        ((Gtk.Label) widget).label == sdcard && ((Gtk.Label) widget).selectable) != null);
    assert (find_widget (review, (widget) => widget is Gtk.Label &&
        ((Gtk.Label) widget).label.has_prefix ("Available space: ")) != null);
    assert (find_widget (review, (widget) => widget is Gtk.Label &&
        ((Gtk.Label) widget).label == "Launcher collections") != null);
    assert (find_widget (review, (widget) => widget is Gtk.Label &&
        ((Gtk.Label) widget).label == "No collections selected") != null);
    var apply = review.get_default_widget () as Gtk.Button;
    assert (apply != null);
    var scroller = find_widget (review, (widget) => widget is Gtk.ScrolledWindow) as Gtk.ScrolledWindow;
    assert (scroller != null);
    var scroll = scroller.vadjustment;
    assert (scroll.upper > scroll.page_size);
    var collection_choice = storage_checkbox (review, "Steam (System)");
    var second_choice = storage_checkbox (review, "Heroic Games Launcher (Flatpak)");
    var last_choice = storage_checkbox (review, "Launcher 12 (System)");
    var details = find_widget (review, (widget) => widget is Gtk.ToggleButton &&
        widget.tooltip_text == "Details for Steam (System)") as Gtk.ToggleButton;
    var custom_build = find_widget (review, (widget) => widget is Gtk.Label &&
        ((Gtk.Label) widget).label == "Custom build");
    assert (details != null && !details.active && details.focusable);
    assert (custom_build != null && !custom_build.get_mapped ());
    WidgetPredicate unmanaged_count = (widget) => widget is Gtk.Label && widget.get_mapped () &&
        ((Gtk.Label) widget).label == "1 unmanaged item";
    var collapsed_count = find_widget (review, unmanaged_count);
    assert (collapsed_count != null);
    assert (find_widget (review, (widget) => widget is Gtk.Label &&
        ((Gtk.Label) widget).label == "2 unmanaged items") != null);
    details.active = true;
    settle ();
    assert (custom_build.get_mapped () && !collapsed_count.get_mapped ());
    assert (find_widget (custom_build.get_parent (), unmanaged_count) != null);
    foreach (var label in new string[] { "From", "To" })
        assert (find_widget (review, (widget) => widget is Gtk.Label && widget.get_mapped () &&
            ((Gtk.Label) widget).label == label) != null);
    assert (find_widget (review, (widget) => widget is Gtk.Label && widget.get_mapped () &&
        ((Gtk.Label) widget).label == collection.root && ((Gtk.Label) widget).selectable) != null);
    assert (collection_choice != null && !collection_choice.active);
    details.active = false;
    assert (collapsed_count.get_mapped () && !custom_build.get_mapped ());
    assert (second_choice != null && last_choice != null && !apply.sensitive);
    collection_choice.active = true;
    var checking = find_widget (review, (widget) => widget is Gtk.Label &&
        ((Gtk.Label) widget).label == "Checking selected builds…");
    assert (checking != null && checking.is_visible ());
    var consent = storage_checkbox (review, "Confirm moving 1 unmanaged item");
    assert (consent != null && consent.visible && !consent.is_ancestor (scroller));
    assert (find_widget (consent, (widget) => widget is Gtk.Label &&
        ((Gtk.Label) widget).label == "Steam (System)") != null);
    assert (apply.label == "Move 1 collection");
    assert (!apply.sensitive);
    for (int attempt = 0; attempt < 20 && checking.is_visible (); attempt++)
        settle ();
    assert (!checking.is_visible ());
    assert (find_widget (review, (widget) => widget is Gtk.Label && widget.is_visible () &&
        ((Gtk.Label) widget).label.has_prefix ("Sharing ")) == null);
    var lutris_choice = storage_checkbox (review, "Lutris (System)");
    assert (lutris_choice != null);
    lutris_choice.active = true;
    assert (storage_checkbox (review, "Confirm moving 3 unmanaged items") == consent);
    assert (find_widget (consent, (widget) => widget is Gtk.Label &&
        ((Gtk.Label) widget).label == "Steam (System) and Lutris (System)") != null);
    assert (find_widget (review, (widget) => widget is Gtk.Label &&
        ((Gtk.Label) widget).label == "2 collections selected · 4 builds") != null);
    consent.active = true;
    assert (apply.label == "Move 2 collections" && !apply.sensitive);
    for (int attempt = 0; attempt < 20 && !apply.sensitive; attempt++)
        settle ();
    assert (apply.sensitive && !checking.is_visible ());
    var staging = find_widget (review, (widget) => widget is Gtk.Label &&
        ((Gtk.Label) widget).label.has_prefix ("Estimated space needed: "));
    assert (staging != null && staging.get_visible () && staging.is_ancestor (apply.get_parent ().get_parent ()));
    assert (find_widget (review, (widget) => widget is Gtk.Label &&
        ((Gtk.Label) widget).label.has_prefix ("Sharing 1 matching build saves ")) != null);
    details.active = true;
    settle ();
    snapshot_storage (window, review);
    details.active = false;

    window.set_default_size (380, 620);
    for (int attempt = 0; attempt < 20 && review.child.get_width () > 380; attempt++)
        settle ();
    assert (review.child.get_width () <= 380);
    var actions = apply.get_parent () as Gtk.Box;
    assert (actions != null && actions.orientation == Gtk.Orientation.VERTICAL);
    assert (apply.get_mapped () && consent.get_mapped () && staging.get_mapped ());
    assert (!apply.is_ancestor (scroller) && !consent.is_ancestor (scroller));
    settle ();
    snapshot_storage (window, review, "tool-storage-move-narrow");

    lutris_choice.active = false;
    second_choice.active = true;
    assert (!consent.active && !apply.sensitive);
    consent.active = true;
    assert (apply.label == "Move 2 collections" && !apply.sensitive);
    second_choice.active = false;
    assert (apply.sensitive && !checking.is_visible ());
    scroll.value = scroll.upper - scroll.page_size;
    settle ();
    assert (scroll.value > 0 && consent.get_mapped ());
    last_choice.active = true;
    assert (apply.label == "Move 2 collections");
    for (int attempt = 0; attempt < 20 && !apply.sensitive; attempt++)
        settle ();
    assert (apply.sensitive);
    denied_root = collections[12].root;
    inspect_progress_root = collection.root;
    click_button (review, "Move 2 collections");
    Adw.AlertDialog? move_progress = null;
    Gtk.ProgressBar? meter = null;
    for (int attempt = 0; attempt < 30; attempt++) {
        move_progress = window.visible_dialog as Adw.AlertDialog;
        if (move_progress?.heading == "Verifying files…") {
            meter = find_widget (move_progress, (widget) => widget is Gtk.ProgressBar) as Gtk.ProgressBar;
            if (meter != null && meter.get_mapped () && meter.fraction == 1.0)
                break;
        }
        settle ();
    }
    assert (move_progress != null && move_progress.heading == "Verifying files…");
    assert (meter != null && meter.get_mapped () && meter.fraction == 1.0);
    assert (move_progress.body.contains (" of "));
    var cancel_move = find_button (move_progress, "Cancel");
    assert (cancel_move != null && cancel_move.get_mapped () && cancel_move.sensitive);
    progress_mutex.lock ();
    inspect_progress = false;
    progress_released.signal ();
    progress_mutex.unlock ();
    for (int attempt = 0; attempt < 30 &&
        (window.visible_dialog as Adw.AlertDialog)?.heading != "Tool storage results"; attempt++)
        settle ();
    var results = window.visible_dialog as Adw.AlertDialog;
    assert (results != null && results.heading == "Tool storage results");
    assert (results.has_response ("retry"));
    assert (find_widget (results, (widget) => widget is Gtk.Label &&
        ((Gtk.Label) widget).label.contains ("Steam (System) — Moved") &&
        ((Gtk.Label) widget).label.contains ("Launcher 12 (System) — Failed")) != null);
    assert (FileUtils.test (collection.root, FileTest.IS_SYMLINK));
    assert (!FileUtils.test (collections[12].root, FileTest.IS_SYMLINK));

    denied_root = "";
    click_button (results, "Retry failed moves");
    for (int attempt = 0; attempt < 30 &&
        window.visible_dialog?.title != "Move installed tools"; attempt++)
        settle ();
    var retry_dialog = window.visible_dialog;
    assert (retry_dialog != null && retry_dialog.title == "Move installed tools");
    for (int attempt = 0; attempt < 30 && storage_checkbox (retry_dialog, "Launcher 12 (System)") == null; attempt++)
        settle ();
    var retry_choice = storage_checkbox (retry_dialog, "Launcher 12 (System)");
    assert (retry_choice != null && retry_choice.active);
    assert (storage_checkbox (retry_dialog, "Steam (System)") == null);
    for (int attempt = 0; attempt < 20 && !retry_dialog.get_default_widget ().sensitive; attempt++)
        settle ();
    assert (retry_dialog.get_default_widget ().sensitive);
    var retry_scroller = find_widget (retry_dialog, (widget) => widget is Gtk.ScrolledWindow) as Gtk.ScrolledWindow;
    assert (retry_scroller != null && retry_scroller.vadjustment.upper <= retry_scroller.vadjustment.page_size);
    var retry_details = find_widget (retry_dialog, (widget) => widget is Gtk.ToggleButton &&
        widget.tooltip_text == "Details for Launcher 12 (System)") as Gtk.ToggleButton;
    assert (retry_details != null);
    var collapsed_height = retry_dialog.child.get_height ();
    assert (collapsed_height < long_review_height);
    snapshot_storage (window, retry_dialog, "tool-storage-move-short");
    retry_details.active = true;
    settle ();
    assert (retry_dialog.child.get_height () > collapsed_height);
    assert (retry_dialog.child.get_height () <= 590);
    assert (retry_dialog.get_default_widget ().get_mapped () && find_button (retry_dialog, "Cancel").get_mapped ());
    retry_details.active = false;
    settle ();
    assert (retry_dialog.child.get_height () == collapsed_height);
    click_button (retry_dialog, "Move 1 collection");
    for (int attempt = 0; attempt < 30 &&
        (window.visible_dialog as Adw.AlertDialog)?.heading != "Tool storage results"; attempt++)
        settle ();
    results = window.visible_dialog as Adw.AlertDialog;
    assert (results != null && results.heading == "Tool storage results" && !results.has_response ("retry"));
    assert (find_widget (results, (widget) => widget is Gtk.Label &&
        ((Gtk.Label) widget).label == "Launcher 12 (System) — Moved") != null);
    click_button (results, "Close");
    settle ();
    assert (window.visible_dialog == dialog);
    assert (FileUtils.test (collection.root, FileTest.IS_SYMLINK));
    assert (FileUtils.test (tool_root, FileTest.IS_DIR));
    assert (FileUtils.test (collections[12].root, FileTest.IS_SYMLINK));
    assert (!FileUtils.test (collections[1].root, FileTest.IS_SYMLINK));

    // Hold the worker in the access probe while GTK cancels a batch.
    inspect_progress_root = collections[10].root;
    inspect_progress = true;
    move.activated ();
    review = window.visible_dialog;
    wait_for_collections (review);
    storage_checkbox (review, "Launcher 10 (System)").active = true;
    storage_checkbox (review, "Launcher 11 (System)").active = true;
    for (int attempt = 0; attempt < 30 && !review.get_default_widget ().sensitive; attempt++)
        settle ();
    click_button (review, "Move 2 collections");
    for (int attempt = 0; attempt < 30 &&
        (window.visible_dialog as Adw.AlertDialog)?.heading != "Verifying files…"; attempt++)
        settle ();
    move_progress = window.visible_dialog as Adw.AlertDialog;
    assert (move_progress != null && move_progress.heading == "Verifying files…");
    click_button (move_progress, "Cancel");
    assert (!find_button (move_progress, "Cancelling…").sensitive);
    progress_mutex.lock ();
    inspect_progress = false;
    progress_released.signal ();
    progress_mutex.unlock ();
    for (int attempt = 0; attempt < 30 &&
        (window.visible_dialog as Adw.AlertDialog)?.heading != "Tool storage results"; attempt++)
        settle ();
    results = window.visible_dialog as Adw.AlertDialog;
    assert (results != null && !results.has_response ("retry"));
    assert (find_widget (results, (widget) => widget is Gtk.Label &&
        ((Gtk.Label) widget).label.contains ("— Cancelled")) != null);
    assert (!FileUtils.test (collections[10].root, FileTest.IS_SYMLINK));
    assert (!FileUtils.test (collections[11].root, FileTest.IS_SYMLINK));
    click_button (results, "Close");
    settle ();

    window.set_default_size (420, 680);
    settle ();
    var offline = sdcard + "-offline";
    assert (FileUtils.rename (sdcard, offline) == 0);
    use_default.clicked ();
    for (int attempt = 0; attempt < 20 && window.visible_dialog == dialog; attempt++)
        settle ();
    var recovery = window.visible_dialog;
    assert (recovery != null && recovery.title == "Move installed tools");
    assert (storage.preferred_folder () == storage.default_folder);
    click_button (recovery, "Cancel");
    settle ();
    assert (storage_row.subtitle == storage.default_folder);
    assert (choose.get_mapped () && !use_default.visible);

    move.activated ();
    recovery = window.visible_dialog;
    assert (recovery != null && recovery.title == "Move installed tools");
    wait_for_collections (recovery);
    assert (find_widget (recovery, (widget) => widget is Gtk.Label &&
        ((Gtk.Label) widget).label == "Destination: Default tool storage") != null);
    var recover_collection = storage_checkbox (recovery, "Steam (System)");
    assert (recover_collection != null && recover_collection.sensitive);
    recover_collection.active = true;
    var recover_action = recovery.get_default_widget () as Gtk.Button;
    assert (recover_action != null && recover_action.label == "Recover 1 collection" && recover_action.sensitive);
    click_button (recovery, "Cancel");
    settle ();
    assert (FileUtils.rename (offline, sdcard) == 0);

    dialog.visible_page_name = "steam";
    settle ();
    var native_group = find_widget (dialog, (widget) => widget is Adw.PreferencesGroup &&
        ((Adw.PreferencesGroup) widget).title == "Steam (System)");
    var flatpak_group = find_widget (dialog, (widget) => widget is Adw.PreferencesGroup &&
        ((Adw.PreferencesGroup) widget).title == "Steam (Flatpak)");
    assert (native_group != null && flatpak_group != null);
    var native_profile = find_widget (native_group, (widget) => widget is Widgets.Preferences.SteamProfileRow)
        as Adw.ComboRow;
    var flatpak_profile = find_widget (flatpak_group, (widget) => widget is Widgets.Preferences.SteamProfileRow)
        as Adw.ComboRow;
    assert (native_profile != null && flatpak_profile != null);
    assert (native_profile.selected == 1 && flatpak_profile.selected == 1);
    native_profile.selected = 0;
    flatpak_profile.selected = 0;
    flatpak_profile.selected = 1;
    load_profiles (native_steam);
    load_profiles (flatpak_steam);
    assert (native_steam.profile.steam_id == FIRST_PROFILE);
    assert (flatpak_steam.profile.steam_id == SECOND_PROFILE);
    assert (Globals.SETTINGS.get_string ("steam-selected-profile-id") == SECOND_PROFILE);

    dialog.visible_page_name = "advanced";
    settle ();
    var proxy_mode = find_widget (dialog, (widget) => widget is Widgets.Preferences.ProxyModeRow) as Adw.ComboRow;
    var proxy_url = find_widget (dialog, (widget) => widget is Adw.EntryRow &&
        ((Adw.EntryRow) widget).title == "Proxy URL") as Adw.EntryRow;
    assert (proxy_mode != null && proxy_url != null && !proxy_url.sensitive);
    proxy_mode.selected = 1;
    assert (proxy_url.sensitive);
    proxy_url.text = " https://127.0.0.1:7890 ";
    assert (Globals.SETTINGS.get_string ("proxy-url") == "");
    proxy_url.apply ();
    assert (Globals.SETTINGS.get_string ("proxy-url") == "https://127.0.0.1:7890");
    foreach (var invalid in new string[] { "http:///missing-host", "http://bad%20host:7890" }) {
        proxy_url.text = invalid;
        proxy_url.apply ();
        assert (proxy_url.has_css_class ("error"));
        assert (Globals.SETTINGS.get_string ("proxy-url") == "https://127.0.0.1:7890");
    }
    proxy_url.text = "socks5://[::1]:1080";
    proxy_url.apply ();
    assert (!proxy_url.has_css_class ("error"));
    assert (Globals.SETTINGS.get_string ("proxy-url") == "socks5://[::1]:1080");
    proxy_mode.selected = 0;
    assert (!proxy_url.sensitive);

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
    settle ();
    storage.set_preferred_folder (null);
    var empty_preferences = new Widgets.Preferences.PreferencesDialog (new Gee.LinkedList<Models.Launcher> (), storage);
    empty_preferences.present (window);
    empty_preferences.visible_page_name = "storage";
    settle ();
    var empty_move = find_widget (empty_preferences, (widget) => widget is Adw.ActionRow &&
        ((Adw.ActionRow) widget).title == "Move installed tools…") as Adw.ActionRow;
    assert (empty_move != null);
    empty_move.activated ();
    settle ();
    var empty_review = window.visible_dialog;
    assert (empty_review != null && empty_review.title == "Move installed tools");
    Gtk.Label? empty_message = null;
    for (int attempt = 0; attempt < 20 && empty_message == null; attempt++) {
        empty_message = find_widget (empty_review, (widget) => widget.get_mapped () && widget is Gtk.Label &&
            ((Gtk.Label) widget).label == "No installed collections are eligible to move.") as Gtk.Label;
        if (empty_message == null)
            settle ();
    }
    assert (empty_message != null && empty_message.wrap);
    assert (find_widget (empty_review, (widget) => widget.get_mapped () && widget is Gtk.ScrolledWindow) == null);
    assert (!empty_review.get_default_widget ().sensitive && find_button (empty_review, "Cancel").get_mapped ());
    snapshot_storage (window, empty_review, "tool-storage-move-empty-narrow");
    window.set_default_size (900, 740);
    settle ();
    assert (empty_message.get_mapped () && empty_message.get_ancestor (typeof (Gtk.ScrolledWindow)) == null);
    snapshot_storage (window, empty_review, "tool-storage-move-empty");
    click_button (empty_review, "Cancel");
    settle ();
    empty_preferences.close ();
    settle ();

    var tools_page = new Widgets.Tools.Box ();
    window.content = tools_page;
    tools_page.set_selected_launcher (native_steam);
    tools_page.current_filter = Widgets.Tools.Filter.INSTALLED;
    Gtk.Button? dismiss = null;
    for (var attempt = 0; attempt < 20 && dismiss == null; attempt++) {
        settle ();
        dismiss = find_widget (tools_page, (widget) => widget.get_mapped () && widget is Gtk.Button &&
            ((Gtk.Button) widget).label == "Dismiss") as Gtk.Button;
    }
    assert (dismiss != null);
    var flow = dismiss.get_ancestor (typeof (Gtk.FlowBox)) as Gtk.FlowBox;
    assert (flow != null && flow.get_parent ().has_css_class ("card"));
    var message = find_widget (flow, (widget) => widget is Gtk.Label &&
        ((Gtk.Label) widget).label == "Move installed tools to your preferred storage folder.");
    assert (message != null);
    Graphene.Rect message_bounds, dismiss_bounds;
    assert (message.compute_bounds (flow, out message_bounds));
    assert (dismiss.compute_bounds (flow, out dismiss_bounds));
    assert (dismiss_bounds.origin.y < message_bounds.origin.y + message_bounds.size.height);
    assert (dismiss_bounds.origin.x + dismiss_bounds.size.width >= flow.get_width () - 8);

    window.set_default_size (420, 680);
    for (int attempt = 0; attempt < 20 && window.get_width () > 420; attempt++)
        settle ();
    assert (window.get_width () <= 420);
    assert (message.compute_bounds (flow, out message_bounds));
    assert (dismiss.compute_bounds (flow, out dismiss_bounds));
    assert (dismiss_bounds.origin.y >= message_bounds.origin.y + message_bounds.size.height);
    dismiss.clicked ();
    for (var attempt = 0; attempt < 20 && dismiss.get_mapped (); attempt++)
        settle ();
    assert (storage.banner_dismissed () && !dismiss.get_mapped ());
    tools_page.current_filter = Widgets.Tools.Filter.ALL;
    tools_page.current_filter = Widgets.Tools.Filter.INSTALLED;
    settle ();
    assert (!dismiss.get_mapped ());
    window.destroy ();
    var cleanup = new MainLoop ();
    Utils.Filesystem.delete_directory.begin (root, (obj, result) => {
        assert (Utils.Filesystem.delete_directory.end (result));
        cleanup.quit ();
    });
    cleanup.run ();
    return 0;
}
