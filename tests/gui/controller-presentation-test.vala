using ProtonPlus;

class ControllerFixtureTool : Models.Tool {
    public ControllerFixtureTool (Models.Group group, int index) {
        Object (group: group, title: "Fixture Tool %d".printf (index),
            description: "A tool in the controller scroll fixture");
    }
}

void wait_for (string description, SourceFunc condition) {
    var context = MainContext.default ();
    var deadline = get_monotonic_time () + 3000000;
    while (!condition ()) {
        if (get_monotonic_time () >= deadline)
            error ("Timed out waiting for %s", description);
        context.iteration (false);
        Thread.usleep (1000);
    }
}

void run_for (int milliseconds) {
    var deadline = get_monotonic_time () + milliseconds * 1000;
    wait_for ("the input observation interval", () => get_monotonic_time () >= deadline);
}

delegate bool WidgetMatch (Gtk.Widget widget);

Gtk.Widget? find_mapped_widget (Gtk.Widget root, WidgetMatch matches) {
    if (!root.get_mapped ())
        return null;
    if (matches (root))
        return root;
    for (var child = root.get_first_child (); child != null; child = child.get_next_sibling ()) {
        var found = find_mapped_widget (child, matches);
        if (found != null)
            return found;
    }
    return null;
}

bool shows_hint (Gtk.Widget root, string label) {
    var hint = find_mapped_widget (root, (widget) =>
        widget is Gtk.Label && widget.has_css_class ("controller-hint-action") &&
        ((Gtk.Label) widget).label == label);
    return hint != null;
}

void press (SDL.Joystick.Joystick joystick, SDL.Gamepad.GamepadButton button) {
    assert (SDL.Joystick.set_joystick_virtual_button (joystick, (int) button, true));
    SDL.Joystick.update_joystick ();
    assert (SDL.Joystick.set_joystick_virtual_button (joystick, (int) button, false));
    SDL.Joystick.update_joystick ();
}

