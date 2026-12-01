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
            if (game.is_non_steam || profile == null || target == null || configuration == null)
                throw new IOError.NOT_SUPPORTED (_("OptiScaler requires an installed Steam game and a selected Steam profile."));
            this.profile = profile;
            this.target = target;
            this.configuration = configuration;
        }

        public override async OptiScalerSettings prepare_settings (string dll) throws Error {
            if (steam_game.is_native)
                throw new IOError.INVALID_ARGUMENT (_("Select a Windows game running with Proton."));
            var before = steam_game.launch_options ?? "";
            var after = new LaunchOptions.LaunchCommandWriter ().prepare_optiscaler_override (before, dll);
            return new OptiScalerSettings (before, after, after);
        }

        internal override async string read_settings (string? expected = null) throws Error {
            return read_options (expected);
        }

        public override async void write_settings (string expected, string replacement, string dll, bool installing) throws Error {
            if (installing && (steam_game.is_native || new LaunchOptions.LaunchCommandWriter ()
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
            return configuration.stopped_game_launch_options (target, profile.localconfig_path,
                steam_game.appid, expected, replacement);
        }

        void publish_options (string value) {
            steam_game.launch_options = value;
            profile.launch_options_hashtable?.set (steam_game.appid, value);
        }

    }
}
