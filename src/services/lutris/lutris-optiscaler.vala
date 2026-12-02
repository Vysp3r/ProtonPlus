namespace ProtonPlus.Services {
    internal class LutrisOptiScaler : GameOptiScaler {
        Models.Games.Lutris lutris_game;
        LutrisGameRecord record;
        LutrisConfigurationService configuration;

        internal LutrisOptiScaler (Models.Games.Lutris game, LutrisGameRecord record,
            LutrisConfigurationService configuration) {
            base (game);
            lutris_game = game;
            this.record = record;
            this.configuration = configuration;
        }

        internal override string owner () {
            return "lutris:%s:%lld:%lld:%s".printf (record.database, record.id, record.installed_at, record.config_id);
        }

        public override async OptiScalerSettings prepare_settings (string dll) throws Error {
            OptiScalerSettings? settings = null;
            yield run_files (() => {
                settings = configuration.preview_optiscaler_settings (record, dll);
            });
            return (!) settings;
        }

        internal override async string read_settings (string? expected = null) throws Error {
            string value = "";
            yield run_files (() => {
                value = configuration.read_optiscaler_settings (record);
                if (expected != null && expected != value)
                    throw new IOError.WRONG_ETAG (_("The Lutris DLL overrides changed. Review them and try again."));
            });
            return value;
        }

        public override async void write_settings (string expected, string replacement, string dll, bool installing) throws Error {
            LutrisGameRecord? updated = null;
            yield run_files (() => {
                updated = configuration.write_optiscaler_settings (record, dll, installing, expected, replacement);
            });
            if (updated != null) {
                lutris_game.refresh_optiscaler_record (record, (!) updated);
                record = (!) updated;
            }
        }

        public override string restore_settings (string current, string before, string after, string dll) throws Error {
            return LutrisConfigurationService.restore_optiscaler_settings (current, before, after, dll);
        }
    }
}