void check_controller (string directory) throws Error {
    var application = new Adw.Application ("com.vysp3r.ProtonPlus.ControllerTest",
        ApplicationFlags.NON_UNIQUE);
    assert (application.register ());
    var launcher = new Models.Launcher ("Fixture Launcher", Models.Launcher.InstallationTypes.SYSTEM,
        "application-x-executable-symbolic", { directory }, "fixture");
    var launchers = new Gee.LinkedList<Models.Launcher> ();
    launchers.add (launcher);
    var group = new Models.Group ("Fixture Tools", "", "", launcher, "fixture");
    group.tools = new Gee.LinkedList<Models.Tool> ();
    for (var i = 0; i < 30; i++)
        group.tools.add (new ControllerFixtureTool (group, i));
    launcher.groups = { group };

    var window = new Widgets.Window (null, null, launchers) {
        default_width = 420,
        default_height = 420,
    };
    window.present ();

    Gtk.ToggleButton? browse = null;
    Gtk.ScrolledWindow? scroller = null;
    wait_for ("the Tools toolbar and scrollable list", () => {
        if (!window.is_active)
            return false;
        browse = find_mapped_widget (window.main_box, (widget) =>
            widget is Gtk.ToggleButton && ((Gtk.ToggleButton) widget).label == "Browse") as Gtk.ToggleButton;
        scroller = window.main_box.get_controller_scroll_target ();
        return browse != null && scroller != null && scroller.get_mapped () &&
            scroller.vadjustment.upper > scroller.vadjustment.page_size;
    });
    assert (browse.grab_focus ());
    assert (!browse.is_ancestor (scroller));

    var descriptor = SDL.Joystick.VirtualJoystickDesc ();
    descriptor.version = (uint32) sizeof (SDL.Joystick.VirtualJoystickDesc);
    descriptor.type = (uint16) SDL.Joystick.JoystickType.GAMEPAD;
    descriptor.naxes = (uint16) SDL.Gamepad.GamepadAxis.COUNT;
    descriptor.nbuttons = (uint16) SDL.Gamepad.GamepadButton.COUNT;
    descriptor.name = "ProtonPlus test gamepad";
    var id = SDL.Joystick.attach_virtual_joystick (descriptor);
    assert ((uint32) id != 0);

    SDL.Joystick.Joystick? joystick = null;
    wait_for ("SDL to open the virtual gamepad", () => {
        joystick = SDL.Joystick.get_joystick_from_id (id);
        return joystick != null;
    });

    assert (SDL.Joystick.set_joystick_virtual_axis (joystick, (int) SDL.Gamepad.GamepadAxis.RIGHTY, 32767));
    wait_for ("right-stick scrolling with Browse focused", () => scroller.vadjustment.value > 0);
    assert (window.get_focus () == browse);
    assert (SDL.Joystick.set_joystick_virtual_axis (joystick, (int) SDL.Gamepad.GamepadAxis.RIGHTY, 0));

    assert (window.focus_launcher_selector ());
    var opener = window.get_focus ();
    press (joystick, SDL.Gamepad.GamepadButton.SOUTH);
    Gtk.Popover? popover = null;
    wait_for ("focus inside the launcher popover", () => {
        popover = window.get_focus ()?.get_ancestor (typeof (Gtk.Popover)) as Gtk.Popover;
        return popover != null && popover.get_mapped ();
    });
    var scroll_value = scroller.vadjustment.value;
    assert (SDL.Joystick.set_joystick_virtual_axis (joystick, (int) SDL.Gamepad.GamepadAxis.RIGHTY, 32767));
    run_for (100);
    assert (scroller.vadjustment.value == scroll_value);
    assert (SDL.Joystick.set_joystick_virtual_axis (joystick, (int) SDL.Gamepad.GamepadAxis.RIGHTY, 0));
    press (joystick, SDL.Gamepad.GamepadButton.EAST);
    wait_for ("focus restored to the launcher opener", () =>
        !popover.get_mapped () && window.is_active && window.get_focus () == opener);

    var preferences = new Widgets.Preferences.PreferencesDialog (launchers);
    window.present_controller_dialog (preferences);
    wait_for ("Preferences to map its current page", () =>
        preferences.get_mapped () && preferences.visible_page?.get_mapped () == true);
    wait_for ("the Preferences window to accept controller input", () => window.is_active);
    // The first controller input establishes the hints even if GTK has no
    // initial focus inside the dialog.
    press (joystick, SDL.Gamepad.GamepadButton.GUIDE);
    wait_for ("Preferences controller hints", () =>
        shows_hint (preferences, "Close") && shows_hint (preferences, "Switch page"));
    var page = preferences.visible_page;
    press (joystick, SDL.Gamepad.GamepadButton.RIGHT_SHOULDER);
    wait_for ("the next Preferences page", () => preferences.visible_page != page);
    bool close_attempted = false;
    preferences.close_attempt.connect (() => close_attempted = true);
    preferences.can_close = false;
    assert (!shows_hint (preferences, "Close"));
    press (joystick, SDL.Gamepad.GamepadButton.EAST);
    wait_for ("the blocked Preferences close attempt", () => close_attempted);
    assert (shows_hint (preferences, "Switch page"));
    preferences.can_close = true;
    press (joystick, SDL.Gamepad.GamepadButton.EAST);
    wait_for ("Preferences to close", () => !preferences.get_mapped ());

    var entry = new Gtk.Entry ();
    var dialog = new Adw.Dialog () { child = entry, content_width = 320 };
    window.present_controller_dialog (dialog);
    wait_for ("the editable field to become available", () => window.is_active && entry.get_mapped ());
    assert (entry.grab_focus ());
    press (joystick, SDL.Gamepad.GamepadButton.GUIDE);
    wait_for ("the editable field's keyboard hint", () =>
        (shows_hint (dialog, "On-screen or physical keyboard") || shows_hint (dialog, "Enter text")));

    var alert = new Adw.AlertDialog ("Fixture Alert", null) {
        extra_child = new Gtk.Label ("Fixture alert content"),
    };
    alert.add_response ("cancel", "Cancel");
    alert.default_response = "cancel";
    alert.close_response = "cancel";
    window.present_controller_dialog (alert, dialog);
    wait_for ("the alert content and its own hints", () =>
        window.is_active &&
        shows_hint (alert, "Close") && find_mapped_widget (alert, (widget) =>
            widget is Gtk.Label && ((Gtk.Label) widget).label == "Fixture alert content") != null);
    assert (!shows_hint (dialog, "On-screen or physical keyboard") && !shows_hint (dialog, "Enter text"));
    press (joystick, SDL.Gamepad.GamepadButton.EAST);
    wait_for ("the alert to close", () => !alert.get_mapped ());
    wait_for ("the underlying keyboard hint to return", () =>
        window.is_active &&
        (shows_hint (dialog, "On-screen or physical keyboard") || shows_hint (dialog, "Enter text")));
    press (joystick, SDL.Gamepad.GamepadButton.EAST);
    wait_for ("the text dialog to close", () => !dialog.get_mapped ());

    assert (browse.grab_focus ());
    assert (SDL.Joystick.set_joystick_virtual_button (joystick, (int) SDL.Gamepad.GamepadButton.DPAD_DOWN, true));
    wait_for ("D-pad focus leaving Browse", () => window.get_focus () != browse);
    var last_focus = window.get_focus ();
    assert (last_focus != null);
    assert (SDL.Joystick.detach_virtual_joystick (id));
    wait_for ("controller mode to end on disconnect", () => !window.has_css_class ("controller-active"));
    run_for (500);
    assert (window.get_focus () == last_focus);
    window.close ();
}

int main () {
    Environment.set_variable ("GSETTINGS_BACKEND", "memory", true);
    if (!Gtk.init_check ())
        return 77;
    Adw.init ();
    Gtk.Settings.get_default ().gtk_enable_animations = false;
    try {
        var directory = DirUtils.make_tmp ("protonplus-controller-XXXXXX");
        var compiler = new Subprocess (SubprocessFlags.NONE, "glib-compile-schemas",
            "--targetdir", directory, Environment.get_variable ("PROTONPLUS_TEST_DATA"));
        assert (compiler.wait_check ());
        var source = new SettingsSchemaSource.from_directory (directory, null, false);
        Globals.SETTINGS = new Settings.full (source.lookup ("com.vysp3r.ProtonPlus.State", false), null, null);
        Globals.CACHE_PATH = directory;
        assert (Globals.SETTINGS.set_boolean ("check-updates-on-launch", false));
        check_controller (directory);
        assert (FileUtils.remove (Path.build_filename (directory, "gschemas.compiled")) == 0);
        assert (DirUtils.remove (directory) == 0);
        return 0;
    } catch (Error error) {
        critical ("%s", error.message);
        return 1;
    }
}
