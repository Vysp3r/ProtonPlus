namespace ProtonPlus.Widgets.Preferences {
    public class PreferencesDialog : Adw.PreferencesDialog, Utils.ControllerNavigationHost {
        const int64 KILOBYTE = 1000;
        const string DOWNLOAD_SPEED_LIMIT_KEY = "download-speed-limit-bps";
        Adw.PreferencesPage[] controller_pages = {};
        Adw.NavigationPage? active_subpage;
        StringBuilder system_information = new StringBuilder ();
        Adw.EntryRow? proxy_url_row;
        Adw.ActionRow? proxy_url_error;
        Adw.SpinRow? download_speed_limit_row;
        ulong proxy_mode_changed_handler = 0;
        ulong proxy_url_writable_handler = 0;
        ulong download_speed_limit_changed_handler = 0;
        bool syncing_download_speed_limit = false;

        public PreferencesDialog (Gee.LinkedList<Models.Launcher> launchers, Services.ToolStorage? storage = null) {
            set_search_enabled (true);

            // General Page
            var general_page = new Adw.PreferencesPage () {
                title = _("General"),
                name = "general",
                icon_name = "preferences-system-symbolic"
            };
            add_controller_page (general_page);

            var appearance_group = new Adw.PreferencesGroup () {
                title = _("Appearance")
            };
            general_page.add (appearance_group);

            var theme_row = new ThemeRow ();
            appearance_group.add (theme_row);

            var language_row = new LanguageRow ();
            appearance_group.add (language_row);

            var controller_group = new Adw.PreferencesGroup () {
                title = _("Controller"),
            };
            general_page.add (controller_group);

            var confirm_button_choices = new Gtk.StringList (null);
            confirm_button_choices.append (_("Bottom face button"));
            confirm_button_choices.append (_("Right face button"));
            var confirm_button_row = new Adw.ComboRow () {
                title = _("Confirm Button"),
                subtitle = _("Choose which face button activates the selected control"),
                model = confirm_button_choices
            };
            confirm_button_row.set_selected ((uint) Globals.SETTINGS.get_enum ("controller-confirm-button"));
            confirm_button_row.notify["selected"].connect (() => {
                var selected = (int) confirm_button_row.get_selected ();
                if (selected >= 0 && selected <= 1 &&
                    Globals.SETTINGS.get_enum ("controller-confirm-button") != selected)
                    Globals.SETTINGS.set_enum ("controller-confirm-button", selected);
            });
            controller_group.add (confirm_button_row);

            var controller_haptics_row = new Adw.SwitchRow () {
                title = _("Controller Vibration"),
                subtitle = _("Use subtle vibration for controller actions and navigation limits")
            };
            Globals.SETTINGS.bind ("controller-haptics-enabled", controller_haptics_row,
                "active", SettingsBindFlags.DEFAULT);
            controller_group.add (controller_haptics_row);

            // Tools Page
            var tools_page = new Adw.PreferencesPage () {
                title = _("Tools"),
                name = "tools",
                icon_name = "applications-system-symbolic"
            };
            add_controller_page (tools_page);
            add_controller_page (new StoragePage (launchers, storage));

            var updates_group = new Adw.PreferencesGroup () {
                title = _("Automatic Updates"),
                description = _("Check for and install updates to eligible installed tools")
            };
            tools_page.add (updates_group);

            var background_updates_row = new Adw.SwitchRow () {
                title = _("Scheduled Updates"),
                subtitle = _("Check for and install updates on a schedule, even when ProtonPlus is closed"),
            };
            Globals.SETTINGS.bind ("background-updates", background_updates_row, "active", SettingsBindFlags.DEFAULT);
            updates_group.add (background_updates_row);

            var background_updates_frequency_row = new BackgroundUpdatesFrequencyRow () {
                title = _("Update Frequency"),
            };
            background_updates_row.bind_property ("active", background_updates_frequency_row, "sensitive", BindingFlags.SYNC_CREATE);
            updates_group.add (background_updates_frequency_row);

            var check_updates_on_boot_row = new Adw.SwitchRow () {
                title = _("At System Startup"),
                subtitle = _("Check for updates and install them at system startup"),
            };
            Globals.SETTINGS.bind ("check-updates-on-boot", check_updates_on_boot_row, "active", SettingsBindFlags.DEFAULT);
            updates_group.add (check_updates_on_boot_row);
            updates_group.add (new UpdateScheduleStatusRow ());

            var check_updates_on_launch_row = new Adw.SwitchRow () {
                title = _("When ProtonPlus Starts"),
                subtitle = _("Check for updates and install them when you open ProtonPlus"),
            };
            Globals.SETTINGS.bind ("check-updates-on-launch", check_updates_on_launch_row, "active", SettingsBindFlags.DEFAULT);
            updates_group.add (check_updates_on_launch_row);

            var prefix_group = new Adw.PreferencesGroup () {
                title = _("Update Behavior")
            };
            tools_page.add (prefix_group);

            var migrate_default_prefix_row = new Adw.SwitchRow () {
                title = _("Migrate Default Prefix"),
                subtitle = _("Carry over the tool’s bundled default Wine prefix when replacing it with an update"),
            };
            Globals.SETTINGS.bind ("migrate-default-prefix", migrate_default_prefix_row, "active", SettingsBindFlags.DEFAULT);
            prefix_group.add (migrate_default_prefix_row);

            var tools_behavior_group = new Adw.PreferencesGroup () {
                title = _("Tool Visibility")
            };
            tools_page.add (tools_behavior_group);

            var legacy_tools_row = new Adw.SwitchRow () {
                title = _("Show Legacy Tools"),
                subtitle = _("Display older tools that are no longer actively maintained"),
            };
            Globals.SETTINGS.bind ("show-legacy-tools", legacy_tools_row, "active", SettingsBindFlags.DEFAULT);
            tools_behavior_group.add (legacy_tools_row);

            var niche_tools_row = new Adw.SwitchRow () {
                title = _("Show Niche Tools"),
                subtitle = _("Display newer or lesser-known compatibility tools, including builds for specific games"),
            };
            Globals.SETTINGS.bind ("show-niche-tools", niche_tools_row, "active", SettingsBindFlags.DEFAULT);
            tools_behavior_group.add (niche_tools_row);

            // Launchers Page
            var launchers_page = new Adw.PreferencesPage () {
                title = _("Steam"),
                name = "steam",
                icon_name = "application-x-executable-symbolic"
            };

            bool has_launchers = false;
            foreach (var launcher in launchers) {
                var steam_launcher = launcher as Models.Launchers.Steam;
                if (steam_launcher == null)
                    continue;

                var steam_group = new Adw.PreferencesGroup () {
                    title = _("Steam (%s)").printf (steam_launcher.get_installation_type_title ()),
                };

                var compatibility_tools = new Gee.ArrayList<ProtonPlus.Models.CompatibilityTool> ();
                foreach (var compatibility_tool in steam_launcher.compatibility_tools) {
                    if (compatibility_tool.is_assignable && compatibility_tool.is_available &&
                        !compatibility_tool.macos_only
                        && !Models.Launchers.Steam.is_steam_linux_runtime (compatibility_tool.display_title, compatibility_tool.internal_title))
                        compatibility_tools.add (compatibility_tool);
                }
                compatibility_tools.sort ((a, b) => {
                    return strcmp (
                        b.display_title.collate_key_for_filename (),
                        a.display_title.collate_key_for_filename ()
                    );
                });

                var model = new GLib.ListStore (typeof (ProtonPlus.Models.CompatibilityTool));
                foreach (var compatibility_tool in compatibility_tools) {
                    model.append (compatibility_tool);
                }

                var expression = new Gtk.PropertyExpression (typeof (ProtonPlus.Models.CompatibilityTool), null, "display_title");

                var compatibility_tool_row = new ToolRow (model, expression) {
                    title = _("Default Compatibility Tool"),
                    subtitle = _("The compatibility tool games will use by default")
                };

                if (compatibility_tools.size == 0) {
                    compatibility_tool_row.subtitle = _("No compatibility tools are available for this Steam installation");
                    compatibility_tool_row.sensitive = false;
                } else {
                    steam_launcher.bind_property ("default-compatibility-tool-changing", compatibility_tool_row,
                        "sensitive", BindingFlags.SYNC_CREATE | BindingFlags.INVERT_BOOLEAN);
                }
                steam_launcher.bind_property ("default-compatibility-tool", compatibility_tool_row, "selected",
                    BindingFlags.SYNC_CREATE, (binding, source, ref target) => {
                        target.set_uint (find_tool_position (compatibility_tools, source.get_string ()));
                        return true;
                    });

                compatibility_tool_row.notify["selected-item"].connect (() => {
                    if (steam_launcher.default_compatibility_tool_changing)
                        return;
                    var selected_tool = compatibility_tool_row.get_selected_item () as ProtonPlus.Models.CompatibilityTool;
                    if (selected_tool == null ||
                        selected_tool.internal_title == steam_launcher.default_compatibility_tool)
                        return;
                    var application = GLib.Application.get_default ();
                    application?.hold ();
                    steam_launcher.change_default_compatibility_tool_async.begin (selected_tool.internal_title, (obj, res) => {
                        var outcome = steam_launcher.change_default_compatibility_tool_async.end (res);
                        application?.release ();
                        if (!get_mapped ())
                            return;
                        compatibility_tool_row.set_selected (
                            find_tool_position (compatibility_tools, steam_launcher.default_compatibility_tool)
                        );
                        if (outcome.result == Services.SteamConfigurationMutationResult.STAGED) {
                            add_toast (new Adw.Toast (_("Restart Steam to apply the default compatibility tool")));
                        } else if (!outcome.accepted) {
                            var dialog = new Adw.AlertDialog (
                                _("Couldn’t change the default compatibility tool"),
                                outcome.error ?? _("Steam’s configuration could not be updated.")
                            );
                            dialog.add_response ("close", _("Close"));
                            dialog.set_default_response ("close");
                            dialog.set_close_response ("close");
                            Window.present_dialog_for_controller (dialog, this);
                        }
                    });
                });
                steam_group.add (compatibility_tool_row);

                if (steam_launcher.game_library_available && steam_launcher.profile != null) {
                    var profiles_model = new GLib.ListStore (typeof (ProtonPlus.Models.SteamProfile));
                    foreach (var profile in steam_launcher.profiles) {
                        profiles_model.append (profile);
                    }

                    var profile_row = new SteamProfileRow (profiles_model) {
                        title = _("Steam Profile"),
                    };
                    profile_row.set_sensitive (steam_launcher.profiles.length () > 1 &&
                        Globals.SETTINGS.is_writable ("steam-selected-profile-ids"));

                    var shortcut_row = new SteamShortcutRow (steam_launcher.profile);

                    for (var i = 0; i < (int) steam_launcher.profiles.length (); i++) {
                        if (steam_launcher.profiles.nth_data (i) == steam_launcher.profile) {
                            profile_row.set_selected ((uint) i);
                            break;
                        }
                    }

                    var accepted_profile_selection = profile_row.get_selected ();
                    profile_row.notify["selected-item"].connect (() => {
                        var selected_profile = profile_row.get_selected_item () as ProtonPlus.Models.SteamProfile;
                        if (selected_profile == null || selected_profile == steam_launcher.profile)
                            return;
                        if (!steam_launcher.save_profile_id (Globals.SETTINGS, selected_profile.steam_id)) {
                            profile_row.set_selected (accepted_profile_selection);
                            var dialog = new Adw.AlertDialog (
                                _("Couldn’t save the Steam profile"),
                                _("The previous profile is still selected.")
                            );
                            dialog.add_response ("close", _("Close"));
                            dialog.set_close_response ("close");
                            Window.present_dialog_for_controller (dialog, profile_row);
                            return;
                        }
                        accepted_profile_selection = profile_row.get_selected ();
                        shortcut_row.load (selected_profile);
                        steam_launcher.switch_profile.begin (selected_profile);
                    });
                    steam_group.add (profile_row);
                    steam_group.add (shortcut_row);
                }

                launchers_page.add (steam_group);
                has_launchers = true;
            }

            if (has_launchers) {
                add_controller_page (launchers_page);
            }

            // Advanced Page
            var advanced_page = new Adw.PreferencesPage () {
                title = _("Advanced"),
                name = "advanced",
                icon_name = "preferences-other-symbolic"
            };
            add_controller_page (advanced_page);

            var tokens_group = new Adw.PreferencesGroup () {
                title = _("API Tokens"),
                description = _("Optional tokens increase GitHub and GitLab request limits")
            };

            var github_access_token_row = AccessTokenRow.create (
                "GitHub",
                "github-symbolic",
                "https://github.com/settings/tokens"
            );
            Globals.SETTINGS.bind ("github-api-key", github_access_token_row, "text", SettingsBindFlags.DEFAULT);
            tokens_group.add (github_access_token_row);

            var gitlab_access_token_row = AccessTokenRow.create (
                "GitLab",
                "gitlab-symbolic",
                "https://gitlab.com/-/user_settings/personal_access_tokens"
            );
            Globals.SETTINGS.bind ("gitlab-api-key", gitlab_access_token_row, "text", SettingsBindFlags.DEFAULT);
            tokens_group.add (gitlab_access_token_row);

            var network_group = new Adw.PreferencesGroup () {
                title = _("Network")
            };
            advanced_page.add (network_group);
            advanced_page.add (tokens_group);

            var proxy_mode_row = new ProxyModeRow ();
            network_group.add (proxy_mode_row);

            proxy_url_row = new Adw.EntryRow () {
                title = _("Proxy URL"),
                show_apply_button = true,
            };
            Utils.TextInputMetadataPolicy.apply ((!) proxy_url_row, Utils.TextInputFieldKind.URL);
            proxy_url_row.set_tooltip_text (_("Example: http://127.0.0.1:7890 or socks5://127.0.0.1:1080"));
            Globals.SETTINGS.bind ("proxy-url", proxy_url_row, "text",
                SettingsBindFlags.GET | SettingsBindFlags.NO_SENSITIVITY);
            network_group.add (proxy_url_row);
            proxy_url_error = new Adw.ActionRow () {
                use_markup = false,
                visible = false,
            };
            proxy_url_error.add_css_class ("error");
            network_group.add (proxy_url_error);
            proxy_url_row.apply.connect (apply_proxy_url);
            proxy_url_row.notify["text"].connect (clear_proxy_url_error);
            proxy_mode_changed_handler = Globals.SETTINGS.changed["proxy-mode"].connect (update_proxy_url_sensitivity);
            proxy_url_writable_handler = Globals.SETTINGS.writable_changed["proxy-url"].connect (update_proxy_url_sensitivity);
            update_proxy_url_sensitivity ();

            var mirror_row = new Adw.EntryRow () {
                title = _("GitHub Download Mirror"),
                show_apply_button = true
            };
            Utils.TextInputMetadataPolicy.apply (mirror_row, Utils.TextInputFieldKind.URL);
            mirror_row.set_tooltip_text (_("Example: %s").printf ("https://mirror.example/"));
            Globals.SETTINGS.bind (Utils.GitHubDownloadMirror.SETTINGS_KEY, mirror_row, "text", SettingsBindFlags.GET);
            var mirror_description = _("Use a trusted mirror for GitHub release downloads. Leave empty for direct downloads.");
            var mirror_help = new Gtk.Label (mirror_description) {
                wrap = true,
                xalign = 0,
                margin_top = 6,
                margin_bottom = 6,
                margin_start = 12,
                margin_end = 12
            };
            mirror_help.add_css_class ("dim-label");
            mirror_row.apply.connect (() => {
                try {
                    var prefix = Utils.GitHubDownloadMirror.normalize (mirror_row.text);
                    if (!Globals.SETTINGS.set_string (Utils.GitHubDownloadMirror.SETTINGS_KEY, prefix)) {
                        mirror_row.add_css_class ("error");
                        mirror_help.label = _("Couldn’t save the download mirror.");
                        return;
                    }
                    mirror_row.text = prefix;
                    mirror_row.remove_css_class ("error");
                    mirror_help.label = mirror_description;
                } catch (Error e) {
                    mirror_row.add_css_class ("error");
                    mirror_help.label = _("Enter an HTTPS mirror URL without credentials, a query, or a fragment.");
                }
            });

            download_speed_limit_row = new Adw.SpinRow.with_range (0, 10240, 1) {
                title = _("Download Speed Limit"),
                subtitle = _("Maximum total speed in KB/s for all downloads. Set to 0 for unlimited.")
            };
            ((!) download_speed_limit_row).set_digits (0);
            ((!) download_speed_limit_row).set_tooltip_text (_("This limit is shared across all active downloads."));
            update_download_speed_limit_row ();
            ((!) download_speed_limit_row).notify["value"].connect (() => {
                if (syncing_download_speed_limit)
                    return;
                var limit_kbps = (int64) Math.round (((!) download_speed_limit_row).get_value ());
                var limit_bps = limit_kbps * KILOBYTE;
                if (Globals.SETTINGS.get_int64 (DOWNLOAD_SPEED_LIMIT_KEY) != limit_bps)
                    Globals.SETTINGS.set_int64 (DOWNLOAD_SPEED_LIMIT_KEY, limit_bps);
            });
            download_speed_limit_changed_handler = Globals.SETTINGS.changed[DOWNLOAD_SPEED_LIMIT_KEY].connect (
                update_download_speed_limit_row
            );
            network_group.add ((!) download_speed_limit_row);
            // PreferencesGroup places non-row children below its entire row list.
            // Keep the mirror last so its help and validation text sit beneath it.
            network_group.add (mirror_row);
            network_group.add (mirror_help);

            var maintenance_group = new Adw.PreferencesGroup () {
                title = _("Maintenance"),
                description = _("Refresh app data or clear cached files")
            };
            advanced_page.add (maintenance_group);
            maintenance_group.add (new RefreshApplicationDataRow ());
            var cache_row = new DeleteCacheRow ();
            cache_row.clear_finished.connect ((success) => {
                if (get_mapped ())
                    add_toast (new Adw.Toast (success ? _("Cache cleared") : _("Couldn’t clear the cache")));
            });
            maintenance_group.add (cache_row);

            // Read-only troubleshooting information
            var system_page = new Adw.PreferencesPage () {
                title = _("System Information"),
                icon_name = "computer-symbolic"
            };
            var troubleshooting_group = new Adw.PreferencesGroup () {
                title = _("Troubleshooting")
            };
            advanced_page.add (troubleshooting_group);
            add_subpage_row (troubleshooting_group, system_page, _("System Information"),
                _("Environment, dependencies, and detected launchers"), "system-information");

            var copy_group = new Adw.PreferencesGroup ();
            var copy_row = new Adw.ActionRow () {
                title = _("Copy System Information"),
                activatable = true,
                sensitive = false
            };
            copy_row.add_suffix (new Gtk.Image.from_icon_name ("edit-copy-symbolic"));
            copy_row.activated.connect (() => {
                get_clipboard ().set_text (system_information.str);
                add_toast (new Adw.Toast (_("System information copied")));
            });
            copy_group.add (copy_row);
            system_page.add (copy_group);

            var environment_group = new Adw.PreferencesGroup () {
                title = _("Software Environment")
            };
            system_page.add (environment_group);

            environment_group.add (create_status_row (
                _("SteamOS"), Globals.IS_STEAM_OS, _("Yes"), _("No")
            ));
            environment_group.add (create_status_row (
                _("Flatpak"), Globals.IS_FLATPAK, _("Yes"), _("No")
            ));

            var hardware_group = new Adw.PreferencesGroup () {
                title = _("Hardware")
            };
            system_page.add (hardware_group);

            string hwcaps_str = "";
            foreach (var hwcap in Globals.HWCAPS) {
                if (hwcaps_str != "")
                    hwcaps_str += ", ";
                hwcaps_str += hwcap;
            }

            system_information.append_printf ("%s: %s\n", _("CPU Features"),
                hwcaps_str != "" ? hwcaps_str : _("None detected"));
            hardware_group.add (new Adw.ActionRow () {
                title = _("CPU Features"),
                subtitle = hwcaps_str != "" ? hwcaps_str : _("None detected"),
                subtitle_selectable = true,
            });

            var dependencies_group = new Adw.PreferencesGroup () {
                title = _("Dependencies")
            };
            system_page.add (dependencies_group);

            dependencies_group.add (create_status_row (
                _("Proton-Autogen command"), Globals.PROTON_AUTOGEN_INSTALLED
            ));
            dependencies_group.add (create_status_row (
                _("Protontricks"), Globals.PROTONTRICKS_INSTALLED
            ));
            dependencies_group.add (create_status_row (
                _("Protontricks (Flatpak)"), Globals.PROTONTRICKS_FLATPAK_INSTALLED
            ));
            dependencies_group.add (create_status_row (
                _("MangoHud"), Globals.MANGOHUD_INSTALLED
            ));
            dependencies_group.add (create_status_row (
                _("MangoHud (Flatpak)"), Globals.MANGOHUD_FLATPAK_INSTALLED
            ));
            dependencies_group.add (create_status_row (
                _("Gamescope"), Globals.GAMESCOPE_INSTALLED
            ));
            dependencies_group.add (create_status_row (
                _("ScopeBuddy"), Globals.SCOPEBUDDY_INSTALLED
            ));
            dependencies_group.add (create_status_row (
                _("Feral Gamemode"), Globals.GAMEMODE_INSTALLED
            ));

            var detected_launchers_group = new Adw.PreferencesGroup () {
                title = _("Detected Launchers")
            };
            system_page.add (detected_launchers_group);

            populate_detected_launchers.begin (detected_launchers_group, copy_row);
        }

        private static uint find_tool_position (Gee.List<Models.CompatibilityTool> tools, string? id) {
            for (var index = 0; index < tools.size; index++) {
                if (tools[index].internal_title == id)
                    return (uint) index;
            }
            return Gtk.INVALID_LIST_POSITION;
        }

        private async void populate_detected_launchers (Adw.PreferencesGroup group, Adw.ActionRow copy_row) {
            foreach (var launcher in yield Models.Launcher.detect_candidates_async ()) {
                group.add (create_status_row (
                    "%s (%s)".printf (launcher.title, launcher.get_installation_type_title ()),
                    launcher.installed
                ));
            }
            copy_row.sensitive = true;
        }

        Adw.ActionRow create_status_row (string title, bool available,
            string? available_label = null, string? unavailable_label = null) {
            system_information.append_printf ("%s: %s\n", title,
                available ? available_label ?? _("Installed") : unavailable_label ?? _("Not installed"));
            var status_label = new Gtk.Label (
                available
                    ? available_label ?? _("Installed")
                    : unavailable_label ?? _("Not installed")
            ) {
                valign = Gtk.Align.CENTER,
            };
            status_label.add_css_class ("dim-label");

            var row = new Adw.ActionRow () {
                title = title,
            };
            row.add_suffix (status_label);
            return row;
        }

        void add_subpage_row (Adw.PreferencesGroup group, Adw.PreferencesPage content,
            string title, string subtitle, string tag) {
            var toolbar = new Adw.ToolbarView ();
            toolbar.add_top_bar (new Adw.HeaderBar ());
            toolbar.content = content;
            var page = new Adw.NavigationPage.with_tag (toolbar, title, tag);
            var row = new Adw.ActionRow () {
                title = title,
                subtitle = subtitle,
                activatable = true
            };
            row.add_suffix (new Gtk.Image.from_icon_name ("go-next-symbolic"));
            row.activated.connect (() => {
                active_subpage = page;
                push_subpage (page);
            });
            page.hidden.connect (() => {
                if (active_subpage == page) {
                    active_subpage = null;
                    row.grab_focus ();
                }
            });
            group.add (row);
        }

        void add_controller_page (Adw.PreferencesPage page) {
            add (page);
            controller_pages += page;
        }

        void update_proxy_url_sensitivity () {
            if (proxy_url_row == null)
                return;
            var manual = Globals.SETTINGS.get_enum ("proxy-mode") == 1;
            proxy_url_row.sensitive = manual && Globals.SETTINGS.is_writable ("proxy-url");
            var configured = Globals.SETTINGS.get_string ("proxy-url").strip ();
            set_proxy_url_error (manual && !Utils.Web.is_valid_proxy_url (configured)
                ? _("Enter and apply a valid proxy URL to use the manual proxy.") : null);
        }

        void apply_proxy_url () {
            if (proxy_url_row == null || !proxy_url_row.sensitive)
                return;
            var url = proxy_url_row.text.strip ();
            if (!Utils.Web.is_valid_proxy_url (url)) {
                set_proxy_url_error (_("Enter an HTTP, HTTPS, or SOCKS proxy URL with a host and optional port."));
                return;
            }
            if (!Globals.SETTINGS.set_string ("proxy-url", url)) {
                set_proxy_url_error (_("Couldn’t save the proxy URL."));
                return;
            }
            proxy_url_row.text = url;
            set_proxy_url_error (null);
        }

        void clear_proxy_url_error () {
            set_proxy_url_error (null);
        }

        void set_proxy_url_error (string? message) {
            if (proxy_url_row == null || proxy_url_error == null)
                return;
            proxy_url_error.title = message ?? "";
            proxy_url_error.visible = message != null;
            if (message == null)
                proxy_url_row.remove_css_class ("error");
            else
                proxy_url_row.add_css_class ("error");
        }

        void update_download_speed_limit_row () {
            if (download_speed_limit_row == null || Globals.SETTINGS == null)
                return;

            var limit_bps = Globals.SETTINGS.get_int64 (DOWNLOAD_SPEED_LIMIT_KEY);
            if (limit_bps < 0)
                limit_bps = 0;

            syncing_download_speed_limit = true;
            download_speed_limit_row.set_value ((double) limit_bps / KILOBYTE);
            syncing_download_speed_limit = false;
        }

        public override void dispose () {
            if (proxy_mode_changed_handler != 0 && Globals.SETTINGS != null) {
                Globals.SETTINGS.disconnect (proxy_mode_changed_handler);
                proxy_mode_changed_handler = 0;
            }
            if (proxy_url_writable_handler != 0 && Globals.SETTINGS != null) {
                Globals.SETTINGS.disconnect (proxy_url_writable_handler);
                proxy_url_writable_handler = 0;
            }

            if (download_speed_limit_changed_handler != 0 && Globals.SETTINGS != null) {
                Globals.SETTINGS.disconnect (download_speed_limit_changed_handler);
                download_speed_limit_changed_handler = 0;
            }

            proxy_url_row = null;
            proxy_url_error = null;
            download_speed_limit_row = null;
            base.dispose ();
        }

        public bool controller_switch_page (int delta) {
            if (active_subpage != null)
                return false;
            int count = controller_pages.length;
            if (count < 2)
                return false;

            var current = visible_page;
            int current_index = 0;
            for (int i = 0; i < count; i++) {
                if (controller_pages[i] == current) {
                    current_index = i;
                    break;
                }
            }

            for (int step = 1; step <= count; step++) {
                int index = ((current_index + delta * step) % count + count) % count;
                if (controller_pages[index].visible && controller_pages[index] != current) {
                    visible_page = controller_pages[index];
                    return true;
                }
            }
            return false;
        }

        public bool controller_can_switch_page () {
            if (active_subpage != null)
                return false;
            int visible_count = 0;
            foreach (var page in controller_pages) {
                if (page.visible)
                    visible_count++;
            }
            return visible_count >= 2;
        }

        public bool controller_prefers_initial_focus_after_switch () {
            return true;
        }

        public string get_controller_page_id () {
            if (active_subpage != null)
                return "preferences:%s".printf (active_subpage.tag);
            for (int i = 0; i < controller_pages.length; i++) {
                if (controller_pages[i] == visible_page)
                    return "preferences:%d".printf (i);
            }
            return "preferences:unknown";
        }

        public Object? get_controller_page_root () {
            return active_subpage != null ? (Object) active_subpage : (Object) visible_page;
        }

        public Object? get_controller_initial_focus () {
            Gtk.Widget? page = active_subpage != null ? (Gtk.Widget) active_subpage : (Gtk.Widget) visible_page;
            return page == null ? null : find_first_preferences_row (page);
        }

        Gtk.Widget? find_first_preferences_row (Gtk.Widget root) {
            if (!root.get_mapped () || !root.is_visible () || !root.is_sensitive ())
                return null;
            if (root is Adw.PreferencesRow && root.get_focusable ())
                return root;

            var child = root.get_first_child ();
            while (child != null) {
                var target = find_first_preferences_row (child);
                if (target != null)
                    return target;
                child = child.get_next_sibling ();
            }
            return null;
        }

        public bool controller_navigate_back () {
            return active_subpage != null && pop_subpage ();
        }

        public bool controller_can_navigate_back () {
            return active_subpage != null;
        }
    }
}
