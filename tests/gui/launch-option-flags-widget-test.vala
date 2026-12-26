using ProtonPlus.LaunchOptions;
using ProtonPlus.Widgets.Games.LaunchOptionsEditor;

void check_rows (Gtk.Widget widget, ref int count) {
    if (widget is Adw.ComboRow) {
        var row = (Adw.ComboRow) widget;
        assert (row.subtitle != null && row.subtitle != "");
        assert (row.tooltip_text == row.subtitle);
        count++;
    }
    assert (!(widget is Adw.EntryRow));
    for (var child = widget.get_first_child (); child != null; child = child.get_next_sibling ())
        check_rows (child, ref count);
}

class WidgetLifetimeProbe : Object {
    public WeakRef widget;
    public WidgetLifetimeProbe (Object widget) { this.widget = WeakRef (widget); }
}

WidgetLifetimeProbe detach_tool_group (ProtonPlus.Models.Group group) {
    var box = new ProtonPlus.Widgets.Tools.GroupBox (group);
    var reference = new WidgetLifetimeProbe (box);
    var parent = new Gtk.Box (Gtk.Orientation.VERTICAL, 0);
    parent.append (box);
    parent.remove (box);
    return reference;
}

void check_tool_group_lifetime () {
    string root;
    try { root = DirUtils.make_tmp ("protonplus-widget-lifetime-XXXXXX"); }
    catch (Error e) { error ("%s", e.message); }
    var launcher = new ProtonPlus.Models.Launcher ("Fixture",
        ProtonPlus.Models.Launcher.InstallationTypes.SYSTEM, "", { root }, "steam");
    var group = new ProtonPlus.Models.Group ("Proton", "", "", launcher, "proton");
    group.tools = new Gee.LinkedList<ProtonPlus.Models.Tool> ();
    group.tools.add (new ProtonPlus.Models.Tools.TinkerGame (group));
    for (var i = 0; i < 3; i++) {
        var reference = detach_tool_group (group);
        assert (reference.widget.get () == null);
        // Retired views must no longer receive model invalidations.
        group.invalidate_installed_state ();
    }
    assert (DirUtils.remove (root) == 0);
}

Gtk.Label? find_layout_label (Gtk.Widget widget, string text) {
    var label = widget as Gtk.Label;
    if (label != null && label.get_label () == text)
        return label;
    for (var child = widget.get_first_child (); child != null; child = child.get_next_sibling ()) {
        var found = find_layout_label (child, text);
        if (found != null)
            return found;
    }
    return null;
}

void check_game_column_alignment () {
    var model = new Gtk.StringList ({ "fixture" });
    var view = new Gtk.ColumnView (new Gtk.NoSelection (model));
    string[] headings = { "", "Game", "Compatibility" };
    string[] values = { "", "Fixture game", "Default" };
    for (int i = 0; i < headings.length; i++) {
        int column_index = i;
        var factory = new Gtk.SignalListItemFactory ();
        factory.setup.connect ((object) => {
            Gtk.Widget cell;
            if (column_index == 0) {
                cell = new ProtonPlus.Widgets.Games.GameSelectionCell (
                    (item, delta, lane) => false, (item) => false
                );
            } else if (column_index == 1) {
                cell = new ProtonPlus.Widgets.Games.GameTitleCell (
                    (item, delta, lane) => false, (item) => false,
                    (item) => false, (item) => {}
                );
            } else {
                cell = new ProtonPlus.Widgets.Games.GameCompatibilityCell ();
            }
            if (column_index > 0)
                ((Gtk.Label) cell.get_first_child ()).set_label (values[column_index]);
            ((Gtk.ListItem) object).set_child (cell);
        });
        var column = new Gtk.ColumnViewColumn (headings[i], factory);
        column.expand = i > 0;
        if (i > 0)
            column.sorter = new Gtk.StringSorter (null);
        view.append_column (column);
        if (i == 1)
            view.sort_by_column (column, Gtk.SortType.ASCENDING);
    }
    var window = new Gtk.Window () { default_width = 900, default_height = 240, child = view };
    window.present ();
    wait_for_widget_ui ("the game column labels to be allocated", () => {
        for (int i = 1; i < headings.length; i++) {
            if ((find_layout_label (view, headings[i])?.get_width () ?? 0) == 0 ||
                (find_layout_label (view, values[i])?.get_width () ?? 0) == 0)
                return false;
        }
        return true;
    });
    for (int i = 1; i < headings.length; i++) {
        var header = find_layout_label (view, headings[i]);
        var value = find_layout_label (view, values[i]);
        assert (header != null && value != null);
        Graphene.Rect header_bounds, value_bounds;
        assert (header.compute_bounds (view, out header_bounds));
        assert (value.compute_bounds (view, out value_bounds));
        assert (Math.fabs (header_bounds.origin.x - value_bounds.origin.x) <= 1.0);
    }
    window.destroy ();
}

void check_release_install_button () {
    string root;
    try { root = DirUtils.make_tmp ("protonplus-release-widget-XXXXXX"); }
    catch (Error e) { error ("%s", e.message); }
    var launcher = new ProtonPlus.Models.Launcher ("Fixture",
        ProtonPlus.Models.Launcher.InstallationTypes.SYSTEM, "", { root }, "fixture");
    var group = new ProtonPlus.Models.Group ("Fixture", "", "", launcher, "fixture");
    var tool = new ProtonPlus.Models.Tools.SteamTinkerLaunch (group);
    var release = new ProtonPlus.Models.Release ("Fixture release", "", "",
        new ProtonPlus.Models.Assets.Asset ("fixture.zip", "https://example.test/fixture.zip"),
        "https://example.test/release");
    var job = new ProtonPlus.Services.InstallJob (release, tool,
        ProtonPlus.Services.InstallJob.Mode.VERSIONED, Path.build_filename (root, "tool"));
    var row = new ProtonPlus.Widgets.Tools.ReleaseRow (job);
    var label = find_layout_label (row, "Install");
    assert (label != null);
    // Text-only actions must not retain an image showing a missing-icon fallback.
    var button = label.get_parent () as Gtk.Button;
    assert (button != null && button.get_child () == label);
    assert (DirUtils.remove (root) == 0);
}

