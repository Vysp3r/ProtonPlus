namespace ProtonPlus.Services {
    using ProtonPlus.Models;

    internal class SteamOptiScaler : GameOptiScaler {
        Games.Steam steam_game;
        Launchers.Steam launcher;
        SteamProfile profile;
        SteamRestartTarget target;
        SteamConfigurationService configuration;

        internal SteamOptiScaler (Games.Steam game) throws Error {
            base (game);
            this.steam_game = game;
            launcher = (Launchers.Steam) game.launcher;
            var target = launcher.get_steam_restart_target ();
            var configuration = SteamConfigurationService.instance;
            var profile = launcher.profile;
            if (profile == null || target == null || configuration == null)
                throw new IOError.NOT_SUPPORTED (_("OptiScaler requires a selected Steam profile."));
            this.profile = profile;
            this.target = target;
            this.configuration = configuration;
        }

        internal static bool supports_install (Games.Steam game) {
            var steam = (Launchers.Steam) game.launcher;
            if (!steam.has_explicit_compatibility_tool_mapping (game.appid))
                return !game.is_non_steam && !game.is_native;
            var tool = steam.resolve_effective_compatibility_tool (game.compatibility_tool);
            return Launchers.Steam.get_compatibility_tool_runtime_kind (tool) == CompatibilityToolRuntimeKind.PROTON;
        }

        internal static OptiScalerInstallStatus game_install_status (Games.Steam game) {
            if (!game.is_non_steam)
                return install_status (game.installdir);
            var launcher = (Launchers.Steam) game.launcher;
            var target = launcher.get_steam_restart_target ();
            var profile = launcher.profile;
            return target != null && profile != null
                ? status_for_receipt (shortcut_receipt (target, profile, game.appid))
                : OptiScalerInstallStatus.NOT_INSTALLED;
        }

        internal static bool runner_integration_conflicts (Games.Steam game, string launch_options) {
            return LaunchOptions.LaunchCommandWriter.enables_runner_optiscaler (launch_options)
                && !LaunchOptions.LaunchCommandWriter.enables_runner_optiscaler (game.launch_options ?? "")
                && game_install_status (game) != OptiScalerInstallStatus.NOT_INSTALLED;
        }

        private static string shortcut_receipt (SteamRestartTarget target, SteamProfile profile, uint appid) {
            var identity = "%s\n%s\n%u".printf (target.id, profile.steam_id, appid);
            var key = Checksum.compute_for_string (ChecksumType.SHA256, identity);
            return Path.build_filename (Environment.get_user_state_dir (), "ProtonPlus", "optiscaler-shortcuts", key + ".ini");
        }

        protected override string? standalone_receipt_path () {
            return steam_game.is_non_steam ? shortcut_receipt (target, profile, steam_game.appid) : null;
        }

        internal string? suggested_folder () {
            if (!steam_game.is_non_steam)
                return steam_game.installdir;
            var start = absolute_shortcut_path (steam_game.shortcut_start_directory);
            var exe = absolute_shortcut_path (steam_game.shortcut_executable);
            var prefix = Path.build_filename (steam_game.prefixdir, "pfx", "drive_c");
            foreach (var path in new string?[] { start, exe == null ? null : Path.get_dirname (exe), prefix }) {
                if (path != null && FileUtils.test (path, FileTest.IS_DIR))
                    return path;
            }
            return null;
        }

        private static string? absolute_shortcut_path (string raw) {
            var path = raw.strip ();
            if (path.has_prefix ("\"") || path.has_prefix ("'")) {
                try {
                    path = Shell.unquote (path);
                } catch (ShellError error) {
                    return null;
                }
            }
            return Path.is_absolute (path) ? path : null;
        }

        public override async OptiScalerSettings prepare_settings (string dll) throws Error {
            if (!supports_install (steam_game))
                throw new IOError.INVALID_ARGUMENT (_("Select a Windows game running with Proton."));
            var before = steam_game.launch_options ?? "";
            var after = new LaunchOptions.LaunchCommandWriter ().prepare_optiscaler_override (before, dll);
            return new OptiScalerSettings (before, after, after);
        }

        internal override async string read_settings (string? expected = null) throws Error {
            return read_options (expected);
        }

        public override async void write_settings (string expected, string replacement, string dll, bool installing) throws Error {
            if (installing && (!supports_install (steam_game) || new LaunchOptions.LaunchCommandWriter ()
                .prepare_optiscaler_override (expected, dll) != replacement))
                throw new IOError.INVALID_DATA (_("The OptiScaler launch options changed. Try again."));
            read_options (expected, replacement);
            publish_options (replacement);
        }

        public override string restore_settings (string current, string before, string after, string dll) throws Error {
            var writer = new LaunchOptions.LaunchCommandWriter ();
            if (writer.prepare_optiscaler_override (before, dll) != after)
                throw new IOError.INVALID_DATA (_("The OptiScaler installation record is invalid."));
            return writer.remove_optiscaler_override (current, before, after, dll);
        }

        internal override string owner () {
            return "%s:%u".printf (profile.steam_id, steam_game.appid);
        }

        string read_options (string? expected = null, string? replacement = null) throws Error {
            if (launcher.profile != profile)
                throw new IOError.BUSY (_("The selected Steam profile changed. Try again."));
            if (steam_game.is_non_steam)
                return configuration.stopped_shortcut_launch_options (target, profile.userdata_path,
                    steam_game.appid, steam_game.shortcut_executable, steam_game.shortcut_start_directory,
                    expected, replacement);
            return configuration.stopped_game_launch_options (target, profile.localconfig_path,
                steam_game.appid, expected, replacement);
        }

        void publish_options (string value) {
            steam_game.launch_options = value;
            profile.launch_options_hashtable?.set (steam_game.appid, value);
        }

    }
}
