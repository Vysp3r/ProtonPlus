namespace ProtonPlus.Widgets.Games {
    using LaunchOptions;
    using Services;

    internal class LsfgVkControl : Adw.ExpanderRow {
        public signal void mode_changed ();

        private Gtk.CheckButton automatic = new Gtk.CheckButton ();
        private Gtk.CheckButton use_profile = new Gtk.CheckButton ();
        private Gtk.CheckButton disabled = new Gtk.CheckButton ();
        private Adw.EntryRow profile_entry = new Adw.EntryRow () { title = _("Profile name"), use_markup = false };
        private Adw.ActionRow mixed = new Adw.ActionRow () { title = _("Mixed"), visible = false };
        private Adw.ActionRow layer = new Adw.ActionRow () { use_markup = false };
        private Adw.ActionRow dll = new Adw.ActionRow () { use_markup = false };
        private Adw.ActionRow custom = new Adw.ActionRow () {
            title = _("Custom lsfg-vk environment settings can change which configuration or profile is used."),
            use_markup = false, visible = false
        };
        private Gtk.LinkButton setup_link = new Gtk.LinkButton.with_label (
            LsfgVkSetup.NATIVE_GUIDE, _("lsfg-vk setup instructions")) { halign = Gtk.Align.END };
        private bool loading;
        private bool has_custom_environment;
        private LsfgVkSetup setup = new LsfgVkSetup ();

        public LsfgVkMode mode { get; private set; }
        public string profile { get { return profile_entry.text; } }
        public bool profile_available { get { return setup.layer != LsfgVkAvailability.MISSING &&
            (has_custom_environment || setup.dll != LsfgVkAvailability.MISSING); } }
        public string? validation_error {
            owned get {
                if (mode != LsfgVkMode.PROFILE)
                    return null;
                if (!profile_available)
                    return _("Complete lsfg-vk setup before choosing a new profile.");
                if (!LsfgVkOptions.valid_profile (profile))
                    return _("Enter a nonblank profile name on one line.");
                return null;
            }
        }

        public LsfgVkControl () {
            Object (title: _("lsfg-vk frame generation"), use_markup: false);
            use_profile.group = automatic;
            disabled.group = automatic;
            add_row (mixed);
            add_mode (automatic, LsfgVkMode.AUTOMATIC, _("Automatic"),
                _("Use lsfg-vk’s matching and any inherited environment."));
            add_mode (use_profile, LsfgVkMode.PROFILE, _("Use a profile"),
                _("Enter the exact profile name from your lsfg-vk configuration."));
            add_mode (disabled, LsfgVkMode.DISABLED, _("Disabled"), "");
            Utils.TextInputMetadataPolicy.apply (profile_entry, Utils.TextInputFieldKind.PATH_OR_IDENTIFIER);
            profile_entry.changed.connect (() => {
                if (!loading) {
                    refresh_mode ();
                    mode_changed ();
                }
            });
            add_row (profile_entry);
            add_row (custom);
            add_row (layer);
            add_row (dll);
            var link_row = new Adw.PreferencesRow () { child = setup_link };
            add_row (link_row);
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
                mode = value;
                refresh_mode ();
                mode_changed ();
            });
            add_row (row);
        }

        public void load (LsfgVkMode value, string profile) {
            loading = true;
            mode = value;
            profile_entry.text = profile;
            automatic.active = value == LsfgVkMode.AUTOMATIC;
            use_profile.active = value == LsfgVkMode.PROFILE;
            disabled.active = value == LsfgVkMode.DISABLED;
            refresh_mode ();
            loading = false;
        }

        public void set_setup (LsfgVkSetup value, bool flatpak) {
            setup = value;
            setup_link.uri = flatpak ? LsfgVkSetup.FLATPAK_GUIDE : LsfgVkSetup.NATIVE_GUIDE;
            update_setup ();
        }

        public void set_custom_environment (bool value) {
            has_custom_environment = value;
            custom.visible = value;
            update_setup ();
        }

        public string mode_summary () {
            switch (mode) {
                case LsfgVkMode.PROFILE:
                    return profile == "" ? _("Use a profile") : _("Profile “%s”").printf (profile);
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
            mixed.visible = mode == LsfgVkMode.MIXED;
            profile_entry.visible = mode == LsfgVkMode.PROFILE;
        }

        private void update_setup () {
            layer.title = _("lsfg-vk v2 Vulkan layer");
            layer.subtitle = describe (setup.layer);
            dll.title = _("Lossless Scaling lsfg-vk.dll");
            dll.subtitle = describe (has_custom_environment ? LsfgVkAvailability.UNKNOWN : setup.dll);
            use_profile.sensitive = profile_available;
            profile_entry.editable = profile_available;
        }

        private static string describe (LsfgVkAvailability status) {
            switch (status) {
                case LsfgVkAvailability.DETECTED:
                    return _("Detected");
                case LsfgVkAvailability.MISSING:
                    return _("Missing");
                default:
                    return _("Could not verify for this launcher");
            }
        }
    }
}