void check_catalog_driven_controls () {
    var defaults = new LaunchOptionCatalog ();
    var definitions = new Gee.ArrayList<LaunchOptionMetadata> ();
    var wrappers = new Gee.ArrayList<LaunchWrapperDefinition> ();
    // A definition change must reach the real control without duplicating it
    // in a group constructor. This fixture changes text, tokens and line type.
    foreach (var metadata in defaults.get_ordered ()) {
        if (metadata.id != "desktop-game-profile") {
            definitions.add (metadata);
            continue;
        }
        definitions.add (new LaunchOptionMetadata (
            metadata.id, "Fixture profile", "Fixture profile details",
            metadata.category, metadata.subsection, metadata.display_rank,
            metadata.quick_setting, metadata.expertise, metadata.applicability,
            metadata.unavailable_reason, metadata.dependencies, metadata.aliases,
            { "--fixture-profile" }, LaunchLineType.ARGUMENT, metadata.command_order_rank,
            new LaunchOptionSemantics (
                LaunchOptionSemanticKind.GAME_ARGUMENT, LaunchPlaceholderPolicy.OPTIONAL,
                LaunchOptionEmissionMode.FIXED_TOKENS, "", "", { "--fixture-profile" },
                {}, "", {}, {}, {}, LaunchOptionApplicability.GENERIC, {}, false,
                LaunchOptionSupport.VERIFIED_CURRENT, true
            )
        ));
    }
    foreach (var wrapper in defaults.get_wrappers ())
        wrappers.add (wrapper);
    var catalog = new LaunchOptionCatalog.with_definitions (
        definitions.to_array (), wrappers.to_array ()
    );
    var presentations = new LaunchOptionPresentationRegistry (catalog);
    var handlers = new LaunchOptionsList ();
    var common = new Groups.CommonOptionsGroup (handlers, presentations);
    var profile = presentations.lookup ("desktop-game-profile");
    var row = profile.widgets[0] as Adw.ActionRow;
    assert (row != null && row.title == "Fixture profile");
    assert (row.subtitle == "Fixture profile details");
    assert (row.tooltip_text == row.subtitle);
    assert (profile.option.line_type == LaunchLineType.ARGUMENT);
    handlers.load_from_string ("%command% --fixture-profile");
    assert (profile.option.is_active ());
    var selection = profile.selection_sources[0].get_selection ();
    assert (selection != null && selection.option_id == "desktop-game-profile");
    var written = new LaunchCommandWriter (catalog).prepare_source (
        "%command%", { selection }, { "desktop-game-profile" }, {},
        new LaunchCommandCapabilityContext ()
    );
    assert (written.writing_allowed && written.launch_line == "%command% --fixture-profile");

    // Off/on recognition remains separate from the writer's one canonical
    // assignment. Loading the historical off token must not activate it.
    var amd = new Groups.GpuVendorAmdOptionsGroup (handlers, presentations);
    var shader_cache = presentations.lookup ("amd-shader-cache");
    handlers.load_from_string ("MESA_SHADER_CACHE_DISABLE=0 %command%");
    assert (!shader_cache.option.is_active ());
    handlers.load_from_string ("MESA_SHADER_CACHE_DISABLE=1 %command%");
    assert (shader_cache.option.is_active ());
    written = new LaunchCommandWriter (catalog).prepare_source (
        "%command%", { shader_cache.selection_sources[0].get_selection () },
        { "amd-shader-cache" }, {},
        new LaunchCommandCapabilityContext ({ LaunchOptionCapability.AMD })
    );
    assert (written.writing_allowed && written.launch_line == "MESA_SHADER_CACHE_DISABLE=1 %command%");

    var gamescope = new Wrappers.Gamescope (handlers, presentations);
    var wrapper_page = gamescope.create_page ();
    var fullscreen = presentations.lookup ("gamescope-fullscreen");
    row = fullscreen.widgets[0] as Adw.ActionRow;
    assert (row != null && row.title == catalog.lookup ("gamescope-fullscreen").title);
    assert (row.tooltip_text == catalog.lookup ("gamescope-fullscreen").description);
    assert (fullscreen.option.line_type == LaunchLineType.WRAPPER_ARGUMENT);
    handlers.load_from_string ("gamescope -f -- %command%");
    assert (fullscreen.option.is_active ());
    written = new LaunchCommandWriter (catalog).prepare_source (
        "%command%", {
            new LaunchCommandSelection ("launch-backend", {}, "gamescope"),
            fullscreen.selection_sources[0].get_selection ()
        }, { "launch-backend", "gamescope-fullscreen" }, {},
        new LaunchCommandCapabilityContext ({ LaunchOptionCapability.GAMESCOPE })
    );
    assert (written.writing_allowed && written.launch_line == "gamescope -f -- %command%");

    // Keep the owners alive until all unowned control adapters have been used.
    assert (common != null && amd != null && wrapper_page != null);
}

delegate bool WidgetMatch (Gtk.Widget widget);

Gtk.Widget? find_widget (Gtk.Widget widget, WidgetMatch match) {
    if (match (widget))
        return widget;
    for (var child = widget.get_first_child (); child != null; child = child.get_next_sibling ()) {
        var found = find_widget (child, match);
        if (found != null)
            return found;
    }
    return null;
}

void check_runtime_control_values () {
    var editor = new ProtonPlus.Widgets.Games.LaunchOptionsEditor.Box ();
    editor.set_capability_context (new LaunchCommandCapabilityContext ({
        LaunchOptionCapability.PROTON_OPTISCALER, LaunchOptionCapability.DXVK_FRAME_CONFIG,
        LaunchOptionCapability.AMD, LaunchOptionCapability.PROTON_FSR4, LaunchOptionCapability.PROTON_MLFG
    }));
    var source = "PROTON_USE_OPTISCALER='v0.9.0' PROTON_FSR4_UPGRADE=4.0.3 PROTON_MLFG_UPGRADE=0 "
        + "DXVK_CONFIG=\"dxvk.maxFrameRate=60\" %command% --custom";
    editor.set_text (source);
    var optiscaler = (Adw.EntryRow) find_widget (editor, widget => widget is Adw.EntryRow
        && ((Adw.EntryRow) widget).title == "OptiScaler integration");
    var fsr = (Adw.EntryRow) find_widget (editor, widget => widget is Adw.EntryRow
        && ((Adw.EntryRow) widget).title == "FSR 4 upgrade");
    var limit = (Adw.EntryRow) find_widget (editor, widget => widget is Adw.EntryRow
        && ((Adw.EntryRow) widget).title == "DXVK frame limiter");
    var mlfg = (LaunchOptionEnvCombo) find_widget (editor, widget => widget is LaunchOptionEnvCombo
        && ((LaunchOptionEnvCombo) widget).environment_variable == "PROTON_MLFG_UPGRADE");
    assert (optiscaler != null && optiscaler.text == "v0.9.0");
    assert (fsr != null && fsr.text == "4.0.3");
    assert (limit != null && limit.text == "60");
    assert (mlfg != null && mlfg.value == "0");
    assert (editor.prepare_write ().launch_line == source);
    limit.text = "-144";
    var written = editor.prepare_write ();
    assert (written.writing_allowed && written.launch_line.contains ("DXVK_CONFIG='dxvk.maxFrameRate = -144'"));
    assert (written.launch_line.contains ("PROTON_USE_OPTISCALER='v0.9.0' PROTON_FSR4_UPGRADE=4.0.3 PROTON_MLFG_UPGRADE=0"));
}

void check_inline_combo () {
    var editor = new ProtonPlus.Widgets.Games.LaunchOptionsEditor.Box ();
    var supported = new LaunchCommandCapabilityContext ({ LaunchOptionCapability.PROTON_WOW64 });
    var first = "PROTON_USE_WOW64='1' %command% --first";
    var second = "OTHER='keep spacing' %command% --second";
    editor.set_capability_context (supported);
    editor.set_text (first);
    var window = new Adw.Window () { content = editor };
    window.present ();

    var combo = find_widget (editor, widget => widget is LaunchOptionEnvCombo
        && ((LaunchOptionEnvCombo) widget).environment_variable == "PROTON_USE_WOW64") as LaunchOptionEnvCombo;
    assert (combo != null && combo.get_mapped () && combo.activatable && combo.value == "1");
    assert (combo.get_ancestor (typeof (Adw.ExpanderRow)) == null);
    assert (editor.prepare_write ().launch_line == first);
    var remove = find_widget (combo, widget => widget is Gtk.Button
        && widget.tooltip_text == "Remove WoW64 mode") as Gtk.Button;
    assert (remove != null && remove.get_mapped ());

    var popover = find_widget (combo, widget => widget is Gtk.Popover) as Gtk.Popover;
    assert (popover != null);
    wait_for_widget_ui ("the WoW64 row allocation", () => combo.get_width () > 0);
    combo.activate ();
    wait_for_widget_ui ("the WoW64 popover to open", () => popover.get_mapped ());
    editor.set_capability_context (new LaunchCommandCapabilityContext ({ LaunchOptionCapability.PROTON }));
    wait_for_widget_ui ("the WoW64 popover to close", () => !popover.visible);
    assert (!combo.activatable && !popover.visible && remove.is_sensitive ());
    combo.activate ();
    assert (!popover.visible && editor.prepare_write ().launch_line == first);
    remove.clicked ();
    assert (!combo.visible && editor.prepare_write ().launch_line == "--first");

    editor.set_capability_context (supported);
    editor.set_text ("");
    editor.set_preview_sources ({ "First", "Second" }, { first, second });
    assert (combo.visible && combo.activatable && combo.subtitle.contains ("Varies by game"));
    combo.value = "0";
    assert (editor.prepare_write_for_source (first).launch_line == "PROTON_USE_WOW64=0 %command% --first");
    assert (editor.prepare_write_for_source (second).launch_line == "OTHER='keep spacing' PROTON_USE_WOW64=0 %command% --second");
    window.destroy ();
}

