namespace ProtonPlus.Widgets {
    [CCode (cheader_filename = "gtk/gtk.h", cname = "gtk_style_context_add_provider_for_display")]
    public static extern void add_provider_for_display (Gdk.Display display, Gtk.StyleProvider provider, uint priority);

    public enum WindowLaunchMode { SAVED, MAXIMIZED, FULLSCREEN }

    public class Application : Adw.Application {
        Preferences.PreferencesDialog? active_preferences_dialog = null;
        bool reopen_preferences_after_close = false;
        ProtonPlus.Services.Migrations.Manager? migration_manager = null;
        ProtonPlus.Services.SteamLifecycle? steam_lifecycle = null;
        ProtonPlus.Services.SteamRestartOrchestrator? steam_restart_orchestrator = null;
        bool show_introduction = false;
        bool desktop_geometry_bound = false;
        WindowLaunchMode launch_window_mode = WindowLaunchMode.SAVED;

        public Application (bool dev_mode = false) {
            Object (application_id: Config.APP_ID,
                flags: ApplicationFlags.HANDLES_COMMAND_LINE | ApplicationFlags.SEND_ENVIRONMENT |
                    (dev_mode ? ApplicationFlags.NON_UNIQUE : ApplicationFlags.FLAGS_NONE));
            Globals.DEV_MODE = dev_mode;

            ActionEntry[] action_entries = {
                { "report", this.on_report_action },
                { "preferences", this.on_preferences_action },
                { "about", this.on_about_action },
                { "donate", this.on_donate_action },
                { "reload", this.on_reload_action },
                { "introduction", this.on_introduction_action },
                { "help", this.on_help_action },
                { "on_language_change", this.on_language_change },
                { "quit", this.on_quit_action },
            };
            this.add_action_entries (action_entries, this);
            this.set_accels_for_action ("app.quit", { "<Ctrl>Q" });
            this.set_accels_for_action ("app.preferences", { "<Ctrl>comma" });
            this.set_accels_for_action ("app.help", { "F1" });
            this.set_accels_for_action ("win.search", { "<Ctrl>F" });
            this.set_accels_for_action (
                "win.show-help-overlay", { "<Ctrl>question" }
            );
            this.set_accels_for_action ("win.navigate-back", { "<Alt>Left" });
        }

        public static WindowLaunchMode get_window_launch_mode (string? steam_game_id, string? current_desktop,
            string? session_desktop, string? desktop_session) {
            uint64 game_id;
            if (!uint64.try_parse (steam_game_id ?? "", out game_id) || game_id == 0)
                return WindowLaunchMode.SAVED;
            return Utils.System.is_gamescope_session (current_desktop, session_desktop, desktop_session)
                ? WindowLaunchMode.FULLSCREEN : WindowLaunchMode.MAXIMIZED;
        }

        public override int command_line (ApplicationCommandLine invocation) {
            // A second invocation may be asking the existing desktop window to open from Steam.
            launch_window_mode = get_window_launch_mode (invocation.getenv ("SteamGameId"),
                invocation.getenv ("XDG_CURRENT_DESKTOP"), invocation.getenv ("XDG_SESSION_DESKTOP"),
                invocation.getenv ("DESKTOP_SESSION"));
            activate ();
            return 0;
        }

