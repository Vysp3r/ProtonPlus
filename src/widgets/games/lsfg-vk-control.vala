namespace ProtonPlus.Widgets.Games {
    using LaunchOptions;
    using Services;

    internal class LsfgVkControl : Adw.ExpanderRow {
        public signal void mode_changed ();
        public signal void profile_access_changed ();

        private Gtk.CheckButton automatic = new Gtk.CheckButton ();
        private Gtk.CheckButton use_profile = new Gtk.CheckButton ();
        private Gtk.CheckButton disabled = new Gtk.CheckButton ();
        private Adw.EntryRow profile_entry = new Adw.EntryRow () { title = _("Profile name"), use_markup = false };
        private Adw.ActionRow setup_row = new Adw.ActionRow () { title = _("Setup"), use_markup = false };
        private Gtk.LinkButton setup_link = new Gtk.LinkButton.with_label (
            LsfgVkSetup.NATIVE_GUIDE, _("Setup guide")) { valign = Gtk.Align.CENTER };
        private Adw.ActionRow picker_row = new Adw.ActionRow () { title = _("Profile"), use_markup = false };
        private Gtk.DropDown picker = new Gtk.DropDown (null, null) { valign = Gtk.Align.CENTER };
        private Gtk.Button create_button = new Gtk.Button.from_icon_name ("list-add-symbolic") {
            valign = Gtk.Align.CENTER, tooltip_text = _("Create profile")
        };
        private Gtk.Button edit_button = new Gtk.Button.from_icon_name ("document-edit-symbolic") {
            valign = Gtk.Align.CENTER, tooltip_text = _("Edit profile")
        };
        private Gtk.Button delete_button = new Gtk.Button.from_icon_name ("user-trash-symbolic") {
            valign = Gtk.Align.CENTER, tooltip_text = _("Delete profile")
        };
        private Adw.ActionRow access_row = new Adw.ActionRow () { use_markup = false };
        private Gtk.Button grant_button = new Gtk.Button.with_label (_("Allow access")) { valign = Gtk.Align.CENTER };
        private LsfgVkProfileStore store = new LsfgVkProfileStore ();
        private Gee.List<LsfgVkProfile> profiles = new Gee.ArrayList<LsfgVkProfile> ();
        private Models.Launcher? launcher;
        private Cancellable? access_request;
        private uint profile_generation;
        private uint source_generation;
        private bool profiles_loaded;
        private bool access_confirmed;
        private bool access_pending;
        private string? access_error;
        private bool configuration_conflict;
        private bool loading;
        private bool has_custom_environment;
        private LsfgVkSetup setup = new LsfgVkSetup ();

        public LsfgVkMode mode { get; private set; }
        public string profile { get { return profile_entry.text; } }
        public string? managed_path { get; private set; }
        public bool profile_available { get { return setup.layer != LsfgVkAvailability.MISSING &&
            setup.layer != LsfgVkAvailability.LEGACY_LAYER &&
            (has_custom_environment || setup.dll != LsfgVkAvailability.MISSING); } }
        public string? validation_error {
            owned get {
                if (mode != LsfgVkMode.PROFILE)
                    return null;
                if (!profile_available)
                    return _("Complete lsfg-vk setup before choosing a new profile.");
                if (!LsfgVkOptions.valid_profile (profile))
                    return _("Enter a nonblank profile name on one line.");
                if (managed_path != null && configuration_conflict)
                    return _("Choose a manual profile or remove custom lsfg-vk configuration overrides first.");
                if (managed_path != null && !access_confirmed)
                    return access_pending ? _("Checking launcher access to the profile…") :
                        access_error ?? _("The launcher could not read this profile.");
                return null;
            }
        }

        public LsfgVkControl () {
            Object (title: _("lsfg-vk frame generation"), use_markup: false);
            use_profile.group = automatic;
            disabled.group = automatic;
            add_mode (automatic, LsfgVkMode.AUTOMATIC, _("Automatic"),
                _("Turn on when a profile matches the game. Inherited settings still apply."));
            add_mode (use_profile, LsfgVkMode.PROFILE, _("Enabled"),
                _("Use the exact profile name from your lsfg-vk configuration."));
            add_mode (disabled, LsfgVkMode.DISABLED, _("Disabled"), "");
            Utils.TextInputMetadataPolicy.apply (profile_entry, Utils.TextInputFieldKind.PATH_OR_IDENTIFIER);
            profile_entry.changed.connect (() => {
                if (!loading) {
                    source_generation++;
                    refresh_mode ();
                    mode_changed ();
                }
            });
            picker.update_property (Gtk.AccessibleProperty.LABEL, _("Profile"), -1);
            create_button.update_property (Gtk.AccessibleProperty.LABEL, _("Create profile"), -1);
            edit_button.update_property (Gtk.AccessibleProperty.LABEL, _("Edit profile"), -1);
            delete_button.update_property (Gtk.AccessibleProperty.LABEL, _("Delete profile"), -1);
            picker.notify["selected"].connect (select_profile);
            create_button.clicked.connect (() => show_profile_dialog ());
            edit_button.clicked.connect (() => {
                var selected = profiles.first_match ((item) => item.path == managed_path);
                if (selected != null)
                    show_profile_dialog (selected);
            });
            delete_button.clicked.connect (confirm_profile_deletion);
            picker_row.add_suffix (picker);
            picker_row.add_suffix (create_button);
            picker_row.add_suffix (edit_button);
            picker_row.add_suffix (delete_button);
            add_row (picker_row);
            add_row (profile_entry);
            grant_button.clicked.connect (() => check_access.begin (true));
            access_row.add_suffix (grant_button);
            add_row (access_row);
            setup_link.update_property (Gtk.AccessibleProperty.LABEL, _("lsfg-vk setup instructions"), -1);
            setup_row.add_suffix (setup_link);
            add_row (setup_row);
            unmap.connect (() => access_request?.cancel ());
            map.connect (() => {
                if (access_request?.is_cancelled () == true)
                    check_access.begin (false);
            });
            load (LsfgVkMode.AUTOMATIC, "");
            update_setup ();
        }

        private void add_mode (Gtk.CheckButton button, LsfgVkMode value, string title, string subtitle) {
            button.update_property (Gtk.AccessibleProperty.LABEL, title, -1);
            var row = new Adw.ActionRow () {
                title = title, subtitle = subtitle, use_markup = false, activatable_widget = button
            };
            row.add_prefix (button);
            button.toggled.connect (() => {
                if (loading || !button.active)
                    return;
                source_generation++;
                mode = value;
                refresh_mode ();
                check_access.begin (false);
                mode_changed ();
            });
            add_row (row);
        }

        public void load (LsfgVkMode value, string profile, string? config_path = null) {
            source_generation++;
            loading = true;
            mode = value;
            managed_path = store.owns_path (config_path) ? config_path : null;
            profile_entry.text = profile;
            automatic.active = value == LsfgVkMode.AUTOMATIC;
            use_profile.active = value == LsfgVkMode.PROFILE;
            disabled.active = value == LsfgVkMode.DISABLED;
            update_picker_selection ();
            refresh_mode ();
            loading = false;
            check_access.begin (false);
        }

        public void set_profile_launcher (Models.Launcher? value) {
            if (launcher == value && profiles_loaded)
                return;
            launcher = value;
            source_generation++;
            profiles_loaded = false;
            var generation = ++profile_generation;
            refresh_mode ();
            check_access.begin (false);
            if (value != null && value.installation_type != Models.Launcher.InstallationTypes.SNAP)
                load_profiles.begin (generation);
        }

        public void set_configuration_conflict (bool value) {
            configuration_conflict = value;
        }

        public bool owns_config (string? path) {
            return store.owns_path (path);
        }

        private async void load_profiles (uint generation, LsfgVkProfile? created = null, uint created_source = 0) {
            Gee.List<LsfgVkProfile>? available = null;
            string? failure = null;
            SourceFunc resume = load_profiles.callback;
            new Thread<void> ("lsfg-vk-profiles", () => {
                try {
                    available = store.list_profiles ();
                } catch (Error error) {
                    failure = error.message;
                }
                Idle.add ((owned) resume);
            });
            yield;
            if (generation != profile_generation)
                return;
            profiles_loaded = true;
            if (available == null) {
                show_profile_error (failure ?? _("Could not load lsfg-vk profiles."));
                refresh_mode ();
                return;
            }
            profiles = available;
            var names = new Gtk.StringList (null);
            names.append (_("Manual profile name"));
            foreach (var entry in profiles)
                names.append (_("%s · %d×").printf (entry.name, entry.multiplier));
            bool assign_created = created != null && created_source == source_generation && mode == LsfgVkMode.PROFILE;
            if (assign_created) {
                loading = true;
                managed_path = ((!) created).path;
                profile_entry.text = ((!) created).name;
            }
            loading = true;
            picker.model = names;
            update_picker_selection ();
            loading = false;
            refresh_mode ();
            if (managed_path != null)
                check_access.begin (false);
            if (assign_created)
                mode_changed ();
        }

        private void update_picker_selection () {
            var names = picker.model as Gtk.StringList;
            uint index = 0;
            for (var i = 0; i < profiles.size; i++) {
                if (profiles[i].path == managed_path) {
                    index = (uint) i + 1;
                    break;
                }
            }
            if (index == 0 && managed_path != null && names != null) {
                index = (uint) profiles.size + 1;
                if (names.get_n_items () == index)
                    names.append (_("Saved profile unavailable"));
            } else {
                remove_unavailable_profile_item ();
            }
            if (picker.selected != index)
                picker.selected = index;
        }

        private void remove_unavailable_profile_item () {
            var names = picker.model as Gtk.StringList;
            var index = (uint) profiles.size + 1;
            if (names != null && names.get_n_items () > index)
                names.remove (index);
        }

        private void select_profile () {
            if (loading || picker.selected > profiles.size)
                return;
            source_generation++;
            var selected = picker.selected == 0 ? null : profiles[(int) picker.selected - 1];
            managed_path = selected?.path;
            loading = true;
            remove_unavailable_profile_item ();
            if (selected != null) {
                profile_entry.text = selected.name;
            }
            loading = false;
            refresh_mode ();
            check_access.begin (false);
            mode_changed ();
        }

        private void show_profile_dialog (LsfgVkProfile? existing = null) {
            var generation = profile_generation;
            var source = source_generation;
            var name = new Adw.EntryRow () { title = _("Profile name"), activates_default = true, use_markup = false };
            name.text = existing?.name ?? "";
            name.editable = existing == null;
            var multiplier = new Adw.SpinRow.with_range (2, 4, 1) {
                title = _("Frame multiplier"), subtitle = _("2× adds one generated frame per game frame."),
                value = existing?.multiplier ?? 2, numeric = true, snap_to_ticks = true, use_markup = false
            };
            var flow_scale = new Adw.SpinRow.with_range (LsfgVkProfileStore.MIN_FLOW_SCALE_PERCENT, 100, 1) {
                title = _("Flow scale (%)"), subtitle = _("Scales motion analysis. Lower values reduce GPU load."),
                value = existing?.flow_scale_percent ?? 100, numeric = true, snap_to_ticks = true, use_markup = false
            };
            var performance = new Adw.SwitchRow () {
                title = _("Performance mode"), subtitle = _("Uses a lighter model with slightly lower image quality."),
                active = existing?.performance_mode ?? false, use_markup = false
            };
            var half_precision = new Adw.SwitchRow () {
                title = _("Allow half precision"), subtitle = _("Uses FP16 on supported GPUs to reduce processing cost."),
                active = existing?.allow_half_precision ?? true, use_markup = false
            };
            var fields = new Adw.PreferencesGroup ();
            fields.add (name);
            fields.add (multiplier);
            fields.add (flow_scale);
            fields.add (performance);
            fields.add (half_precision);
            var dialog = existing == null ? new Adw.AlertDialog (_("Create lsfg-vk profile"), null) :
                new Adw.AlertDialog (_("Edit lsfg-vk profile"), _("Changes apply to every game using this profile."));
            dialog.extra_child = fields;
            dialog.add_response ("cancel", _("Cancel"));
            var action = existing == null ? "create" : "save";
            dialog.add_response (action, existing == null ? _("Create") : _("Save"));
            dialog.default_response = action;
            dialog.close_response = "cancel";
            dialog.set_response_appearance (action, Adw.ResponseAppearance.SUGGESTED);
            if (existing == null) {
                dialog.set_response_enabled ("create", false);
                validate_create_dialog (dialog, name);
            }
            dialog.response.connect ((response) => {
                if (response == action && generation == profile_generation && source == source_generation &&
                    mode == LsfgVkMode.PROFILE) {
                    multiplier.update ();
                    flow_scale.update ();
                    save_profile.begin (generation, source, existing, name.text, (int) multiplier.value,
                        (int) flow_scale.value, performance.active, half_precision.active);
                }
            });
            Window.present_dialog_for_controller (dialog, this);
            if (existing == null)
                name.grab_focus ();
            else
                multiplier.grab_focus ();
        }

        private static void validate_create_dialog (Adw.AlertDialog dialog, Adw.EntryRow name) {
            weak Adw.AlertDialog dialog_ref = dialog;
            weak Adw.EntryRow name_ref = name;
            name.changed.connect (() => {
                if (name_ref != null)
                    dialog_ref?.set_response_enabled ("create", LsfgVkProfileStore.valid_name (name_ref.text));
            });
        }

        private async void save_profile (uint generation, uint source, LsfgVkProfile? existing, string name, int multiplier, int flow_scale,
            bool performance_mode, bool allow_half_precision) {
            set_profile_mutation_in_progress (true);
            LsfgVkProfile? saved = null;
            string? failure = null;
            SourceFunc resume = save_profile.callback;
            new Thread<void> ("lsfg-vk-save-profile", () => {
                try {
                    saved = existing == null ? store.create_profile (name, multiplier, flow_scale, performance_mode, allow_half_precision) :
                        store.edit_profile (existing, multiplier, flow_scale, performance_mode, allow_half_precision);
                } catch (Error error) {
                    failure = error.message;
                }
                Idle.add ((owned) resume);
            });
            yield;
            if (generation == profile_generation && get_mapped ()) {
                if (saved != null)
                    yield load_profiles (generation, existing == null ? saved : null, source);
                else {
                    show_profile_error (failure ?? _("Could not save the lsfg-vk profile."));
                    if (existing != null)
                        yield load_profiles (generation);
                }
            }
            set_profile_mutation_in_progress (false);
        }

        private void show_profile_error (string message) {
            if (!get_mapped ())
                return;
            var dialog = new Adw.AlertDialog (_("lsfg-vk profiles"), message);
            dialog.add_response ("close", _("Close"));
            dialog.close_response = "close";
            Window.present_dialog_for_controller (dialog, this);
        }

        private void confirm_profile_deletion () {
            var selected = profiles.first_match ((item) => item.path == managed_path);
            if (selected == null)
                return;
            var generation = profile_generation;
            var source = source_generation;
            var dialog = new Adw.AlertDialog (_("Delete lsfg-vk profile?"),
                _("“%s” will be permanently deleted. Games using it will need a new lsfg-vk setting.").printf (selected.name));
            dialog.add_response ("cancel", _("Cancel"));
            dialog.add_response ("delete", _("Delete"));
            dialog.default_response = "cancel";
            dialog.close_response = "cancel";
            dialog.set_response_appearance ("delete", Adw.ResponseAppearance.DESTRUCTIVE);
            dialog.response.connect ((response) => {
                if (response == "delete" && generation == profile_generation && source == source_generation)
                    delete_profile.begin (generation, selected);
            });
            Window.present_dialog_for_controller (dialog, this);
        }

        private async void delete_profile (uint generation, LsfgVkProfile selected) {
            set_profile_mutation_in_progress (true);
            string? failure = null;
            SourceFunc resume = delete_profile.callback;
            new Thread<void> ("lsfg-vk-delete-profile", () => {
                try {
                    store.delete_profile (selected);
                } catch (Error error) {
                    failure = error.message;
                }
                Idle.add ((owned) resume);
            });
            yield;
            if (generation == profile_generation && get_mapped ()) {
                if (failure != null)
                    show_profile_error (failure);
                yield load_profiles (generation);
            }
            set_profile_mutation_in_progress (false);
        }

        private void set_profile_mutation_in_progress (bool in_progress) {
            create_button.sensitive = !in_progress;
            edit_button.sensitive = !in_progress;
            delete_button.sensitive = !in_progress;
        }

        private async void check_access (bool grant) {
            access_request?.cancel ();
            var target = launcher;
            var path = managed_path;
            access_confirmed = false;
            access_error = null;
            access_pending = path != null && target != null && mode == LsfgVkMode.PROFILE;
            if (access_pending && !saved_profile_available ()) {
                access_pending = false;
                access_error = _("This saved lsfg-vk profile is missing or invalid.");
                refresh_access_row ();
                profile_access_changed ();
                return;
            }
            refresh_access_row ();
            if (!access_pending)
                return;
            var request = new Cancellable ();
            access_request = request;
            var granted = !grant || (yield store.grant_read_access (target, request));
            var readable = granted && (yield store.can_read (target, path, request));
            if (request.is_cancelled () || access_request != request)
                return;
            access_pending = false;
            access_confirmed = readable;
            if (!granted)
                access_error = _("Could not grant Flatpak access to the profile folder.");
            else if (grant && readable)
                access_error = _("If the launcher is running, restart it to use the new permission.");
            refresh_access_row ();
            profile_access_changed ();
        }

        private void refresh_access_row () {
            access_row.visible = mode == LsfgVkMode.PROFILE && managed_path != null &&
                (!access_confirmed || access_error != null);
            access_row.title = access_pending ? _("Checking launcher access to the profile…") :
                access_error ?? _("The launcher could not read this profile.");
            grant_button.visible = !access_pending && !access_confirmed && saved_profile_available () && launcher != null &&
                LsfgVkProfileStore.flatpak_id (launcher) != null;
            access_row.subtitle = grant_button.visible && launcher != null ?
                _("Grant %s read-only access to the ProtonPlus lsfg-vk profile folder.").printf (launcher.title) +
                    "\n" + store.directory : "";
        }

        private bool saved_profile_available () {
            return !profiles_loaded || profiles.any_match ((item) => item.path == managed_path);
        }

        public void set_setup (LsfgVkSetup value, bool flatpak) {
            setup = value;
            setup_link.uri = setup.layer == LsfgVkAvailability.LEGACY_LAYER ? LsfgVkSetup.UPGRADE_GUIDE :
                (flatpak ? LsfgVkSetup.FLATPAK_GUIDE : LsfgVkSetup.NATIVE_GUIDE);
            update_setup ();
        }

        public void set_custom_environment (bool value) {
            has_custom_environment = value;
            update_setup ();
        }

        public string mode_summary () {
            switch (mode) {
                case LsfgVkMode.PROFILE:
                    return profile == "" ? _("Enabled") : _("Enabled · Profile “%s”").printf (profile);
                case LsfgVkMode.DISABLED:
                    return _("Disabled");
                case LsfgVkMode.MIXED:
                    return _("Mixed");
                default:
                    return _("Automatic");
            }
        }

        private void refresh_mode () {
            subtitle = mode_summary ();
            profile_entry.visible = mode == LsfgVkMode.PROFILE && managed_path == null;
            picker_row.visible = mode == LsfgVkMode.PROFILE && profiles_loaded;
            edit_button.visible = managed_path != null && saved_profile_available ();
            delete_button.visible = edit_button.visible;
            refresh_access_row ();
        }

        private void update_setup () {
            string layer_status;
            switch (setup.layer) {
                case LsfgVkAvailability.DETECTED: layer_status = _("Vulkan layer detected"); break;
                case LsfgVkAvailability.MISSING: layer_status = _("Vulkan layer missing"); break;
                default: layer_status = _("Vulkan layer unverified"); break;
            }
            setup_row.subtitle = setup.layer == LsfgVkAvailability.LEGACY_LAYER ?
                _("lsfg-vk 1.x detected. Upgrade to lsfg-vk 2.x to use ProtonPlus profile controls.") :
                _("%s · %s").printf (layer_status, dll_status ());
            use_profile.sensitive = profile_available;
            profile_entry.editable = profile_available;
        }

        private string dll_status () {
            if (has_custom_environment)
                return _("DLL path depends on environment settings");
            switch (setup.dll) {
                case LsfgVkAvailability.DETECTED:
                    return _("lsfg-vk.dll detected");
                case LsfgVkAvailability.MISSING:
                    return _("lsfg-vk.dll missing");
                default:
                    return _("lsfg-vk.dll unverified");
            }
        }
    }
}