void check_launch_options_draft () {
    var steam = new ProtonPlus.Models.Launchers.Steam (ProtonPlus.Models.Launcher.InstallationTypes.SYSTEM);
    var first = new ProtonPlus.Models.Games.Steam.non_steam (100, "First <fixture>",
        "FIRST='quoted one' %command% --first --first", "Default", steam);
    var second = new ProtonPlus.Models.Games.Steam.non_steam (200, "Second fixture",
        "SECOND=\"quoted two\" %command% --second", "Default", steam);
    var model = new ListStore (typeof (ProtonPlus.Models.CompatibilityTool));
    model.append (new ProtonPlus.Models.CompatibilityTool ("Default", "Default", "",
        ProtonPlus.Models.CompatibilityToolRuntimeKind.PROTON));
    var expression = new Gtk.PropertyExpression (typeof (ProtonPlus.Models.CompatibilityTool), null, "display-title");
    var view = new ProtonPlus.Widgets.Games.MassEditView (new Gtk.MenuButton ());
    view.load ({
        new ProtonPlus.Widgets.Games.GameListItem (first),
        new ProtonPlus.Widgets.Games.GameListItem (second)
    }, model, expression, false, true);
    var window = new Adw.Window () { content = view };
    window.present ();

    var apply = (Gtk.Button) find_widget (view, (widget) => widget is Gtk.Button
        && ((Gtk.Button) widget).label == "Apply Changes");
    var clear = (Gtk.Button) find_widget (view, (widget) => widget is Gtk.Button
        && widget.tooltip_text == "Clear Launch Options");
    assert (apply != null && clear != null);
    assert (!apply.sensitive && clear.sensitive);
    var editor = (ProtonPlus.Widgets.Games.LaunchOptionsEditor.Box)
        find_widget (view, (widget) => widget is ProtonPlus.Widgets.Games.LaunchOptionsEditor.Box);
    assert (editor != null);
    var latency = (Adw.ActionRow) find_widget (editor, (widget) => widget is Adw.ActionRow
        && ((Adw.ActionRow) widget).title == "PulseAudio latency"
        && find_widget (widget, child => child is Gtk.Entry) != null);
    assert (latency != null);
    var latency_entry = (Gtk.Entry) find_widget (latency, (widget) => widget is Gtk.Entry);
    assert (latency_entry != null && find_widget (latency, widget => widget is Gtk.Switch) == null);
    var remove_latency = find_widget (latency, widget => widget is Gtk.Button
        && widget.get_tooltip_text () == "Remove PulseAudio latency") as Gtk.Button;
    assert (remove_latency != null);

    latency_entry.text = "123";
    assert (apply.sensitive);
    var first_write = editor.prepare_write_for_source (first.launch_options);
    var second_write = editor.prepare_write_for_source (second.launch_options);
    assert (first_write.launch_line == "FIRST='quoted one' PULSE_LATENCY_MSEC=123 %command% --first --first");
    assert (second_write.launch_line == "SECOND=\"quoted two\" PULSE_LATENCY_MSEC=123 %command% --second");
    var preview = (Gtk.ToggleButton) find_widget (view, widget => widget is Gtk.ToggleButton
        && ((Gtk.ToggleButton) widget).label == "Command preview");
    assert (preview != null && !preview.active);
    assert (find_widget (view, widget => widget is Gtk.Label
        && ((Gtk.Label) widget).get_text ().contains (first_write.launch_line)
        && ((Gtk.Label) widget).get_text ().contains (second_write.launch_line)) != null);

    latency_entry.text = "";
    assert (latency_entry.has_css_class ("error"));
    assert (latency.subtitle.contains ("30") && latency.subtitle.contains ("360"));
    assert (!apply.sensitive && !editor.writing_allowed && !preview.active);
    var blocker = find_widget (view, widget => widget.has_css_class ("launch-options-blocker"));
    var blocker_message = blocker?.get_first_child () as Gtk.Label;
    assert (blocker_message != null && blocker.visible && blocker_message.label.contains ("First <fixture>"));
    assert (!blocker_message.use_markup && !blocker.is_ancestor (editor));
    var tool_switch = (Adw.SwitchRow) find_widget (view, (widget) => widget is Adw.SwitchRow
        && ((Adw.SwitchRow) widget).title == "Change compatibility tool");
    var tool_row = (ProtonPlus.Widgets.Games.CompatibilityToolRow) find_widget (view,
        (widget) => widget is ProtonPlus.Widgets.Games.CompatibilityToolRow);
    assert (tool_switch != null && tool_row != null);
    tool_switch.active = true;
    tool_row.selected = 0;
    assert (!apply.sensitive);
    remove_latency.clicked ();
    assert (!latency.visible && !latency_entry.has_css_class ("error"));
    assert (apply.sensitive);
    tool_switch.active = false;
    assert (!apply.sensitive);

    clear.clicked ();
    assert (apply.sensitive && editor.writing_allowed);
    var cleared = editor.prepare_write_for_source (first.launch_options);
    assert (cleared.requires_persistence && cleared.launch_line == "");
    assert (first.launch_options == "FIRST='quoted one' %command% --first --first");
    assert (second.launch_options == "SECOND=\"quoted two\" %command% --second");
    latency_entry.text = "101";
    assert (editor.prepare_write_for_source (first.launch_options).launch_line == "PULSE_LATENCY_MSEC=101 %command%");

    var saved = "FIRST='quoted one' PULSE_LATENCY_MSEC='90' %command% --first --first";
    editor.set_text (saved);
    assert (latency.visible && latency_entry.text == "90");
    assert (editor.prepare_write ().launch_line == saved);
    remove_latency.clicked ();
    assert (editor.prepare_write ().launch_line == first.launch_options);

    editor.set_capability_context (new LaunchCommandCapabilityContext ({
        LaunchOptionCapability.AMD, LaunchOptionCapability.LOW_LATENCY_LAYER
    }));
    editor.set_text (first.launch_options);
    editor.set_preview_sources ({ "First <fixture>", "Second fixture" },
        { first.launch_options, second.launch_options });
    var add_option = find_widget (view, widget => widget is Gtk.Button
        && ((Gtk.Button) widget).label == "Add launch option") as Gtk.Button;
    assert (add_option != null);
    add_option.clicked ();
    assert (window.visible_dialog != null);
    var reflex_option = find_widget (window.visible_dialog, widget => widget is Adw.ActionRow
        && ((Adw.ActionRow) widget).title == "AMD Reflex preset: allow DXVK-NVAPI");
    assert (reflex_option != null && reflex_option.activate ());
    assert (!apply.sensitive && !editor.writing_allowed);
    var message = "“AMD Reflex preset: allow DXVK-NVAPI” requires “Use Reflex in the Vulkan low-latency layer”.";
    assert (blocker.visible && blocker_message.label.contains (message));
    var add_dependencies = find_widget (blocker, widget => widget is Gtk.Button
        && ((Gtk.Button) widget).label == "Add required options") as Gtk.Button;
    assert (add_dependencies != null && add_dependencies.visible);
    add_dependencies.clicked ();
    assert (!blocker.visible && !add_dependencies.visible && apply.sensitive && editor.writing_allowed);
    first_write = editor.prepare_write_for_source (first.launch_options);
    second_write = editor.prepare_write_for_source (second.launch_options);
    foreach (var result in new LaunchCommandWriteResult[] { first_write, second_write }) {
        assert (result.writing_allowed && result.launch_line.contains ("LOW_LATENCY_LAYER=1")
            && result.launch_line.contains ("LOW_LATENCY_LAYER_REFLEX=1")
            && result.launch_line.contains ("DXVK_NVAPI_ALLOW_OTHER_DRIVERS=1"));
    }
    assert (first_write.launch_line.has_prefix ("FIRST='quoted one' ")
        && first_write.launch_line.has_suffix (" %command% --first --first"));
    assert (second_write.launch_line.has_prefix ("SECOND=\"quoted two\" ")
        && second_write.launch_line.has_suffix (" %command% --second"));

    editor.set_capability_context (new LaunchCommandCapabilityContext ({
        LaunchOptionCapability.AMD, LaunchOptionCapability.LOW_LATENCY_LAYER,
        LaunchOptionCapability.GAME_PERFORMANCE
    }));
    var grouped_options = "DXVK_NVAPI_ALLOW_OTHER_DRIVERS=1 PROTON_FORCE_NVAPI=1 GAME_PERFORMANCE_SCREENSAVER_ON=1 ";
    var first_grouped = grouped_options + first.launch_options;
    var second_grouped = grouped_options + second.launch_options;
    editor.set_text (first_grouped);
    editor.set_preview_sources ({ "First <fixture>", "Second fixture" }, { first_grouped, second_grouped });
    latency_entry.text = "120";
    assert (blocker.visible && blocker_message.label == "3 launch options have unmet requirements.");
    assert (add_dependencies.visible && add_dependencies.label == "Add required options");
    add_dependencies.clicked ();
    assert (!blocker.visible && apply.sensitive);
    foreach (var source in new string[] { first_grouped, second_grouped }) {
        var result = editor.prepare_write_for_source (source);
        assert (result.writing_allowed && result.launch_line.contains ("game-performance %command%"));
        assert (result.launch_line.split ("LOW_LATENCY_LAYER=1").length == 2);
        assert (result.launch_line.split ("LOW_LATENCY_LAYER_REFLEX=1").length == 2);
        assert (result.launch_line.contains ("PULSE_LATENCY_MSEC=120"));
    }

    editor.set_capability_context (new LaunchCommandCapabilityContext ({
        LaunchOptionCapability.AMD, LaunchOptionCapability.PROTON_FSR4, LaunchOptionCapability.PROTON_MLFG,
        LaunchOptionCapability.GAME_PERFORMANCE
    }));
    editor.set_text ("GAME_PERFORMANCE_SCREENSAVER_ON=1 " + first.launch_options);
    var mlfg = find_widget (view, widget => widget is LaunchOptionEnvCombo
        && ((LaunchOptionEnvCombo) widget).environment_variable == "PROTON_MLFG_UPGRADE") as LaunchOptionEnvCombo;
    var fsr = find_widget (view, widget => widget is Adw.EntryRow
        && ((Adw.EntryRow) widget).title == "FSR 4 upgrade") as Adw.EntryRow;
    assert (mlfg != null && fsr != null);
    mlfg.value = "1";
    assert (blocker.visible && blocker_message.label == "2 launch options have unmet requirements.");
    assert (add_dependencies.visible && add_dependencies.label == "Add required options");
    add_dependencies.clicked ();
    assert (add_dependencies.visible && add_dependencies.label == "Configure FSR 4 upgrade");
    add_dependencies.clicked ();
    var fsr_row = fsr.get_ancestor (typeof (Adw.ExpanderRow)) as Adw.ExpanderRow;
    assert (fsr_row != null && fsr_row.visible && fsr_row.expanded);
    assert (fsr.text == "" && !apply.sensitive);
    fsr.text = "1";
    assert (!add_dependencies.visible && apply.sensitive);
    window.destroy ();
}