        public override void activate () {
            var mode = launch_window_mode;
            launch_window_mode = WindowLaunchMode.SAVED;
            base.activate ();

            var window = this.active_window as Window;
            if (window != null) {
                if (mode != WindowLaunchMode.SAVED)
                    present_steam_window (window, mode);
                window.present ();
                return;
            }

            window = new Window (((!) steam_lifecycle).restarts, (!) steam_restart_orchestrator);
            if (Globals.DEV_MODE)
                window.add_css_class ("devel");
            var preferences_action = (SimpleAction) lookup_action ("preferences");
            preferences_action.set_enabled (!window.launchers_loading);
            weak Window observed_window = window;
            window.notify["launchers-loading"].connect (() => {
                if (observed_window == null)
                    return;
                preferences_action.set_enabled (!observed_window.launchers_loading);
                if (!observed_window.launchers_loading && reopen_preferences_after_close &&
                    active_preferences_dialog == null) {
                    reopen_preferences_after_close = false;
                    on_preferences_action ();
                }
            });

            desktop_geometry_bound = mode == WindowLaunchMode.SAVED;
            if (desktop_geometry_bound) {
                Globals.SETTINGS.bind ("width", window, "default-width", SettingsBindFlags.DEFAULT);
                Globals.SETTINGS.bind ("height", window, "default-height", SettingsBindFlags.DEFAULT);
                Globals.SETTINGS.bind ("is-maximized", window, "maximized", SettingsBindFlags.DEFAULT);
                Globals.SETTINGS.bind ("is-fullscreen", window, "fullscreened", SettingsBindFlags.DEFAULT);
            } else {
                window.set_default_size (Globals.SETTINGS.get_int ("width"), Globals.SETTINGS.get_int ("height"));
                present_steam_window (window, mode);
            }

            window.present ();

            if (show_introduction) {
                show_introduction = false;
                present_introduction (window, true);
            }

            if (migration_manager != null) {
                migration_manager.post_migrate (new ProtonPlus.Services.Migrations.MigrationContext (window));
                migration_manager = null;
            }
        }

        private void present_steam_window (Window window, WindowLaunchMode mode) {
            if (desktop_geometry_bound) {
                // A Steam launch must keep its window changes out of the saved desktop geometry.
                Settings.unbind (window, "default-width");
                Settings.unbind (window, "default-height");
                Settings.unbind (window, "maximized");
                Settings.unbind (window, "fullscreened");
                desktop_geometry_bound = false;
            }

            if (mode == WindowLaunchMode.FULLSCREEN) {
                window.fullscreen ();
            } else {
                window.unfullscreen ();
                window.maximize ();
            }
        }

        public override void startup () {
            base.startup ();

            var display = Gdk.Display.get_default ();

            Gtk.IconTheme.get_for_display (display).add_resource_path ("/com/vysp3r/ProtonPlus/icons");

            var provider = Utils.ThemeManager.load_stylesheet ("style");
            add_provider_for_display (display, provider, Gtk.STYLE_PROVIDER_PRIORITY_APPLICATION);

            Globals.load ();
            Globals.setupLanguage ();
            Environment.set_application_name (Config.APP_NAME);
            ProtonPlus.Services.InstallationService.instance.configure_compatibility_process_guard (
                new ProtonPlus.Services.CompatibilityProcessGuard.for_package (Globals.IS_FLATPAK)
            );

            /* This graph belongs to the GUI process, not individual rebuilt
             * windows.  CLI execution never instantiates Application. */
            var lifecycle = new ProtonPlus.Services.SteamLifecycle ();
            steam_lifecycle = lifecycle;
            steam_restart_orchestrator = new ProtonPlus.Services.SteamRestartOrchestrator (
                lifecycle.sessions, lifecycle.restarts, null, 500, 40, 60, lifecycle.configuration
            );

            if (Globals.SETTINGS != null) {
                migration_manager = new ProtonPlus.Services.Migrations.Manager ();
                migration_manager.check_and_migrate_sync (Config.APP_VERSION);

                show_introduction = Globals.SETTINGS.get_boolean ("first-run");
                if (show_introduction)
                    Globals.SETTINGS.set_boolean ("first-run", false);

                Utils.ThemeManager.get_default ().apply_theme ();

                Globals.SETTINGS.changed["check-updates-on-boot"].connect (Utils.System.systemd_handler);
                Globals.SETTINGS.changed["background-updates"].connect (Utils.System.systemd_handler);
                Globals.SETTINGS.changed["background-updates-frequency"].connect (Utils.System.systemd_handler);
                Utils.System.systemd_handler ();
                Globals.SETTINGS.changed["proxy-mode"].connect (Utils.Web.update_proxy_settings);
                Globals.SETTINGS.changed["proxy-url"].connect (Utils.Web.update_proxy_settings);
                Utils.DownloadManager.instance.sync_speed_limit_from_settings ();
            } else {
                error ("GSettings schema not found or invalid: 'com.vysp3r.ProtonPlus.State'");
            }
        }

        public override void shutdown () {
            var window = this.active_window as Window;
            if (window != null)
                window.main_box.cancel_steam_restart ();
            if (steam_lifecycle != null)
                steam_lifecycle.stop ();
            base.shutdown ();
        }

