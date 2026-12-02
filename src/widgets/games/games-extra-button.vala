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
        string? current_optiscaler_label;
        ulong awacy_status_handler = 0;
        ulong awacy_lookup_complete_handler = 0;
        bool bound = false;

        class OptiScalerManagementState {
            public Services.OptiScalerRelease? candidate;
            public string? update_status;
            public bool details_expanded;
        }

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
            actions_popover.notify["visible"].connect (() => {
                var item = target.item;
                if (bound && actions_popover.visible && item != null
                    && optiscaler_label (item) != current_optiscaler_label)
                    refresh ();
            });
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
            current_optiscaler_label = optiscaler_label ((!) item);
            var show_optiscaler = current_optiscaler_label != null;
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
                menu.append ((!) current_optiscaler_label, "game.optiscaler");
            actions_popover.set_menu_model (menu);
            button.set_sensitive (current.has_secondary_actions || show_optiscaler);
            button.set_visible (current.has_secondary_actions || show_optiscaler);
        }

        static Services.OptiScalerInstallStatus optiscaler_status (Models.Game game) {
            var steam = game as Models.Games.Steam;
            if (steam != null)
                return Services.SteamOptiScaler.game_install_status (steam);
            if (game is Models.Games.Lutris && game.has_game_directory)
                return Services.GameOptiScaler.install_status (game.installdir);
            return Services.OptiScalerInstallStatus.NOT_INSTALLED;
        }

        static string? optiscaler_label (GameListItem item) {
            var steam = item.game as Models.Games.Steam;
            var lutris = item.game as Models.Games.Lutris;
            var can_install = steam != null
                ? (item.has_install_directory || steam.is_non_steam) && Services.SteamOptiScaler.supports_install (steam)
                : lutris != null && item.has_install_directory && lutris.can_edit_compatibility_tool;
            if (steam == null && !can_install)
                return null;
            switch (optiscaler_status (item.game)) {
            case Services.OptiScalerInstallStatus.INSTALLED:
            case Services.OptiScalerInstallStatus.MANAGE_EXISTING:
                return _("Manage _OptiScaler…");
            case Services.OptiScalerInstallStatus.RECOVERY_REQUIRED:
                return _("Recover _OptiScaler Installation…");
            case Services.OptiScalerInstallStatus.UPDATE_RECOVERY_REQUIRED:
                return _("Recover _OptiScaler Update…");
            default:
                return can_install ? _("Install _OptiScaler…") : null;
            }
        }

        async void manage_optiscaler () {
            var item = target.item;
            var root = button.get_root () as Gtk.Window;
            if (item == null || root == null || optiscaler_label ((!) item) == null)
                return;
            var game = ((!) item).game;
            try {
                var lutris = game as Models.Games.Lutris;
                var steam = game as Models.Games.Steam;
                var steam_service = steam == null ? null : new Services.SteamOptiScaler (steam);
                Services.GameOptiScaler service = steam_service != null ? steam_service : ((!) lutris).optiscaler_service ();
                var steam_target = steam?.launcher.get_steam_restart_target ();
                var window = root as Window;
                var restart = window?.restart_orchestrator;
                var status = optiscaler_status (game);
                var removing = status != Services.OptiScalerInstallStatus.NOT_INSTALLED;
                var recovering_update = status == Services.OptiScalerInstallStatus.UPDATE_RECOVERY_REQUIRED;
                var can_manage = status == Services.OptiScalerInstallStatus.INSTALLED ||
                    status == Services.OptiScalerInstallStatus.MANAGE_EXISTING;
                var management = new OptiScalerManagementState ();
                Services.OptiScalerInstallation? installation = null;
                Services.OptiScalerRelease? update = null;
                string? executable = null;
                var dll = "dxgi";
                Services.OptiScalerSettings? settings = null;
                var heading = _("Remove OptiScaler?");
                var body = _("ProtonPlus keeps files that have been modified, including your settings.");
                if (removing && steam != null && !Services.SteamOptiScaler.supports_install (steam))
                    body = _("OptiScaler is inactive. A Proton runtime is required to load it.") + "\n\n" + body;
                if (recovering_update) {
                    heading = _("Recover the OptiScaler update?");
                    body = _("ProtonPlus will recover the interrupted update.");
                }
                if (!removing) {
                    if (lutris != null && !(yield wait_for_lutris_to_close (lutris, (!) item, (!) root)))
                        return;
                    var filter = new Gtk.FileFilter () { name = _("Windows executables") };
                    filter.add_suffix ("exe");
                    var filters = new ListStore (typeof (Gtk.FileFilter));
                    filters.append (filter);
                    var picker = new Gtk.FileDialog () { title = _("Select the game executable"), filters = filters };
                    var folder = steam_service == null ? game.installdir : steam_service.suggested_folder ();
                    if (folder != null && folder != "")
                        picker.set_initial_folder (File.new_for_path (folder));
                    var configured = lutris?.configured_executable;
                    string? suggested = null;
                    yield Services.GameOptiScaler.run_files (() => {
                        if (configured != null && Path.is_absolute (configured)
                            && Services.GameOptiScaler.is_supported_executable (configured))
                            suggested = Services.GameOptiScaler.unreal_shipping_executable (configured) ?? configured;
                        else if (folder != null)
                            suggested = Services.GameOptiScaler.suggest_game_executable (folder);
                    });
                    if (!still_selected ((!) item, (!) root))
                        return;
                    if (suggested != null)
                        picker.set_initial_file (File.new_for_path (suggested));
                    var file = yield picker.open ((!) root, null);
                    executable = file.get_path ();
                    if (executable == null || !still_selected ((!) item, (!) root))
                        return;
                    string? shipping = null;
                    yield Services.GameOptiScaler.run_files (() => {
                        if (!Services.GameOptiScaler.is_supported_executable ((!) executable))
                            throw new IOError.INVALID_FILENAME (_("Choose the game's 64-bit Windows executable."));
                        shipping = Services.GameOptiScaler.unreal_shipping_executable ((!) executable);
                    });
                    if (!still_selected ((!) item, (!) root))
                        return;
                    if (shipping != null) {
                        var use_game_executable = new Adw.AlertDialog (_("Use the game executable?"),
                            _("The selected executable launches the Unreal game below. Install OptiScaler beside that game executable."));
                        var destination = new Gtk.Label (shipping);
                        destination.set_wrap (true);
                        destination.set_selectable (true);
                        use_game_executable.set_extra_child (destination);
                        if (!(yield confirm_optiscaler (use_game_executable, (!) root, _("Use Game Executable")))
                            || !still_selected ((!) item, (!) root))
                            return;
                        executable = shipping;
                    }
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
                    heading = _("Install OptiScaler %s?").printf (Services.GameOptiScaler.RELEASE);
                    body = _("This installs %s alongside the selected executable. OptiScaler can trigger anti-cheat and cause bans in online games.").printf (dll + ".dll");
                }
                bool close_steam;
                string progress_heading;
                while (true) {
                    if (can_manage) {
                        var current = yield service.read_installation ();
                        if (!still_selected ((!) item, (!) root))
                            return;
                        if (installation != null && installation.receipt_snapshot != current.receipt_snapshot)
                            management = new OptiScalerManagementState ();
                        installation = current;
                        var runtime = steam == null ? _("Wine runner selected")
                            : Services.SteamOptiScaler.supports_install (steam) ? _("Proton selected")
                            : _("Inactive. A Proton runtime is required to load OptiScaler.");
                        var action = yield show_optiscaler_installation ((!) item, (!) root, current, runtime,
                            management);
                        if ((action != "remove" && action != "update") || !still_selected ((!) item, (!) root))
                            return;
                        update = action == "update" ? management.candidate : null;
                    }
                    if (lutris != null && !(yield wait_for_lutris_to_close (lutris, (!) item, (!) root))) {
                        if (can_manage && still_selected ((!) item, (!) root))
                            continue;
                        return;
                    }
                    close_steam = steam_target != null && restart != null && (yield restart.requires_shutdown (steam_target));
                    if (!still_selected ((!) item, (!) root))
                        return;
                    var operation_heading = heading;
                    var operation_body = body;
                    var apply = removing ? _("Remove") : _("Install");
                    var close_and_apply = removing ? _("Close Steam and Remove") : _("Close Steam and Install");
                    progress_heading = removing ? _("Removing OptiScaler…") : _("Installing OptiScaler…");
                    if (recovering_update) {
                        apply = _("Recover");
                        close_and_apply = _("Close Steam and Recover");
                        progress_heading = _("Recovering OptiScaler…");
                    } else if (update != null) {
                        operation_heading = _("Update OptiScaler to %s?").printf (update.tag);
                        operation_body = _("ProtonPlus will keep your OptiScaler settings and DLL override.");
                        apply = _("Update");
                        close_and_apply = _("Close Steam and Update");
                        progress_heading = _("Updating OptiScaler…");
                    }
                    if (close_steam)
                        operation_body += "\n\n" + _("ProtonPlus will close Steam before continuing. Save your progress and close any running games first.");
                    var confirm = new Adw.AlertDialog (operation_heading, operation_body) { prefer_wide_layout = true };
                    if (!removing) {
                        var details = new Adw.PreferencesGroup ();
                        details.add (optiscaler_preview_row (_("Install Location"), Path.get_dirname ((!) executable),
                            _("Copy Install Location")));
                        var settings_title = steam != null ? _("Steam Launch Options") : _("Lutris DLL Override");
                        var copy_settings = steam != null ? _("Copy Steam Launch Options") : _("Copy Lutris DLL Override");
                        details.add (optiscaler_preview_row (settings_title, ((!) settings).summary, copy_settings));
                        confirm.set_extra_child (details);
                    }
                    var appearance = Adw.ResponseAppearance.DEFAULT;
                    if (!removing)
                        appearance = Adw.ResponseAppearance.SUGGESTED;
                    else if (update == null && !recovering_update)
                        appearance = Adw.ResponseAppearance.DESTRUCTIVE;
                    var accepted = yield confirm_optiscaler (confirm, (!) root, close_steam ? close_and_apply : apply, appearance);
                    if (!still_selected ((!) item, (!) root))
                        return;
                    if (accepted && !close_steam && steam_target != null && restart != null) {
                        var steam_opened = yield restart.requires_shutdown (steam_target);
                        if (!still_selected ((!) item, (!) root))
                            return;
                        if (steam_opened) {
                            var opened = new Adw.AlertDialog (_("Close Steam?"),
                                _("Steam opened while you were reviewing the operation. Save your progress and close any running games first."));
                            accepted = yield confirm_optiscaler (opened, (!) root, close_and_apply, appearance);
                            close_steam = accepted;
                        }
                    }
                    if (accepted && lutris != null)
                        accepted = yield wait_for_lutris_to_close (lutris, (!) item, (!) root);
                    if (!still_selected ((!) item, (!) root))
                        return;
                    if (accepted)
                        break;
                    if (!can_manage)
                        return;
                }
                var cancellable = new Cancellable ();
                var progress = new Adw.AlertDialog (progress_heading, null);
                var spinner = new Gtk.Spinner ();
                spinner.start ();
                progress.set_extra_child (spinner);
                if (!removing || close_steam || update != null) {
                    progress.add_response ("cancel", _("Cancel"));
                    progress.set_close_response ("cancel");
                    progress.response.connect (() => cancellable.cancel ());
                } else {
                    progress.set_can_close (false);
                }
                Window.present_dialog_for_controller (progress, (!) root);
                Models.SteamRestartOperationResult? shutdown = null;
                try {
                    if (close_steam) {
                        progress.heading = _("Waiting for Steam to close…");
                        shutdown = yield ((!) restart).close_target ((!) steam_target, cancellable);
                    }
                    if (shutdown == null || shutdown.steam_confirmed_stopped) {
                        if (!still_selected ((!) item, (!) root))
                            return;
                        cancellable.set_error_if_cancelled ();
                        progress.heading = progress_heading;
                        if (update != null) {
                            yield service.update ((!) installation, update, cancellable);
                        } else if (removing) {
                            if (close_steam)
                                progress.set_response_enabled ("cancel", false);
                            progress.set_can_close (false);
                            yield service.remove (installation?.receipt_snapshot, recovering_update);
                        } else {
                            yield service.install ((!) executable, dll, (!) settings, cancellable);
                        }
                    }
                } finally {
                    progress.force_close ();
                }
                if (shutdown != null && !shutdown.steam_confirmed_stopped) {
                    if (shutdown.reason != Models.SteamRestartFailureReason.CANCELLED && still_selected ((!) item, (!) root))
                        present_steam_close_failure ((!) root, shutdown.reason);
                    return;
                }
                if (!still_selected ((!) item, (!) root))
                    return;
                var done_heading = removing ? _("OptiScaler removed") : _("OptiScaler installed");
                if (recovering_update)
                    done_heading = _("OptiScaler update recovered");
                else if (update != null)
                    done_heading = _("OptiScaler updated to %s").printf (update.tag);
                var done = new Adw.AlertDialog (done_heading,
                    removing ? null : _("Launch the game and use Insert to open the OptiScaler overlay."));
                done.add_response ("close", _("Close"));
                done.set_close_response ("close");
                Window.present_dialog_for_controller (done, (!) root);
            } catch (Error error) {
                if (error is Gtk.DialogError.DISMISSED || error is Gtk.DialogError.CANCELLED || error is IOError.CANCELLED)
                    return;
                if (still_selected ((!) item, (!) root))
                    present_error_dialog ((!) root, new Main.ErrorDialog (_("Could Not Manage OptiScaler"), game.name, error.message));
            } finally {
                if (still_selected ((!) item, (!) root))
                    refresh ();
            }
        }

        async string show_optiscaler_installation (GameListItem item, Gtk.Window root,
            Services.OptiScalerInstallation installation, string runtime,
            OptiScalerManagementState management) {
            var version = installation.release == null ? _("Unknown version")
                : _("Installed version %s").printf ((!) installation.release);
            var dialog = new Adw.AlertDialog (_("Manage OptiScaler"), item.game.name + "\n" + version + "\n" + runtime);
            var content = new Gtk.Box (Gtk.Orientation.VERTICAL, 8);
            var group = new Adw.PreferencesGroup ();
            var details = new Adw.ExpanderRow () { title = _("Installation Details"), expanded = management.details_expanded };
            var path = optiscaler_detail (_("DLL Path"),
                Path.build_filename (installation.directory, installation.dll + ".dll"));
            var folder = new Gtk.Button.from_icon_name ("folder-open-symbolic");
            folder.valign = Gtk.Align.CENTER;
            folder.add_css_class ("flat");
            folder.set_tooltip_text (_("Open DLL Folder"));
            folder.update_property (Gtk.AccessibleProperty.LABEL, _("Open DLL Folder"), -1);
            folder.clicked.connect (() => {
                if (still_selected (item, root))
                    Utils.System.open_path (installation.directory);
            });
            path.add_suffix (folder);
            details.add_row (path);
            details.add_row (optiscaler_detail (_("Recorded DLL Override"), installation.dll + "=n,b"));

            bool update_requested = false;
            var cancellable = new Cancellable ();
            if (installation.can_update && installation.release != null) {
                var check = new Gtk.Button.with_mnemonic (management.candidate == null ? _("_Check for Updates") : _("_Update…"));
                check.valign = Gtk.Align.CENTER;
                check.add_css_class ("suggested-action");
                if (management.candidate != null)
                    check.update_property (Gtk.AccessibleProperty.LABEL, _("Update OptiScaler"), -1);
                var updates = new Adw.ActionRow () {
                    title = _("Updates"),
                    subtitle = management.update_status ?? "",
                    use_markup = false,
                    activatable_widget = check
                };
                updates.add_suffix (check);
                group.add (updates);
                weak Adw.AlertDialog active_dialog = dialog;
                weak Gtk.Button active_check = check;
                weak Adw.ActionRow active_updates = updates;
                check.clicked.connect (() => {
                    if (management.candidate != null) {
                        if (active_dialog != null && still_selected (item, root)) {
                            update_requested = true;
                            active_dialog.close ();
                        }
                        return;
                    }
                    active_check.set_sensitive (false);
                    active_updates.subtitle = _("Checking…");
                    lookup_optiscaler_update.begin ((!) installation.release, cancellable, (obj, res) => {
                        try {
                            var latest = lookup_optiscaler_update.end (res);
                            if (cancellable.is_cancelled () || active_dialog == null || !still_selected (item, root))
                                return;
                            management.candidate = latest;
                            if (latest == null) {
                                management.update_status = _("Up to date");
                            } else {
                                management.update_status = _("Version %s available").printf (latest.tag);
                                active_check.set_label (_("_Update…"));
                                active_check.update_property (
                                    Gtk.AccessibleProperty.LABEL, _("Update OptiScaler"), -1);
                            }
                            active_updates.subtitle = management.update_status;
                            active_check.set_sensitive (true);
                        } catch (Error error) {
                            if (!cancellable.is_cancelled () && active_dialog != null && still_selected (item, root)) {
                                management.update_status = error.message;
                                active_updates.subtitle = management.update_status;
                                active_check.set_sensitive (true);
                            }
                        }
                    });
                });
            }
            group.add (details);
            content.append (group);

            var troubleshooting = new Gtk.LinkButton.with_label (
                "https://github.com/optiscaler/OptiScaler/wiki/Known-Issues#initial-checks", _("Troubleshooting"));
            troubleshooting.halign = Gtk.Align.CENTER;
            content.append (troubleshooting);

            dialog.set_extra_child (content);
            dialog.add_response ("close", _("Close"));
            dialog.add_response ("remove", _("Remove…"));
            dialog.set_close_response ("close");
            dialog.set_default_response ("close");
            dialog.closed.connect (() => cancellable.cancel ());
            var action = yield choose_optiscaler_action (dialog, root);
            cancellable.cancel ();
            management.details_expanded = details.expanded;
            return update_requested ? "update" : action;
        }

        protected virtual async Services.OptiScalerRelease? lookup_optiscaler_update (string installed,
            Cancellable cancellable) throws Error {
            return yield Services.OptiScalerRelease.check (installed, cancellable);
        }

        static Adw.ActionRow optiscaler_detail (string title, string subtitle) {
            return new Adw.ActionRow () {
                use_markup = false,
                title = title,
                subtitle = subtitle,
                subtitle_selectable = true
            };
        }

        static Adw.ActionRow optiscaler_preview_row (string title, string value, string copy_label) {
            var row = new Adw.ActionRow () {
                use_markup = true,
                title = Markup.escape_text (title),
                subtitle = "<tt>" + Markup.escape_text (value) + "</tt>",
                subtitle_selectable = true
            };
            var copy = new Gtk.Button.from_icon_name ("edit-copy-symbolic");
            copy.valign = Gtk.Align.CENTER;
            copy.add_css_class ("flat");
            copy.set_tooltip_text (copy_label);
            copy.update_property (Gtk.AccessibleProperty.LABEL, copy_label, -1);
            weak Gtk.Button copy_button = copy;
            copy.clicked.connect (() => copy_button.get_clipboard ().set_text (value));
            row.add_suffix (copy);
            return row;
        }

        static void present_steam_close_failure (Gtk.Window root, Models.SteamRestartFailureReason reason) {
            var message = _("Close Steam manually or try again.");
            switch (reason) {
            case Models.SteamRestartFailureReason.ALREADY_IN_PROGRESS:
                message = _("Wait for the current Steam operation to finish, then try again.");
                break;
            case Models.SteamRestartFailureReason.GAME_OR_COMPATIBILITY_PROCESS:
                message = _("Close running games and compatibility tools, then try again.");
                break;
            case Models.SteamRestartFailureReason.STEAMOS_CONFIGURATION_REQUIRES_DESKTOP_MODE:
                message = _("Switch to Desktop Mode to manage OptiScaler.");
                break;
            case Models.SteamRestartFailureReason.STEAM_STARTING:
            case Models.SteamRestartFailureReason.STEAM_UPDATING:
                message = _("Wait for Steam to finish starting or updating, then try again.");
                break;
            default:
                break;
            }
            var dialog = new Adw.AlertDialog (_("Steam couldn’t close"), message);
            dialog.add_response ("close", _("Close"));
            dialog.set_close_response ("close");
            Window.present_dialog_for_controller (dialog, root);
        }

        bool still_selected (GameListItem item, Gtk.Window root) {
            return bound && target.item == item && button.get_root () == root;
        }

        async bool wait_for_lutris_to_close (Models.Games.Lutris lutris, GameListItem item,
            Gtk.Window root) throws Error {
            while (true) {
                var closed = yield lutris.is_launcher_closed ();
                if (!still_selected (item, root))
                    return false;
                if (closed)
                    return true;
                var dialog = new Adw.AlertDialog (_("Close Lutris to continue"),
                    _("Close the selected Lutris installation and the game, then try again."));
                if (!(yield confirm_optiscaler (dialog, root, _("Retry"), Adw.ResponseAppearance.SUGGESTED))
                    || !still_selected (item, root))
                    return false;
            }
        }

        static async bool confirm_optiscaler (Adw.AlertDialog dialog, Gtk.Window root, string action,
            Adw.ResponseAppearance appearance = Adw.ResponseAppearance.DEFAULT) {
            dialog.add_response ("cancel", _("Cancel"));
            dialog.add_response ("apply", action);
            dialog.set_response_appearance ("apply", appearance);
            dialog.set_close_response ("cancel");
            dialog.set_default_response ("cancel");
            return (yield choose_optiscaler_action (dialog, root)) == "apply";
        }

        static async string choose_optiscaler_action (Adw.AlertDialog dialog, Gtk.Window root) {
            string chosen = "";
            SourceFunc resume = choose_optiscaler_action.callback;
            dialog.response.connect ((response) => {
                chosen = response;
                Idle.add ((owned) resume);
            });
            Window.present_dialog_for_controller (dialog, root);
            yield;
            return chosen;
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