void check_launch_option_blocker_layout () {
    var display = Gdk.Display.get_default ();
    var css = ProtonPlus.Utils.ThemeManager.load_stylesheet ("style");
    Gtk.StyleContext.add_provider_for_display (display, css, Gtk.STYLE_PROVIDER_PRIORITY_APPLICATION);

    var view = new ProtonPlus.Widgets.Games.MassEditView (new Gtk.MenuButton ());
    var blocker = find_widget (view, widget => widget.has_css_class ("launch-options-blocker"));
    assert (blocker != null && !blocker.visible);
    var message = blocker.get_first_child () as Gtk.Label;
    var action = message?.get_next_sibling () as Gtk.Button;
    assert (message != null && message.xalign == 0 && action != null);
    action.label = "Add required options";
    action.visible = true;
    blocker.visible = true;

    var viewport = new Adw.Clamp () {
        maximum_size = 1500, tightening_threshold = 1500, width_request = 1500, child = view
    };
    var window = new Adw.Window () { default_width = 1500, default_height = 640, content = viewport };
    window.present ();
    wait_for_widget_ui ("the launch option blocker to be mapped", () => message.get_mapped () && action.get_mapped ());
    var clock = window.get_frame_clock ();
    assert (clock != null);
    foreach (int width in new int[] { 1500, 430 }) {
        viewport.maximum_size = width;
        viewport.tightening_threshold = width;
        viewport.width_request = width;
        float left_edge = -1;
        foreach (var text in new string[] { "2 launch options have unmet requirements.",
            "“AMD Reflex preset: allow DXVK-NVAPI” requires “Use Reflex in the Vulkan low-latency layer”." }) {
            bool painted = false;
            var painted_handler = clock.after_paint.connect (() => { painted = true; });
            message.label = text;
            wait_for_widget_ui ("the launch option blocker layout to be painted", () => painted);
            clock.disconnect (painted_handler);
            Graphene.Rect message_bounds, action_bounds;
            assert (message.get_mapped () && action.get_mapped ());
            assert (message.compute_bounds (blocker, out message_bounds));
            assert (action.compute_bounds (blocker, out action_bounds));
            if (left_edge < 0)
                left_edge = message_bounds.origin.x;
            assert (message_bounds.origin.x == left_edge);
            if (width == 1500)
                assert (message_bounds.origin.x + message_bounds.size.width <= action_bounds.origin.x);
            else {
                assert (blocker.get_width () <= width);
                assert (message_bounds.origin.y + message_bounds.size.height <= action_bounds.origin.y);
            }
        }
    }
    assert (blocker.child_focus (Gtk.DirectionType.TAB_FORWARD));
    window.destroy ();
    Gtk.StyleContext.remove_provider_for_display (display, css);
}

void check_typed_arguments_and_resolution () {
    ProtonPlus.Globals.GAMESCOPE_INSTALLED = true;
    var editor = new ProtonPlus.Widgets.Games.LaunchOptionsEditor.Box ();
    editor.set_capability_context (new LaunchCommandCapabilityContext ({ LaunchOptionCapability.GAMESCOPE }));
    editor.set_text ("gamescope -W 1700 -H 1000 -- %command% --game");
    var additional = (Adw.EntryRow) find_widget (editor, (widget) => widget is Adw.EntryRow
        && ((Adw.EntryRow) widget).title == "Additional Gamescope arguments");
    var width = (Gtk.Entry) find_widget (editor, (widget) => widget is Gtk.Entry && widget.tooltip_text == "Width");
    assert (additional != null && width != null);

    width.text = "1800";
    additional.text = "--output 'space name'";
    var write = editor.prepare_write ();
    assert (editor.writing_allowed && write.requires_persistence);
    assert (write.launch_line == "gamescope -W 1800 -H 1000 --output 'space name' -- %command% --game");
    width.text = "3";
    assert (width.has_css_class ("error") && !editor.writing_allowed);
    width.text = "1800";
    additional.text = "--output 'unclosed";
    assert (additional.has_css_class ("error") && !editor.writing_allowed);
    additional.text = "--output 'space name'";
    assert (editor.writing_allowed);

    editor.set_text ("gamescope --custom 'value' -r '120' --framerate-limit='60' -- %command%");
    var refresh = find_widget (editor, widget => widget is Adw.ActionRow
        && ((Adw.ActionRow) widget).title == "Nested refresh rate"
        && find_widget (widget, child => child is Gtk.Entry) != null);
    var fps = find_widget (editor, widget => widget is Adw.ActionRow
        && ((Adw.ActionRow) widget).title == "Frame limit"
        && find_widget (widget, child => child is Gtk.Entry) != null);
    assert (refresh != null && fps != null);
    var refresh_input = (Gtk.Entry) find_widget (refresh, widget => widget is Gtk.Entry);
    var fps_input = (Gtk.Entry) find_widget (fps, widget => widget is Gtk.Entry);
    assert (refresh_input != null && refresh_input.text == "120");
    assert (fps_input != null && fps_input.text == "60");
    assert (find_widget (refresh, widget => widget is Gtk.Switch) == null);
    assert (refresh.get_ancestor (typeof (Adw.ExpanderRow)) == null);
    fps_input.text = "45";
    assert (editor.prepare_write ().launch_line
        == "gamescope --custom 'value' -r '120' --framerate-limit 45 -- %command%");

    editor.set_text ("");
    assert (!editor.can_clear);
    editor.set_preview_sources ({ "First", "Second" }, { "--first --first", "%command% '--second value'" });
    assert (editor.can_clear);
    var add_argument = (Gtk.Button) find_widget (editor, (widget) => widget is Gtk.Button
        && widget.tooltip_text == "Add custom launch option");
    assert (add_argument != null);
    add_argument.clicked ();
    var argument = (Adw.EntryRow) find_widget (editor, (widget) => widget is Adw.EntryRow
        && ((Adw.EntryRow) widget).title == "Launch option");
    assert (argument != null);
    argument.text = "--new 'two words'";
    assert (argument.has_css_class ("error") && !editor.writing_allowed);
    argument.text = "--new='two words'";
    assert (editor.writing_allowed && editor.has_changes_to_write);
    assert (editor.prepare_write_for_source ("--first --first").launch_line == "--first --first --new='two words'");
    assert (editor.prepare_write_for_source ("%command% '--second value'").launch_line
        == "%command% '--second value' --new='two words'");
    ProtonPlus.Globals.GAMESCOPE_INSTALLED = false;
}

