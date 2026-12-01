namespace ProtonPlus.Widgets.Games {
    public class ExtraButton : Object {
        public Gtk.MenuButton button { get; private set; }
        GameActionTarget target;
        GameActionAvailability? availability;
        Gtk.PopoverMenu actions_popover;
        SimpleAction custom_executable_action;
        SimpleAction open_install_directory_action;
        SimpleAction open_prefix_directory_action;
        SimpleAction open_protontricks_action;
        SimpleAction open_protondb_action;
        SimpleAction open_anticheat_action;
        SimpleAction optiscaler_action;
        ulong awacy_status_handler = 0;
        ulong awacy_lookup_complete_handler = 0;
        bool bound = false;

        public ExtraButton (GameActionTarget target) {
            this.target = target;
            button = new Gtk.MenuButton ();

            var action_group = new SimpleActionGroup ();
            custom_executable_action = create_action (
                action_group, "custom-executable", () => open_custom_executable.begin ()
            );
            open_install_directory_action = create_action (
                action_group, "open-install-directory", open_install_directory
            );
            open_prefix_directory_action = create_action (
                action_group, "open-prefix-directory", open_prefix_directory
            );
            open_protontricks_action = create_action (
                action_group, "open-protontricks", open_protontricks
            );
            open_protondb_action = create_action (
                action_group, "open-protondb", open_protondb
            );
            open_anticheat_action = create_action (
                action_group, "open-anticheat", open_anticheat_from_popover
            );
            optiscaler_action = create_action (
                action_group, "optiscaler", () => manage_optiscaler.begin ()
            );
            button.insert_action_group ("game", action_group);

            actions_popover = new Gtk.PopoverMenu.from_model (new Menu ());
            actions_popover.closed.connect (() => {
                if (bound && target.item != null && button.get_mapped () &&
                    button.is_sensitive ())
                    button.grab_focus ();
            });
            button.set_popover (actions_popover);
            Window.register_popover_for_controller (
                actions_popover, button
            );

            button.set_icon_name ("view-more-symbolic");
            button.set_tooltip_text (_("Game Actions"));
            button.set_has_frame (false);
            button.add_css_class ("flat");
            unbind ();
        }

        public void bind (GameListItem item) {
            disconnect_anticheat ();
            bound = true;
            var steam_game = item.game as Models.Games.Steam;
            if (steam_game != null) {
                awacy_status_handler = ((!) steam_game).notify["awacy-status"].connect (
                    refresh
                );
                awacy_lookup_complete_handler = ((!) steam_game).notify["awacy-lookup-complete"].connect (
                    refresh
                );
            }
            refresh ();
            button.update_property (
                Gtk.AccessibleProperty.LABEL,
                _("Actions for %s").printf (item.game.name),
                -1
            );
        }

        public void unbind () {
            bound = false;
            button.popdown ();
            disconnect_anticheat ();
            availability = null;
            button.set_sensitive (false);
            button.set_visible (false);
            actions_popover.set_menu_model (new Menu ());
            button.reset_property (Gtk.AccessibleProperty.LABEL);
        }

        void refresh () {
            var item = target.item;
            if (item == null)
                return;
            var steam_game = ((!) item).game as Models.Games.Steam;
            availability = GameActionAvailability.evaluate (
                steam_game != null,
                ((!) item).is_non_steam,
                ((!) item).is_native,
                ((!) item).has_install_directory,
                ((!) item).has_prefix_directory,
                Globals.PROTONTRICKS_INSTALLED ||
                    Globals.PROTONTRICKS_FLATPAK_INSTALLED,
                steam_game?.awacy_status,
                steam_game?.awacy_name != null,
                steam_game?.awacy_lookup_complete ?? false
            );

            var current = (!) availability;
            custom_executable_action.set_enabled (
                current.enable_custom_executable
            );
            open_install_directory_action.set_enabled (
                current.show_install_directory
            );
            open_prefix_directory_action.set_enabled (current.show_prefix_directory);
            open_protontricks_action.set_enabled (current.show_protontricks);
            open_protondb_action.set_enabled (current.show_protondb);
            open_anticheat_action.set_enabled (current.enable_anticheat);
            var show_optiscaler = supports_optiscaler ((!) item);
            optiscaler_action.set_enabled (show_optiscaler);

            var menu = new Menu ();
            if (current.show_custom_executable)
                menu.append (_("_Run Custom Executable…"), "game.custom-executable");
            if (current.show_install_directory)
                menu.append (_("Open _Game Folder"), "game.open-install-directory");
            if (current.show_prefix_directory)
                menu.append (_("Open _Prefix Folder"), "game.open-prefix-directory");
            if (current.show_protontricks)
                menu.append (_("Open in Proton_tricks"), "game.open-protontricks");
            if (current.show_protondb)
                menu.append (_("Open Proton_DB"), "game.open-protondb");
            if (current.show_anticheat)
                menu.append (anticheat_label (current.anticheat_state), "game.open-anticheat");
            if (show_optiscaler)
                menu.append (_("Manage _OptiScaler…"), "game.optiscaler");
            actions_popover.set_menu_model (menu);
            button.set_sensitive (current.has_secondary_actions || show_optiscaler);
            button.set_visible (current.has_secondary_actions || show_optiscaler);
        }

        static bool supports_optiscaler (GameListItem item) {
            if (!item.has_install_directory)
                return false;
            if (item.game is Models.Games.Steam)
                return !item.is_non_steam && (!item.is_native || Services.GameOptiScaler.has_receipt (item.game.installdir));
            var lutris = item.game as Models.Games.Lutris;
            return lutris != null && lutris.can_edit_compatibility_tool;
        }

        async void manage_optiscaler () {
            var item = target.item;
            var root = button.get_root () as Gtk.Window;
            if (item == null || root == null || !supports_optiscaler ((!) item))
                return;
            var game = ((!) item).game;
            try {
                var lutris = game as Models.Games.Lutris;
                Services.GameOptiScaler service = lutris != null ? lutris.optiscaler_service ()
                    : new Services.SteamOptiScaler ((Models.Games.Steam) game);
                var removing = Services.GameOptiScaler.has_receipt (game.installdir);
                string? executable = null;
                var dll = "dxgi";
                Services.OptiScalerSettings? settings = null;
                var confirm = new Adw.AlertDialog (_("Remove OptiScaler?"),
                    _("Close the launcher and game before removing OptiScaler. ProtonPlus keeps files that have been modified, including your settings."));
                if (!removing) {
                    var filter = new Gtk.FileFilter () { name = _("Windows executables") };
                    filter.add_suffix ("exe");
                    var filters = new ListStore (typeof (Gtk.FileFilter));
                    filters.append (filter);
                    var picker = new Gtk.FileDialog () {
                        title = _("Select the game executable"),
                        initial_folder = File.new_for_path (game.installdir),
                        filters = filters
                    };
                    if (lutris != null && Path.is_absolute (lutris.configured_executable)
                        && lutris.configured_executable.ascii_down ().has_suffix (".exe"))
                        picker.set_initial_file (File.new_for_path (lutris.configured_executable));
                    var file = yield picker.open ((!) root, null);
                    executable = file.get_path ();
                    if (executable == null || !still_selected ((!) item, (!) root))
                        return;
                    var choices = Services.GameOptiScaler.DLLS;
                    var loader = new Adw.AlertDialog (_("Choose the OptiScaler DLL"),
                        _("Use dxgi.dll unless the game's OptiScaler compatibility notes specify another DLL."));
                    var names = new Gtk.StringList (null);
                    foreach (var choice in choices)
                        names.append (choice + ".dll");
                    var dropdown = new Gtk.DropDown (names, null);
                    loader.set_extra_child (dropdown);
                    if (!(yield confirm_optiscaler (loader, (!) root, _("Continue")))
                        || !still_selected ((!) item, (!) root))
                        return;
                    dll = choices[dropdown.get_selected ()];
                    settings = yield service.prepare_settings (dll);
                    if (!still_selected ((!) item, (!) root))
                        return;
                    confirm = new Adw.AlertDialog (_("Install OptiScaler %s?").printf (Services.GameOptiScaler.RELEASE),
                        _("This installs %s alongside the selected executable. Close the launcher and game before applying. OptiScaler can trigger anti-cheat and cause bans in online games.").printf (dll + ".dll"));
                    var details = new Gtk.Label (Path.get_dirname ((!) executable) + "\n\n" + ((!) settings).summary);
                    details.set_wrap (true);
                    details.set_selectable (true);
                    confirm.set_extra_child (details);
                }
                var accepted = yield confirm_optiscaler (confirm, (!) root, removing ? _("Remove") : _("Install"));
                if (!accepted || !still_selected ((!) item, (!) root))
                    return;
                var cancellable = new Cancellable ();
                var progress = new Adw.AlertDialog (removing ? _("Removing OptiScaler…") : _("Installing OptiScaler…"), null);
                var spinner = new Gtk.Spinner ();
                spinner.start ();
                progress.set_extra_child (spinner);
                if (!removing) {
                    progress.add_response ("cancel", _("Cancel"));
                    progress.set_close_response ("cancel");
                    progress.response.connect (() => cancellable.cancel ());
                } else {
                    progress.set_can_close (false);
                }
                Window.present_dialog_for_controller (progress, (!) root);
                try {
                    if (removing)
                        yield service.remove ();
                    else
                        yield service.install ((!) executable, dll, (!) settings, cancellable);
                } finally {
                    progress.force_close ();
                }
                var done = new Adw.AlertDialog (removing ? _("OptiScaler removed") : _("OptiScaler installed"),
                    removing ? null : _("Launch the game and use Insert to open the OptiScaler overlay."));
                done.add_response ("close", _("Close"));
                done.set_close_response ("close");
                Window.present_dialog_for_controller (done, (!) root);
            } catch (Error error) {
                if (error is Gtk.DialogError.DISMISSED || error is Gtk.DialogError.CANCELLED || error is IOError.CANCELLED)
                    return;
                present_error_dialog ((!) root, new Main.ErrorDialog (_("Could Not Manage OptiScaler"), game.name, error.message));
            }
        }

        bool still_selected (GameListItem item, Gtk.Window root) {
            return bound && target.item == item && button.get_root () == root;
        }

        static async bool confirm_optiscaler (Adw.AlertDialog dialog, Gtk.Window root, string action) {
            dialog.add_response ("cancel", _("Cancel"));
            dialog.add_response ("apply", action);
            dialog.set_close_response ("cancel");
            dialog.set_default_response ("cancel");
            bool confirmed = false;
            SourceFunc resume = confirm_optiscaler.callback;
            dialog.response.connect ((response) => {
                confirmed = response == "apply";
                Idle.add ((owned) resume);
            });
            Window.present_dialog_for_controller (dialog, root);
            yield;
            return confirmed;
        }

        static SimpleAction create_action (SimpleActionGroup group, string name,
            owned ActionCallback callback) {
            var action = new SimpleAction (name, null);
            action.activate.connect ((parameter) => callback ());
            group.add_action (action);
            return action;
        }

        delegate void ActionCallback ();

        string anticheat_label (GameAntiCheatState state) {
            string status;
            switch (state) {
            case GameAntiCheatState.SUPPORTED:
                status = _("Supported");
                break;
            case GameAntiCheatState.RUNNING:
                status = _("Running");
                break;
            case GameAntiCheatState.PLANNED:
                status = _("Planned");
                break;
            case GameAntiCheatState.BROKEN:
                status = _("Broken");
                break;
            case GameAntiCheatState.DENIED:
                status = _("Denied");
                break;
            case GameAntiCheatState.LOADING:
                status = _("Loading…");
                break;
            default:
                status = _("Unknown");
                break;
            }
            return _("Anti-Cheat: %s").printf (status);
        }

        async void open_custom_executable () {
            var expected = target.item;
            if (expected == null)
                return;
            var root = button.get_root () as Gtk.Window;
            if (root == null)
                return;

            var file_dialog = new Gtk.FileDialog () {
                title = _("Select executable")
            };
            var prefix_folder = File.new_for_path (((!) expected).game.prefixdir);
            File[] initial_folders = {
                prefix_folder.get_child ("pfx").get_child ("drive_c"),
                prefix_folder
            };
            foreach (var folder in initial_folders) {
                try {
                    var info = yield folder.query_info_async (
                        FileAttribute.STANDARD_TYPE, FileQueryInfoFlags.NONE,
                        Priority.DEFAULT, null
                    );
                    if (info.get_file_type () == FileType.DIRECTORY) {
                        file_dialog.set_initial_folder (folder);
                        break;
                    }
                } catch (Error error) {
                    // Try the next folder, then fall back to the chooser's default.
                }
            }
            if (!bound || target.item != expected || button.get_root () != root)
                return;

            var filters = new ListStore (typeof (Gtk.FileFilter));
            var filter = new Gtk.FileFilter () {
                name = _("Executables (*.exe, *.msi, *.msu, *.bat)")
            };
            filter.add_pattern ("*.exe");
            filter.add_pattern ("*.msi");
            filter.add_pattern ("*.msu");
            filter.add_pattern ("*.bat");
            filters.append (filter);
            file_dialog.set_filters (filters);

            file_dialog.open.begin ((!) root, null, (object, result) => {
                try {
                    var file = file_dialog.open.end (result);
                    var path = file?.get_path ();
                    if (path != null)
                        run_custom_executable ((!) expected, (!) path, (!) root);
                } catch (Error error) {
                    warning (error.message);
                }
            });
        }

        static void run_custom_executable (GameListItem expected, string exe_path,
            Gtk.Window root) {
            var game = expected.game;
            var steam = game.launcher as Models.Launchers.Steam;
            var proton_path = steam?.resolve_effective_proton_executable (
                game.compatibility_tool
            );
            if (proton_path == null) {
                present_error_dialog (root, new Main.ErrorDialog (
                    _("Compatibility Tool Not Found"),
                    _("The compatibility tool required for %s is missing from your system. Please ensure it is correctly installed.").printf (game.name), // vala-lint=line-length
                    ""
                ));
                return;
            }

            var inner_command = "STEAM_COMPAT_DATA_PATH=%s STEAM_COMPAT_CLIENT_INSTALL_PATH=%s %s run %s".printf (
                Shell.quote (game.prefixdir), Shell.quote (game.launcher.directory),
                Shell.quote ((!) proton_path), Shell.quote (exe_path)
            );
            Utils.System.run_command.begin ("sh -c " + Shell.quote (inner_command),
                (object, result) => {
                    var command_result = Utils.System.run_command.end (result);
                    if (command_result.exit_status == 0)
                        return;
                    var diagnostic = command_result.stderr.strip ();
                    if (diagnostic == "")
                        diagnostic = command_result.stdout.strip ();
                    var details = _("Exit status: %d").printf (
                        command_result.exit_status
                    );
                    if (diagnostic != "")
                        details = "%s\n\n%s".printf (details, diagnostic);
                    present_error_dialog (root, new Main.ErrorDialog (
                        _("Custom Executable Failed"),
                        _("The custom executable for %s could not be launched.").printf (game.name),
                        details
                    ));
                });
        }

        static void present_error_dialog (Gtk.Window root, Adw.AlertDialog dialog) {
            if (root.get_root () == null)
                return;
            Window.present_dialog_for_controller (dialog, root);
        }

        void open_install_directory () {
            var item = target.item;
            if (item != null && ((!) item).has_install_directory)
                Utils.System.open_path (((!) item).game.installdir);
        }

        void open_prefix_directory () {
            var item = target.item;
            if (item != null && ((!) item).has_prefix_directory)
                Utils.System.open_path (((!) item).game.prefixdir);
        }

        void open_protontricks () {
            var steam_game = target.item?.game as Models.Games.Steam;
            if (steam_game == null || ((!) steam_game).is_non_steam)
                return;
            if (Globals.PROTONTRICKS_INSTALLED) {
                Utils.System.run_command.begin (
                    "protontricks %u --gui".printf (((!) steam_game).appid)
                );
            } else if (Globals.PROTONTRICKS_FLATPAK_INSTALLED) {
                Utils.System.run_command.begin (
                    "flatpak run com.github.Matoking.protontricks %u --gui".printf (
                        ((!) steam_game).appid
                    )
                );
            }
        }

        void open_protondb () {
            var steam_game = target.item?.game as Models.Games.Steam;
            if (steam_game != null && !((!) steam_game).is_non_steam) {
                Utils.System.open_uri (
                    "https://www.protondb.com/app/%u".printf (((!) steam_game).appid)
                );
            }
        }

        void open_anticheat () {
            var steam_game = target.item?.game as Models.Games.Steam;
            if (steam_game != null && ((!) steam_game).awacy_name != null) {
                Utils.System.open_uri (
                    "https://areweanticheatyet.com/game/%s".printf (
                        ((!) steam_game).awacy_name
                    )
                );
            }
        }

        void open_anticheat_from_popover () {
            actions_popover.popdown ();
            open_anticheat ();
        }

        void disconnect_anticheat () {
            var game = target.item?.game;
            if (awacy_status_handler != 0 && game != null) {
                ((!) game).disconnect (awacy_status_handler);
                awacy_status_handler = 0;
            }
            if (awacy_lookup_complete_handler != 0 && game != null) {
                ((!) game).disconnect (awacy_lookup_complete_handler);
                awacy_lookup_complete_handler = 0;
            }
        }

        public override void dispose () {
            unbind ();
            base.dispose ();
        }
    }
}
