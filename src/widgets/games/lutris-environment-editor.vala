namespace ProtonPlus.Widgets.Games {
    using LaunchOptions;

    internal class LutrisEnvironmentRow : Adw.PreferencesRow {
        public signal void changed ();
        public signal void remove_requested (LutrisEnvironmentRow row);

        public ulong editor_changed_handler;
        public Gtk.Entry variable_name { get; private set; }
        public Gtk.Entry variable_value { get; private set; }
        private Gtk.Label overlap_note = new Gtk.Label (null) {
            xalign = 0, wrap = true, visible = false, css_classes = { "dim-label" }
        };

        public LutrisEnvironmentRow (string key, string value) {
            var content = new Gtk.Box (Gtk.Orientation.VERTICAL, 4) {
                margin_start = 12, margin_end = 12, margin_top = 6, margin_bottom = 6
            };
            var fields = new Gtk.Box (Gtk.Orientation.HORIZONTAL, 6);
            variable_name = make_field (_("Name"), key);
            variable_value = make_field (_("Value"), value);
            var remove_button = new Gtk.Button.from_icon_name ("user-trash-symbolic") {
                css_classes = { "flat" }, valign = Gtk.Align.CENTER,
                tooltip_text = _("Remove environment variable")
            };
            remove_button.update_property (Gtk.AccessibleProperty.LABEL, remove_button.tooltip_text, -1);
            remove_button.clicked.connect (() => remove_requested (this));
            fields.append (variable_name);
            fields.append (variable_value);
            fields.append (remove_button);
            content.append (fields);
            content.append (overlap_note);
            child = content;
            activatable = false;
            selectable = false;
            variable_name.changed.connect (() => changed ());
            variable_value.changed.connect (() => changed ());
        }

        public void set_overlap_note (string? note) {
            overlap_note.label = note ?? "";
            overlap_note.visible = note != null;
        }

        private static Gtk.Entry make_field (string label, string value) {
            var field = new Gtk.Entry () {
                placeholder_text = label, text = value, width_chars = 1, hexpand = true
            };
            field.update_property (Gtk.AccessibleProperty.LABEL, label, -1);
            Utils.TextInputMetadataPolicy.apply (field, Utils.TextInputFieldKind.PATH_OR_IDENTIFIER);
            return field;
        }
    }

    internal class LutrisEnvironmentEditor : Adw.ExpanderRow {
        public signal void variables_changed ();

        private Gtk.Button add_button = new Gtk.Button.from_icon_name ("list-add-symbolic") {
            css_classes = { "flat" }, valign = Gtk.Align.CENTER,
            tooltip_text = _("Add variable")
        };
        private Gtk.Button browse_button = new Gtk.Button.from_icon_name ("edit-find-symbolic") {
            css_classes = { "flat" }, valign = Gtk.Align.CENTER,
            tooltip_text = _("Browse launch options"), sensitive = false
        };
        private Adw.ActionRow dxvk_hint = new Adw.ActionRow () {
            title = _("DXVK log level"),
            subtitle = _("In Lutris, set Output debugging info to Inherit from environment to use this value."),
            visible = false
        };
        private Adw.ActionRow inheritance_unavailable = new Adw.ActionRow () {
            title = _("Some inherited values could not be read."),
            visible = false
        };
        private Gee.ArrayList<LutrisEnvironmentRow> rows = new Gee.ArrayList<LutrisEnvironmentRow> ();
        private Gee.ArrayList<Adw.ActionRow> inherited_rows = new Gee.ArrayList<Adw.ActionRow> ();
        private Gee.HashSet<string> unknown_inheritance = new Gee.HashSet<string> ();
        private LaunchCommandCapabilityContext? browser_context;
        private Models.CompatibilityToolRuntimeKind runner_kind;
        private bool dxvk_enabled;
        private bool gamescope_enabled;
        private bool gamescope_hdr;
        private uint load_generation;
        private LsfgVkControl lsfg_vk = new LsfgVkControl ();
        private Adw.ActionRow inherited_disable = new Adw.ActionRow () { use_markup = false, visible = false };
        private Services.LutrisGameOptions? loaded_options;
        private bool guided_profile_changed;
        private string? last_profile;
        private string? last_disable;
        private string? last_config;
        public string? validation_error { get; private set; }
        public bool can_clear { get { return visible && !rows.is_empty; } }

        public LutrisEnvironmentEditor () {
            Object (title: _("Environment variables"), subtitle: _("Removing an override restores any inherited value."));
            add_row (lsfg_vk);
            lsfg_vk.add_row (inherited_disable);
            lsfg_vk.mode_changed.connect (change_lsfg_vk);
            lsfg_vk.profile_access_changed.connect (() => {
                if (guided_profile_changed)
                    change_lsfg_vk ();
            });
            add_row (dxvk_hint);
            add_row (inheritance_unavailable);
            browse_button.update_property (Gtk.AccessibleProperty.LABEL, browse_button.tooltip_text, -1);
            browse_button.clicked.connect (browse);
            add_suffix (browse_button);
            add_button.update_property (Gtk.AccessibleProperty.LABEL, add_button.tooltip_text, -1);
            add_button.clicked.connect (() => {
                var row = append_variable ("", "");
                expanded = true;
                refresh ();
                row.variable_name.grab_focus ();
            });
            add_suffix (add_button);
        }

        public void load (Services.LutrisGameOptions options, bool preserve_expansion) {
            load_generation++;
            loaded_options = options;
            remove_variables ();
            foreach (var row in inherited_rows)
                remove (row);
            inherited_rows.clear ();
            unknown_inheritance.clear ();
            var source = options.environment;
            visible = source != null;
            if (!preserve_expansion)
                expanded = false;
            if (source != null && source != "") {
                foreach (var line in source.split ("\n")) {
                    var separator = line.index_of_char ('=');
                    var key = line.substring (0, separator);
                    append_variable (key, line.substring (separator + 1));
                    if (key != LsfgVkOptions.PROFILE && key != LsfgVkOptions.DISABLE)
                        track_inheritance (options, key);
                }
            }
            if (source != null) {
                track_inheritance (options, LsfgVkOptions.PROFILE);
                track_inheritance (options, LsfgVkOptions.DISABLE);
            }
            sync_lsfg_vk ();
            refresh ();
        }

        private void track_inheritance (Services.LutrisGameOptions options, string key) {
            var inherited = options.get_inherited_environment (key);
            if (inherited != null)
                append_inherited_row (key, inherited);
            else if (contains_variable (key) && !options.environment_inheritance_complete)
                unknown_inheritance.add (key);
        }

        public void set_lsfg_vk_setup (Services.LsfgVkSetup setup, bool flatpak) {
            lsfg_vk.set_setup (setup, flatpak);
            refresh ();
        }

        public void set_lsfg_vk_profile_launcher (Models.Launcher? launcher) {
            lsfg_vk.set_profile_launcher (launcher);
        }

        private void sync_lsfg_vk () {
            guided_profile_changed = false;
            read_lsfg_vk_rows ();
            var options = new LsfgVkOptions (last_profile, last_disable);
            lsfg_vk.load (options.mode, options.profile ?? "", last_config);
        }

        private void read_lsfg_vk_rows () {
            last_profile = variable_value (LsfgVkOptions.PROFILE);
            last_disable = variable_value (LsfgVkOptions.DISABLE);
            last_config = variable_value (LsfgVkOptions.CONFIG);
        }

        private string? variable_value (string key) {
            var row = rows.first_match ((candidate) => candidate.variable_name.text == key);
            if (row == null)
                return null;
            return row.variable_value.text;
        }

        private void change_lsfg_vk () {
            guided_profile_changed = lsfg_vk.mode == LsfgVkMode.PROFILE;
            update_lsfg_vk_configuration_conflict ();
            if (lsfg_vk.validation_error == null) {
                var managed = guided_profile_changed ? lsfg_vk.managed_path : null;
                if (managed != null || lsfg_vk.owns_config (last_config))
                    replace_lsfg_vk_variable (LsfgVkOptions.CONFIG, managed);
                replace_lsfg_vk_variable (LsfgVkOptions.PROFILE, guided_profile_changed ? lsfg_vk.profile : null);
                replace_lsfg_vk_variable (LsfgVkOptions.DISABLE, lsfg_vk.mode == LsfgVkMode.DISABLED ? "1" : null);
                read_lsfg_vk_rows ();
            }
            refresh ();
        }

        private void replace_lsfg_vk_variable (string key, string? value) {
            var current = rows.first_match ((row) => row.variable_name.text == key);
            for (var index = rows.size - 1; index >= 0; index--) {
                var row = rows[index];
                if (row.variable_name.text == key && (value == null || row != current)) {
                    rows.remove_at (index);
                    remove (row);
                }
            }
            if (value != null) {
                if (current != null) {
                    SignalHandler.block (current, current.editor_changed_handler);
                    current.variable_value.text = value;
                    SignalHandler.unblock (current, current.editor_changed_handler);
                } else {
                    append_variable (key, value);
                }
            }
        }

        private void manual_variable_changed () {
            if (last_profile != variable_value (LsfgVkOptions.PROFILE) ||
                last_disable != variable_value (LsfgVkOptions.DISABLE) || last_config != variable_value (LsfgVkOptions.CONFIG))
                sync_lsfg_vk ();
            else if (guided_profile_changed && lsfg_vk.managed_path != null) {
                change_lsfg_vk ();
                return;
            }
            refresh ();
        }

        private void append_inherited_row (string key, Services.LutrisInheritedEnvironmentValue inherited) {
            var value = inherited.value == "" ? _("Empty value") : inherited.value;
            var row = new Adw.ActionRow () {
                title = key,
                subtitle = inherited.from_wine_runner ? _("Inherited from the Wine runner\n%s").printf (value) :
                    _("Inherited from Lutris global settings\n%s").printf (value),
                subtitle_lines = 2,
                tooltip_text = value,
                use_markup = false,
                selectable = false,
                visible = false
            };
            inherited_rows.add (row);
            add_row (row);
        }

        public void set_runner_context (Models.CompatibilityToolRuntimeKind kind, bool use_dxvk,
            bool use_gamescope, bool use_gamescope_hdr) {
            runner_kind = kind;
            dxvk_enabled = use_dxvk;
            gamescope_enabled = use_gamescope;
            gamescope_hdr = use_gamescope_hdr;
            foreach (var row in rows)
                row.set_overlap_note (overlap_note_for (row.variable_name.text));
        }

        private string? overlap_note_for (string key) {
            if (key == "MANGOHUD")
                return gamescope_enabled ? _("Setting this to 1 can interfere with Gamescope. Use the MangoHud setting to enable MangoApp.") :
                    _("Setting this to 1 can enable MangoHud for Vulkan even when the MangoHud switch is off.");
            if (key == "DXVK_HDR" && gamescope_enabled && gamescope_hdr)
                return _("Lutris sets this to 1 when it launches Gamescope with HDR.");
            var proton = runner_kind == Models.CompatibilityToolRuntimeKind.PROTON;
            if (!proton && runner_kind != Models.CompatibilityToolRuntimeKind.WINE)
                return null;
            switch (key) {
                case "WINEESYNC":
                    return _("This value takes precedence over the Lutris Esync setting for Wine.");
                case "WINEFSYNC":
                    return _("This value takes precedence over the Lutris Fsync setting for Wine.");
                case "PROTON_NO_ESYNC":
                    return proton ? _("This value takes precedence over the Lutris Esync setting for Proton.") : null;
                case "PROTON_NO_FSYNC":
                    return proton ? _("This value takes precedence over the Lutris Fsync setting for Proton.") : null;
                case "PROTON_USE_WINED3D":
                    if (proton)
                        return dxvk_enabled ?
                            _("Setting this to 1 makes Proton use WineD3D. Lutris also sets it to 1 when Vulkan is unavailable.") :
                            _("Lutris sets this to 1 when DXVK is off.");
                    return null;
                case "PROTON_DXVK_D3D8":
                    return proton ? _("This value controls Proton’s DXVK support for Direct3D 8.") : null;
                default:
                    return null;
            }
        }

        public void set_browser_context (LaunchCommandCapabilityContext? context) {
            browser_context = context;
            browse_button.sensitive = context != null;
        }

        private void browse () {
            if (browser_context == null || !get_mapped ())
                return;
            var generation = load_generation;
            var existing_keys = new Gee.HashSet<string> ();
            foreach (var row in rows)
                existing_keys.add (row.variable_name.text);
            var dialog = new LutrisEnvironmentBrowser (browser_context, existing_keys);
            weak LutrisEnvironmentBrowser current = dialog;
            dialog.closed.connect (() => {
                var key = current.selected_key;
                var value = current.selected_value;
                if (key != null) {
                    Idle.add (() => {
                        if (load_generation == generation && get_mapped ())
                            select_variable (key, value);
                        return Source.REMOVE;
                    });
                }
            });
            Window.present_dialog_for_controller (dialog, this);
            dialog.focus_search ();
        }

        private void select_variable (string key, string value) {
            var row = rows.first_match ((candidate) => candidate.variable_name.text == key);
            if (row == null) {
                row = append_variable (key, value);
                manual_variable_changed ();
            }
            expanded = true;
            row.variable_value.grab_focus ();
        }

        public void clear_variables () {
            remove_variables ();
            sync_lsfg_vk ();
            refresh ();
            if (!inherited_rows.is_empty || inheritance_unavailable.visible)
                expanded = true;
        }

        public string serialize () {
            var text = new StringBuilder ();
            foreach (var row in rows) {
                if (text.len != 0)
                    text.append_c ('\n');
                text.append ("%s=%s".printf (row.variable_name.text, row.variable_value.text));
            }
            return text.str;
        }

        private LutrisEnvironmentRow append_variable (string key, string value) {
            var row = new LutrisEnvironmentRow (key, value);
            row.editor_changed_handler = row.changed.connect (manual_variable_changed);
            row.remove_requested.connect (remove_variable);
            rows.add (row);
            add_row (row);
            return row;
        }

        private void remove_variable (LutrisEnvironmentRow row) {
            var index = rows.index_of (row);
            rows.remove_at (index);
            remove (row);
            manual_variable_changed ();
            if (index < rows.size)
                rows[index].variable_name.grab_focus ();
            else
                add_button.grab_focus ();
        }

        private void remove_variables () {
            foreach (var row in rows)
                remove (row);
            rows.clear ();
        }

        private bool contains_variable (string key) {
            return rows.any_match ((row) => row.variable_name.text == key);
        }

        private bool has_effective_variable (string key) {
            return contains_variable (key) || loaded_options?.get_inherited_environment (key) != null;
        }

        private void refresh () {
            var external_config = last_config != null && !lsfg_vk.owns_config (last_config);
            update_lsfg_vk_configuration_conflict ();
            lsfg_vk.set_custom_environment (external_config ||
                (last_config == null && has_effective_variable (LsfgVkOptions.CONFIG)) ||
                has_effective_variable ("LSFGVK_ENV") || has_effective_variable ("LSFGVK_DLL_PATH"));
            var inherited = loaded_options?.get_inherited_environment (LsfgVkOptions.DISABLE);
            inherited_disable.visible = inherited != null && lsfg_vk.mode == LsfgVkMode.PROFILE;
            if (inherited != null)
                inherited_disable.title = inherited.from_wine_runner ?
                    _("A disable variable inherited from the Wine runner can prevent this profile from taking effect.") :
                    _("A disable variable inherited from Lutris global settings can prevent this profile from taking effect.");
            validation_error = guided_profile_changed ? lsfg_vk.validation_error : null;
            var names = new Gee.HashSet<string> ();
            foreach (var row in rows) {
                var key = row.variable_name.text;
                row.set_overlap_note (overlap_note_for (key));
                var valid = Services.LutrisConfigurationService.valid_env_name (key);
                var duplicate = valid && !names.add (key);
                var value = row.variable_value.text;
                var multiline = value.contains ("\n") || value.contains ("\r");
                if (validation_error == null) {
                    if (!valid)
                        validation_error = _("Enter a valid name for each environment variable.");
                    else if (duplicate)
                        validation_error = _("Each environment variable needs a unique name.");
                    else if (multiline)
                        validation_error = _("Environment variable values must fit on one line.");
                }
            }
            dxvk_hint.visible = contains_variable ("DXVK_LOG_LEVEL");
            foreach (var row in inherited_rows)
                row.visible = !names.contains (row.title);
            inheritance_unavailable.visible = unknown_inheritance.any_match ((key) => !names.contains (key));
            variables_changed ();
        }

        private void update_lsfg_vk_configuration_conflict () {
            lsfg_vk.set_configuration_conflict (has_effective_variable ("LSFGVK_ENV") ||
                (last_config != null && !lsfg_vk.owns_config (last_config)));
        }
    }
}