void check_custom_option_placement () {
    var editor = new ProtonPlus.Widgets.Games.LaunchOptionsEditor.Box ();
    editor.set_capability_context (new LaunchCommandCapabilityContext ());
    editor.set_text ("EXAMPLE='old value' %command% --game");
    var window = new Adw.Window () { content = editor };
    window.present ();

    var options = find_widget (editor, widget => widget is Adw.ExpanderRow
        && ((Adw.ExpanderRow) widget).title == "Custom launch options") as Adw.ExpanderRow;
    assert (options != null && options.visible);
    var assignment = find_widget (options, widget => widget is Adw.EntryRow
        && ((Adw.EntryRow) widget).text == "EXAMPLE='old value'") as Adw.EntryRow;
    var argument = find_widget (options, widget => widget is Adw.EntryRow
        && ((Adw.EntryRow) widget).text == "--game") as Adw.EntryRow;
    assert (assignment != null && argument != null);
    var assignment_position = find_widget (assignment, widget => widget is Gtk.DropDown) as Gtk.DropDown;
    var argument_position = find_widget (argument, widget => widget is Gtk.DropDown) as Gtk.DropDown;
    assert (assignment_position.selected == 0 && argument_position.selected == 1);
    assignment_position.selected = 1;
    assert (editor.prepare_write ().launch_line == "%command% --game EXAMPLE='old value'");
    assignment_position.selected = 0;
    assert (!editor.is_dirty);

    argument_position.selected = 0;
    assert (argument.has_css_class ("error") && !editor.writing_allowed);
    argument.text = "SECOND=1";
    assert (editor.prepare_write ().launch_line == "EXAMPLE='old value' SECOND=1 %command%");

    var add = find_widget (options, widget => widget is Gtk.Button
        && widget.tooltip_text == "Add custom launch option") as Gtk.Button;
    add.clicked ();
    var added = find_widget (options, widget => widget is Adw.EntryRow
        && ((Adw.EntryRow) widget).text == "") as Adw.EntryRow;
    added.text = "PROTON_FSR4_INDICATOR=1";
    assert (editor.prepare_write ().launch_line == "EXAMPLE='old value' SECOND=1 %command% PROTON_FSR4_INDICATOR=1");
    var added_position = find_widget (added, widget => widget is Gtk.DropDown) as Gtk.DropDown;
    added_position.selected = 0;
    assert (editor.prepare_write ().launch_line == "EXAMPLE='old value' SECOND=1 PROTON_FSR4_INDICATOR=1 %command%");

    editor.set_text ("ORIGINAL=1 %command% --game");
    var remove_all = find_widget (options, widget => widget is Gtk.Button
        && widget.tooltip_text == "Remove Custom launch options") as Gtk.Button;
    assert (remove_all != null && remove_all.get_mapped () && remove_all.sensitive);
    remove_all.clicked ();
    assert (editor.prepare_write ().launch_line == "");

    var first = "FIRST=1 %command% --first";
    var second = "--second";
    editor.set_text ("");
    editor.set_preview_sources ({ "First", "Second" }, { first, second });
    assert (remove_all.get_mapped () && remove_all.sensitive);
    remove_all.clicked ();
    assert (editor.prepare_write_for_source (first).launch_line == "");
    assert (editor.prepare_write_for_source (second).launch_line == "");
    add.clicked ();
    added = find_widget (options, widget => widget is Adw.EntryRow
        && ((Adw.EntryRow) widget).text == "") as Adw.EntryRow;
    added.text = "SHARED=1";
    added_position = find_widget (added, widget => widget is Gtk.DropDown) as Gtk.DropDown;
    added_position.selected = 0;
    assert (editor.prepare_write_for_source (first).launch_line == "SHARED=1 %command%");
    assert (editor.prepare_write_for_source (second).launch_line == "SHARED=1 %command%");
    window.destroy ();
}

void check_scopebuddy_controls () {
    ProtonPlus.Globals.SCOPEBUDDY_INSTALLED = true;
    var editor = new ProtonPlus.Widgets.Games.LaunchOptionsEditor.Box ();
    editor.set_capability_context (new LaunchCommandCapabilityContext ({ LaunchOptionCapability.SCOPEBUDDY }));
    editor.set_text ("SCB_CONF=\"Desk Mode.conf\" SCB_APPENDMODE=1 SCB_DEBUG=1 scb --example='keep me' -- %command%");

    var profile = (Adw.EntryRow) find_widget (editor, widget => widget is Adw.EntryRow
        && ((Adw.EntryRow) widget).title == "Configuration profile");
    var merge = (Adw.ComboRow) find_widget (editor, widget => widget is Adw.ComboRow
        && ((Adw.ComboRow) widget).title == "Config argument merge");
    var extra = (Adw.EntryRow) find_widget (editor, widget => widget is Adw.EntryRow
        && ((Adw.EntryRow) widget).title == "Additional ScopeBuddy arguments");
    assert (profile != null && profile.text == "Desk Mode.conf");
    assert (merge != null && merge.selected == 2);
    assert (extra != null && extra.text == "--example='keep me'");
    assert (!editor.is_dirty);

    profile.text = "Monitor.conf";
    merge.selected = 1;
    assert (editor.prepare_write ().launch_line
        == "SCB_DEBUG=1 SCB_CONF=Monitor.conf SCB_APPENDMODE=0 scb --example='keep me' -- %command%");
    extra.text = "--";
    assert (!editor.writing_allowed);
    ProtonPlus.Globals.SCOPEBUDDY_INSTALLED = false;
}

void check_custom_wrapper_draft () {
    ProtonPlus.Globals.GAMESCOPE_INSTALLED = true;
    var editor = new ProtonPlus.Widgets.Games.LaunchOptionsEditor.Box ();
    editor.set_capability_context (new LaunchCommandCapabilityContext ({ LaunchOptionCapability.GAMESCOPE }));
    var field = (Adw.EntryRow) find_widget (editor, (widget) => widget is Adw.EntryRow
        && ((Adw.EntryRow) widget).title == "Custom wrapper");
    assert (field != null && field.visible);

    string program = "\"/tmp/Goverlay Config/bgmod\"";
    editor.set_text ("");
    editor.set_preview_sources ({ "First", "Second <fixture>" }, { "--tag --tag", "LOCAL=1 %command% --second" });
    field.text = program + " %command% %command%";
    assert (field.has_css_class ("error") && !editor.writing_allowed);
    field.text = program + " %command%";
    assert (!field.has_css_class ("error") && editor.writing_allowed);
    var first = editor.prepare_write_for_source ("--tag --tag");
    var second = editor.prepare_write_for_source ("LOCAL=1 %command% --second");
    assert (first.launch_line == program + " %command% --tag --tag");
    assert (second.launch_line == "LOCAL=1 " + program + " %command% --second");

    editor.set_preview_sources ({ "First", "Conflicting <fixture>" }, { "--tag --tag", "/tmp/different %command%" });
    assert (!editor.writing_allowed);
    assert (editor.prepare_write_for_source ("/tmp/different %command%").status
        == LaunchCommandWriteStatus.BLOCKED_CUSTOM_WRAPPER_CONFLICT);

    var nested = "gamescope -r 60 -- " + program + " %command% -r 75";
    editor.set_text (nested);
    assert (field.text == program && !editor.is_dirty);
    var refresh_rate = (Adw.ActionRow) find_widget (editor, (widget) => widget is Adw.ActionRow
        && ((Adw.ActionRow) widget).title == "Nested refresh rate"
        && ((Adw.ActionRow) widget).subtitle.contains ("Gamescope — "));
    assert (refresh_rate != null);
    var rate_entry = (Gtk.Entry) find_widget (refresh_rate, (widget) => widget is Gtk.Entry);
    assert (rate_entry != null && rate_entry.text == "60");
    rate_entry.text = "90";
    assert (editor.prepare_write ().launch_line == nested.replace ("-r 60", "-r 90"));
    field.text = "";
    assert (editor.prepare_write ().launch_line == "gamescope -r 90 -- %command% -r 75");
    editor.clear ();
    field.text = program;
    assert (editor.prepare_write ().launch_line == program + " %command%");

    editor.set_capability_context (new LaunchCommandCapabilityContext ({ LaunchOptionCapability.GAME_PERFORMANCE }));
    editor.set_text ("/tmp/wrapper --label game-performance %command%");
    var performance = (Adw.ActionRow) find_widget (editor, (widget) => widget is Adw.ActionRow
        && ((Adw.ActionRow) widget).title == "CachyOS game-performance");
    assert (performance != null && !performance.visible);
    var performance_command = "GAME_PERFORMANCE_SCREENSAVER_ON=1 game-performance %command%";
    editor.set_text (performance_command);
    var screensaver = (Adw.ActionRow) find_widget (editor, widget => widget is Adw.ActionRow
        && ((Adw.ActionRow) widget).title == "Allow the screensaver during play");
    assert (performance.visible && screensaver != null && screensaver.visible);
    assert (performance.subtitle.has_prefix ("Temporarily requests the performance power profile"));
    assert (screensaver.subtitle == "Allows the screensaver to activate normally during play. Requires CachyOS game-performance.");
    assert (screensaver.tooltip_text == screensaver.subtitle);
    assert (editor.prepare_write ().launch_line == performance_command);
    ProtonPlus.Globals.GAMESCOPE_INSTALLED = false;

    editor.set_text ("PROTON_PRIORITY_HIGH='1' TEST_ENV=original %command% --custom");
    var priority = (Adw.ActionRow) find_widget (editor, (widget) => widget is Adw.ActionRow
        && ((Adw.ActionRow) widget).title == "High process priority");
    assert (priority != null && priority.visible);
    var remove = find_widget (priority, widget => widget is Gtk.Button && widget.tooltip_text == "Remove High process priority") as Gtk.Button;
    assert (remove != null);
    var window = new Adw.Window () { content = editor };
    window.present ();
    remove.clicked ();
    assert (!priority.visible);
    assert (editor.prepare_write ().launch_line == "TEST_ENV=original %command% --custom");
    window.destroy ();
}