        void on_introduction_action () {
            var window = this.active_window as Window;
            if (window == null)
                return;

            present_introduction (window);
        }

        void on_help_action () {
            on_introduction_action ();
        }

        void present_introduction (Window window, bool welcome_only = false) {
            if (welcome_only) {
                var welcome = new Introduction.Introduction ();
                welcome.help_requested.connect (on_help_action);
                window.present_controller_dialog (welcome);
                return;
            }

            var dialog = new Introduction.HelpDialog ();
            dialog.preferences_requested.connect ((page_name) => {
                on_preferences_action ();
                if (active_preferences_dialog != null)
                    active_preferences_dialog.visible_page_name = page_name;
            });
            window.present_controller_dialog (dialog);
        }

        void on_report_action () {
            Utils.System.open_uri ("https://github.com/Vysp3r/ProtonPlus/issues/new?template=bug_report.yml");
        }

        void on_preferences_action () {
            var window = this.active_window as Window;
            if (window == null || window.launchers_loading || active_preferences_dialog != null)
                return;

            var preferences_dialog = new Preferences.PreferencesDialog (window.launchers);
            active_preferences_dialog = preferences_dialog;
            preferences_dialog.closed.connect (on_preferences_dialog_closed);
            window.present_controller_dialog (preferences_dialog);
        }

        void on_preferences_dialog_closed () {
            active_preferences_dialog = null;

            var window = this.active_window as Window;
            if (reopen_preferences_after_close && window != null && !window.launchers_loading) {
                reopen_preferences_after_close = false;
                on_preferences_action ();
            }
        }

        void on_donate_action () {
            Utils.System.open_uri ("https://protonplus.vysp3r.com/#donate");
        }

        void on_reload_action () {
            var window = this.active_window as Window;
            if (window == null || window.launchers_loading)
                return;

            active_preferences_dialog?.close ();
            window.reload ();
        }

        void on_quit_action () {
            var window = this.active_window as Window;
            if (window != null)
                window.close ();
            else
                quit ();
        }

        public void on_language_change () {
            var main_window = this.active_window as Window;

            if (main_window != null) {
                main_window.reload_ui ();
                main_window.reload ();

                if (active_preferences_dialog != null) {
                    reopen_preferences_after_close = true;
                    active_preferences_dialog.close ();
                }
            }
        }

        void on_about_action () {
            var about_dialog = create_about_dialog ();
            Window.present_dialog_for_controller (about_dialog, this.active_window);
        }

        public static Adw.AboutDialog create_about_dialog () {
            const string[] devs = {
                "Vysp3r https://github.com/Vysp3r",
                "nick.exe https://github.com/nickexe",
                "windblows95 https://github.com/windblows95",
                "JanGalek https://github.com/JanGalek",
                null
            };

            const string[] thanks = {
                "GNOME Project https://www.gnome.org/",
                "ProtonUp-Qt Project https://davidotek.github.io/protonup-qt/",
                "LUG Helper Project https://github.com/starcitizen-lug/lug-helper/",
                "Font Awesome https://fontawesome.com/",
                null
            };

            var about_dialog = new Adw.AboutDialog.from_appdata (
                "/com/vysp3r/ProtonPlus/metainfo.xml", Config.APP_VERSION
            );
            about_dialog.set_application_name (Config.APP_NAME);
            about_dialog.set_application_icon (Config.APP_ID);
            about_dialog.set_version ("v" + Config.APP_VERSION);
            about_dialog.set_comments (_("A modern compatibility tools manager"));
            about_dialog.add_link ("GitHub", "https://github.com/Vysp3r/ProtonPlus");
            about_dialog.set_issue_url ("https://github.com/Vysp3r/ProtonPlus/issues/new/choose");
            about_dialog.set_copyright (get_copyright ());
            about_dialog.set_license_type (Gtk.License.GPL_3_0);
            about_dialog.set_developers (devs);
            about_dialog.set_translator_credits (_("translator-credits"));
            about_dialog.add_credit_section (_("Special thanks to"), thanks);

            return about_dialog;
        }

        private static string get_copyright () {
            var current = new DateTime.now_local ();
            if (current == null) {
                return "© 2022 Vysp3r";
            }

            var current_year = current.get_year ();

            return "© 2022-" + current_year.to_string () + " Vysp3r";
        }
    }
}