private delegate bool WidgetTestCondition ();

void wait_for_widget_ui (string phase, WidgetTestCondition completed) {
    var deadline = get_monotonic_time () + 5000000;
    while (!completed () && get_monotonic_time () < deadline) {
        while (MainContext.default ().iteration (false)) {
        }
        Thread.usleep (10000);
    }
    if (!completed ())
        GLib.error ("Timed out while waiting for %s", phase);
}

private class MissingLsfgVkSetupFixture : Object, ProtonPlus.Services.LsfgVkProbeBackend {
    public async string? inspect (string[] argv, Cancellable cancellable) {
        return "native\nmissing\nmissing\n";
    }
}

void check_lsfg_vk_batch () {
    var steam = new ProtonPlus.Models.Launchers.Steam (ProtonPlus.Models.Launcher.InstallationTypes.SYSTEM);
    var first = new ProtonPlus.Models.Games.Steam.non_steam (100, "First",
        "FOO='raw value' LSFGVK_PROFILE=old DISABLE_LSFGVK=0 %command% --first", "Default", steam);
    var second = new ProtonPlus.Models.Games.Steam.non_steam (200, "Second",
        "LSFGVK_PROFILE='other value' %command% --second", "Default", steam);
    var model = new ListStore (typeof (ProtonPlus.Models.CompatibilityTool));
    model.append (new ProtonPlus.Models.CompatibilityTool ("Default", "Default", "",
        ProtonPlus.Models.CompatibilityToolRuntimeKind.PROTON));
    var expression = new Gtk.PropertyExpression (typeof (ProtonPlus.Models.CompatibilityTool), null, "display-title");
    var probe = new ProtonPlus.Services.LsfgVkSetupProbe (new MissingLsfgVkSetupFixture ());
    var view = new ProtonPlus.Widgets.Games.MassEditView (new Gtk.MenuButton (), probe);
    view.load ({
        new ProtonPlus.Widgets.Games.GameListItem (first),
        new ProtonPlus.Widgets.Games.GameListItem (second)
    }, model, expression, false, true);
    var window = new Adw.Window () { content = view };
    window.present ();
    var editor = find_widget (view, widget => widget is ProtonPlus.Widgets.Games.LaunchOptionsEditor.Box)
        as ProtonPlus.Widgets.Games.LaunchOptionsEditor.Box;
    var lsfg = find_widget (editor, widget => widget is Adw.ExpanderRow
        && ((Adw.ExpanderRow) widget).title == "lsfg-vk frame generation") as Adw.ExpanderRow;
    var reset = find_widget (view, widget => widget is Gtk.Button && widget.tooltip_text == "Reset Changes") as Gtk.Button;
    var clear = find_widget (view, widget => widget is Gtk.Button && widget.tooltip_text == "Clear Launch Options") as Gtk.Button;
    var apply = find_widget (view, widget => widget is Gtk.Button && ((Gtk.Button) widget).label == "Apply Changes") as Gtk.Button;
    var automatic = find_widget (lsfg, widget => widget is Adw.ActionRow && ((Adw.ActionRow) widget).title == "Automatic")
        as Adw.ActionRow;
    var force = find_widget (lsfg, widget => widget is Adw.ActionRow && ((Adw.ActionRow) widget).title == "Enabled")
        as Adw.ActionRow;
    var entry = find_widget (lsfg, widget => widget is Adw.EntryRow && ((Adw.EntryRow) widget).title == "Profile name")
        as Adw.EntryRow;
    assert (lsfg.visible && lsfg.subtitle.contains ("Mixed") && !apply.sensitive);
    assert (editor.prepare_write_for_source (first.launch_options).launch_line == first.launch_options);

    var missing = new ProtonPlus.Services.LsfgVkSetup (ProtonPlus.Services.LsfgVkAvailability.MISSING);
    var setup_row = find_widget (lsfg, widget => widget is Adw.ActionRow && ((Adw.ActionRow) widget).title == "Setup")
        as Adw.ActionRow;
    wait_for_widget_ui ("the fixture setup result", () =>
        setup_row.subtitle == "Vulkan layer missing · lsfg-vk.dll missing");
    editor.set_lsfg_vk_setup (missing, true);
    var guide = find_widget (setup_row, widget => widget is Gtk.LinkButton) as Gtk.LinkButton;
    assert (setup_row.subtitle == "Vulkan layer missing · lsfg-vk.dll unverified");
    assert (guide.uri == ProtonPlus.Services.LsfgVkSetup.FLATPAK_GUIDE);
    assert (!force.activatable_widget.sensitive);

    var legacy = new ProtonPlus.Services.LsfgVkSetup (ProtonPlus.Services.LsfgVkAvailability.LEGACY_LAYER);
    editor.set_lsfg_vk_setup (legacy, true);
    assert (setup_row.subtitle == "lsfg-vk 1.x detected. Upgrade to lsfg-vk 2.x to use ProtonPlus profile controls.");
    assert (guide.uri == ProtonPlus.Services.LsfgVkSetup.UPGRADE_GUIDE);
    assert (!force.activatable_widget.sensitive);
    assert (!apply.sensitive && editor.prepare_write_for_source (first.launch_options).launch_line == first.launch_options);

    ((Gtk.CheckButton) automatic.activatable_widget).active = true;
    var first_write = editor.prepare_write_for_source (first.launch_options);
    var second_write = editor.prepare_write_for_source (second.launch_options);
    assert (first_write.launch_line == "FOO='raw value' %command% --first");
    assert (second_write.launch_line == "--second");
    assert (apply.sensitive && editor.writing_allowed);
    assert (find_widget (view, widget => widget is Gtk.Label
        && ((Gtk.Label) widget).get_text ().contains (first_write.launch_line)
        && ((Gtk.Label) widget).get_text ().contains (second_write.launch_line)) != null);

    reset.clicked ();
    assert (!apply.sensitive && lsfg.subtitle.contains ("Mixed"));
    editor.set_lsfg_vk_setup (new ProtonPlus.Services.LsfgVkSetup (), true);
    assert (force.activatable_widget.sensitive);
    assert (guide.uri == ProtonPlus.Services.LsfgVkSetup.FLATPAK_GUIDE);
    ((Gtk.CheckButton) force.activatable_widget).active = true;
    assert (!apply.sensitive && !editor.writing_allowed);
    var name = "  Café's \"TV\"  ";
    entry.text = name;
    assert (apply.sensitive);
    var parser = new LaunchCommandParser ();
    foreach (var game in new ProtonPlus.Models.Games.Steam[] { first, second }) {
        var output = editor.prepare_write_for_source (game.launch_options);
        var state = LsfgVkOptions.from_command (parser.parse (output.launch_line));
        assert (output.requires_persistence && state.profile == name && state.disable == null);
    }
    clear.clicked ();
    assert (editor.prepare_write_for_source (first.launch_options).launch_line == "");
    assert (editor.prepare_write_for_source (second.launch_options).launch_line == "");
    reset.clicked ();
    assert (!apply.sensitive && lsfg.subtitle.contains ("Mixed"));

    var only_disabled = "DISABLE_LSFGVK=0 %command% --keep";
    editor.set_text (only_disabled);
    editor.set_lsfg_vk_setup (missing, true);
    assert (lsfg.visible && lsfg.subtitle.contains ("Disabled"));
    var remove = find_widget (lsfg, widget => widget is Gtk.Button &&
        widget.tooltip_text == "Remove lsfg-vk frame generation") as Gtk.Button;
    assert (remove.activate_action ("launch-options.remove", "s", LsfgVkOptions.PROFILE_ID));
    assert (!lsfg.visible);
    assert (editor.prepare_write ().launch_line == "--keep");

    var add = find_widget (view, widget => widget is Gtk.Button && ((Gtk.Button) widget).label == "Add launch option")
        as Gtk.Button;
    add.clicked ();
    var choice = find_widget (window.visible_dialog, widget => widget is Adw.ActionRow &&
        ((Adw.ActionRow) widget).title == "lsfg-vk frame generation");
    assert (choice != null);
    var section = choice.get_ancestor (typeof (Adw.PreferencesGroup)) as Adw.PreferencesGroup;
    assert (section != null);
    // libadwaita versions differ in whether the title getter returns markup.
    assert (find_widget (section, widget => widget is Gtk.Label &&
        ((Gtk.Label) widget).get_text () == "Performance & monitoring") != null);
    assert (choice.activate ());
    assert (lsfg.visible && lsfg.expanded);
    editor.set_text ("LSFGVK_PROFILE=test LSFGVK_DLL_PATH=/fixture/lsfg-vk.dll %command%");
    var detected = new ProtonPlus.Services.LsfgVkSetup (ProtonPlus.Services.LsfgVkAvailability.DETECTED,
        ProtonPlus.Services.LsfgVkAvailability.DETECTED);
    editor.set_lsfg_vk_setup (detected, false);
    assert (lsfg.subtitle == "Enabled · Profile “test”" && entry.visible);
    assert (setup_row.subtitle == "Vulkan layer detected · DLL path depends on environment settings");
    assert (guide.uri == ProtonPlus.Services.LsfgVkSetup.NATIVE_GUIDE);
    editor.set_text ("LSFGVK_PROFILE=test %command%");
    assert (setup_row.subtitle == "Vulkan layer detected · lsfg-vk.dll detected");
    lsfg.expanded = true;
    var create = find_widget (lsfg, widget => widget is Gtk.Button && widget.tooltip_text == "Create profile") as Gtk.Button;
    assert (create != null);
    wait_for_widget_ui ("the Create profile button", () => create.get_mapped () && window.visible_dialog == null);
    create.clicked ();
    var dialog = window.visible_dialog as Adw.AlertDialog;
    assert (dialog != null && dialog.heading == "Create lsfg-vk profile");
    var name_field = find_widget (dialog, widget => widget is Adw.EntryRow &&
        ((Adw.EntryRow) widget).title == "Profile name") as Adw.EntryRow;
    name_field.text = "Fixture profile";
    var flow_scale = find_widget (dialog, widget => widget is Adw.SpinRow &&
        ((Adw.SpinRow) widget).title == "Flow scale (%)") as Adw.SpinRow;
    var performance = find_widget (dialog, widget => widget is Adw.SwitchRow &&
        ((Adw.SwitchRow) widget).title == "Performance mode") as Adw.SwitchRow;
    var half_precision = find_widget (dialog, widget => widget is Adw.SwitchRow &&
        ((Adw.SwitchRow) widget).title == "Allow half precision") as Adw.SwitchRow;
    assert (flow_scale.subtitle != "" && performance.subtitle != "" && half_precision.subtitle != "");
    flow_scale.value = 85;
    performance.active = true;
    half_precision.active = false;
    var save = find_widget (dialog, widget => widget is Gtk.Button && ((Gtk.Button) widget).label == "Create") as Gtk.Button;
    assert (save != null && save.sensitive);
    save.clicked ();
    wait_for_widget_ui ("the new profile to be assigned", () => editor.prepare_write ().writing_allowed &&
        editor.prepare_write ().launch_line.contains ("LSFGVK_CONFIG="));
    var assigned = editor.prepare_write ().launch_line;
    var selected = LsfgVkOptions.from_command (parser.parse (assigned));
    var store = new ProtonPlus.Services.LsfgVkProfileStore ();
    assert (selected.profile == "Fixture profile" && store.owns_path (selected.config_path));
    try {
        var profiles = store.list_profiles ();
        assert (profiles.size == 1 && profiles[0].flow_scale_percent == 85 && profiles[0].performance_mode &&
            !profiles[0].allow_half_precision);
    } catch (Error error) {
        GLib.error ("%s", error.message);
    }
    var picker = find_widget (lsfg, widget => widget is Gtk.DropDown) as Gtk.DropDown;
    assert (picker != null);
    var saved_index = picker.selected;
    assert (saved_index == 1);
    picker.selected = 0;
    var manual = LsfgVkOptions.from_command (parser.parse (editor.prepare_write ().launch_line));
    assert (manual.profile == selected.profile && manual.config_path == null);
    picker.selected = saved_index;
    wait_for_widget_ui ("the saved profile to be selected", () => editor.prepare_write ().writing_allowed);
    assert (picker.selected == saved_index && editor.prepare_write ().launch_line == assigned);
    editor.set_text (assigned);
    lsfg.expanded = true;
    var edit = find_widget (lsfg, widget => widget is Gtk.Button && widget.tooltip_text == "Edit profile") as Gtk.Button;
    assert (edit != null);
    wait_for_widget_ui ("the Edit profile button", () => edit.get_mapped () && window.visible_dialog == null);
    edit.clicked ();
    dialog = window.visible_dialog as Adw.AlertDialog;
    assert (dialog != null && dialog.heading == "Edit lsfg-vk profile");
    assert (dialog.body == "Changes apply to every game using this profile.");
    name_field = find_widget (dialog, widget => widget is Adw.EntryRow &&
        ((Adw.EntryRow) widget).title == "Profile name") as Adw.EntryRow;
    assert (!name_field.editable && name_field.text == selected.profile);
    flow_scale = find_widget (dialog, widget => widget is Adw.SpinRow &&
        ((Adw.SpinRow) widget).title == "Flow scale (%)") as Adw.SpinRow;
    assert (flow_scale.value == 85);
    flow_scale.value = 75;
    save = find_widget (dialog, widget => widget is Gtk.Button && ((Gtk.Button) widget).label == "Save") as Gtk.Button;
    assert (save != null && save.sensitive);
    save.clicked ();
    wait_for_widget_ui ("the edited profile to be saved", () => {
        try {
            var profiles = store.list_profiles ();
            return profiles.size == 1 && profiles[0].path == selected.config_path && profiles[0].flow_scale_percent == 75;
        } catch (Error error) {
            return false;
        }
    });
    assert (editor.prepare_write ().launch_line == assigned && !editor.prepare_write ().requires_persistence);
    var remove_profile = find_widget (lsfg, widget => widget is Gtk.Button && widget.tooltip_text == "Delete profile") as Gtk.Button;
    assert (remove_profile != null);
    wait_for_widget_ui ("the Delete profile button", () => remove_profile.get_mapped () && remove_profile.sensitive && window.visible_dialog == null);
    remove_profile.clicked ();
    dialog = window.visible_dialog as Adw.AlertDialog;
    assert (dialog != null && dialog.heading == "Delete lsfg-vk profile?");
    assert (dialog.body.contains ("Fixture profile") && dialog.default_response == "cancel");
    var cancel = find_widget (dialog, widget => widget is Gtk.Button && ((Gtk.Button) widget).label == "Cancel") as Gtk.Button;
    cancel.clicked ();
    wait_for_widget_ui ("the deletion prompt to close", () => window.visible_dialog == null);
    assert (FileUtils.test (selected.config_path, FileTest.IS_REGULAR));

    remove_profile.clicked ();
    dialog = window.visible_dialog as Adw.AlertDialog;
    var confirm_delete = find_widget (dialog, widget => widget is Gtk.Button &&
        ((Gtk.Button) widget).label == "Delete") as Gtk.Button;
    confirm_delete.clicked ();
    wait_for_widget_ui ("the saved profile to be deleted", () => !FileUtils.test (selected.config_path, FileTest.EXISTS) && !remove_profile.get_mapped ());
    assert (editor.prepare_write ().launch_line == assigned && !editor.prepare_write ().requires_persistence);
    assert (picker.selected == 1 && picker.model.get_n_items () == 2);
    picker.selected = 0;
    assert (picker.selected == 0 && picker.model.get_n_items () == 1);
    ((Gtk.CheckButton) automatic.activatable_widget).active = true;
    assert (editor.prepare_write ().launch_line == "");

    ((Gtk.CheckButton) force.activatable_widget).active = true;
    wait_for_widget_ui ("the second Create profile button", () => create.get_mapped () && create.sensitive && window.visible_dialog == null);
    create.clicked ();
    dialog = window.visible_dialog as Adw.AlertDialog;
    name_field = find_widget (dialog, widget => widget is Adw.EntryRow &&
        ((Adw.EntryRow) widget).title == "Profile name") as Adw.EntryRow;
    name_field.text = "Created in background";
    dialog.response ("create");
    entry.text = "Newer manual choice";
    wait_for_widget_ui ("the background profile to be saved", () => picker.model.get_n_items () == 2 && create.sensitive);
    var newer = LsfgVkOptions.from_command (parser.parse (editor.prepare_write ().launch_line));
    assert (picker.selected == 0 && newer.profile == "Newer manual choice" && newer.config_path == null);
    try {
        var profiles = store.list_profiles ();
        assert (profiles.size == 1 && profiles[0].name == "Created in background");
        store.delete_profile (profiles[0]);
    } catch (Error error) {
        GLib.error ("%s", error.message);
    }
    assert (DirUtils.remove (store.directory) == 0);
    assert (DirUtils.remove (Path.get_dirname (store.directory)) == 0);
    window.destroy ();
}

void check_command_preview_height () {
    var display = Gdk.Display.get_default ();
    var css = ProtonPlus.Utils.ThemeManager.load_stylesheet ("style");
    Gtk.StyleContext.add_provider_for_display (display, css, Gtk.STYLE_PROVIDER_PRIORITY_APPLICATION);
    var view = new ProtonPlus.Widgets.Games.MassEditView (new Gtk.MenuButton ());
    var scroller = find_widget (view, widget => widget.has_css_class ("launch-options-preview-surface")) as Gtk.ScrolledWindow;
    assert (scroller != null);
    var label = find_widget (scroller, widget => widget is Gtk.Label) as Gtk.Label;
    assert (label != null);

    label.set_markup (LaunchOptionsList.build_command_preview_markup ("game-performance %command%"));
    int label_height, scrollbar_height, preview_height;
    label.measure (Gtk.Orientation.VERTICAL, 360, null, out label_height, null, null);
    scroller.get_vscrollbar ().measure (Gtk.Orientation.VERTICAL, -1, null, out scrollbar_height, null, null);
    scroller.measure (Gtk.Orientation.VERTICAL, 360, null, out preview_height, null, null);
    assert (preview_height == int.max (label_height, scrollbar_height)
        && preview_height < scroller.max_content_height);

    label.set_text (string.nfill (1500, 'x'));
    label.measure (Gtk.Orientation.VERTICAL, 360, null, out label_height, null, null);
    scroller.measure (Gtk.Orientation.VERTICAL, 360, null, out preview_height, null, null);
    assert (preview_height == scroller.max_content_height && preview_height < label_height);
    Gtk.StyleContext.remove_provider_for_display (display, css);
}

int main (string[] args) {
    string data_home;
    try { data_home = DirUtils.make_tmp ("protonplus-option-widgets-XXXXXX"); }
    catch (Error error) { GLib.error ("%s", error.message); }
    Environment.set_variable ("XDG_DATA_HOME", data_home, true);
    // Keep GVfs from writing unrelated mount metadata into the fixture.
    Environment.set_variable ("GIO_USE_VFS", "local", true);
    var status = run_widget_tests (args);
    assert (DirUtils.remove (data_home) == 0);
    return status;
}

int run_widget_tests (string[] args) {
    Environment.set_variable ("GSETTINGS_BACKEND", "memory", true);
    if (!Gtk.init_check ())
        return 77;
    Adw.init ();
    Gtk.Settings.get_default ().gtk_enable_animations = false;
    if ("--lsfg-vk" in args) {
        check_lsfg_vk_batch ();
        return 0;
    }
    check_tool_group_lifetime ();
    check_game_column_alignment ();
    check_release_install_button ();
    check_catalog_driven_controls ();
    check_launch_options_draft ();
    check_lsfg_vk_batch ();
    check_launch_option_blocker_layout ();
    check_runtime_control_values ();
    check_inline_combo ();
    check_typed_arguments_and_resolution ();
    check_custom_option_placement ();
    check_scopebuddy_controls ();
    check_custom_wrapper_draft ();
    check_command_preview_height ();
    string[] ids = { "vkd3d-config", "amd-radv-perftest", "amd-radv-debug", "amd-aco-debug" };
    LaunchOptionCustomPairs[] editors = {
        new LaunchOptionVKD3DConfig (), new LaunchOptionRadvPerftest (),
        new LaunchOptionRadvDebug (), new LaunchOptionAcoDebug ()
    };
    for (int i = 0; i < ids.length; i++) {
        var editor = editors[i];
        var values = LaunchOptionFlags.values (ids[i]);
        var source = LaunchCommandSelectionAdapterFactory.create (ids[i], editor, editor);
        assert (source != null);
        editor.enable_expansion = true;
        assert (source.get_selection () == null);
        int count = 0;
        check_rows (editor, ref count);
        assert (count == values.length);
        foreach (var key in values) {
            editor.value = key;
            assert (editor.value == key);
            var selection = source.get_selection ();
            assert (selection != null);
            var result = new LaunchCommandComposer ().compose (new LaunchCommandCompositionRequest (
                { selection }, new LaunchCommandCapabilityContext ({
                    LaunchOptionCapability.AMD, LaunchOptionCapability.VKD3D_PROTON
                })
            ));
            assert (result.is_valid);
        }
        editor.value = string.joinv (",", values);
        assert (editor.value == string.joinv (",", values));
        editor.value = "legacy_flag";
        assert (editor.value == "legacy_flag");
        editor.value = values[0];
        assert (editor.value == values[0]);
        editor.clear ();
        assert (editor.value == "");
        assert (!editor.is_active ());
        count = 0;
        check_rows (editor, ref count);
        assert (count == values.length);
    }
    var dlls = new LaunchOptionDllOverrides ();
    dlls.value = "custom_mod=n;dxgi=n,b";
    assert (dlls.value.contains ("custom_mod=n"));
    dlls.value = "d3d11=b";
    assert (dlls.value == "d3d11=b");
    var dll_name = (Adw.EntryRow) find_widget (dlls, (widget) => widget is Adw.EntryRow
        && ((Adw.EntryRow) widget).title == "Custom DLL name");
    assert (dll_name != null);
    dll_name.text = "fixture_dll";
    assert (dlls.value.contains ("fixture_dll="));
    dll_name.text = "fixture;dll";
    assert (dll_name.has_css_class ("error") && dlls.get_validation_diagnostic () != null);
    dlls.clear ();
    assert (dll_name.text == "" && dlls.get_validation_diagnostic () == null);
    return 0;
}
