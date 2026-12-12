namespace ProtonPlus.Services {
    public enum GamingUpdateSessionMode { UNKNOWN, DESKTOP, GAMING }
    internal enum GamingGameState { UNOBSERVED, UNKNOWN, PLAYING, IDLE }

    public class GamingUpdateSession : Object {
        public GamingUpdateSessionMode mode;
        public string id;

        public GamingUpdateSession (GamingUpdateSessionMode mode, string id = "") {
            this.mode = mode;
            this.id = id;
        }
    }

    // The host login session is shared by Decky, Flatpak and the systemd
    // user manager. The timer's own environment can belong to an older session.
    public class GamingUpdatePolicy : Object {
        private const int64 MAX_OBSERVATION_AGE_MS = 6000;
        private string directory;
        private string? apply_epoch;
        private string? apply_session;
        private GamingUpdateSessionMode apply_mode;
        private bool apply_automatic;

        public GamingUpdatePolicy (string? directory = null) {
            this.directory = directory ?? Path.build_filename (Environment.get_home_dir (), ".protonplus-decky");
        }

        internal static bool targets_native_steam (Models.Launcher launcher) {
            return launcher.tool_target_id == "steam-system" &&
                launcher.get_steam_restart_target ()?.installation_kind == Models.SteamInstallationKind.NATIVE;
        }

        public virtual async GamingUpdateSession session () {
            var uid = (uint) Posix.geteuid ();
            var user = yield Utils.System.run_command ("/usr/bin/loginctl show-user %u -p Display --value".printf (uid));
            var id = user.stdout.strip ();
            if (user.exit_status != 0 || id == "")
                return new GamingUpdateSession (GamingUpdateSessionMode.UNKNOWN);
            var result = yield Utils.System.run_command ("/usr/bin/loginctl show-session -p Desktop -p Active -p Type -p User -- " + Shell.quote (id));
            if (result.exit_status != 0)
                return new GamingUpdateSession (GamingUpdateSessionMode.UNKNOWN);
            return parse_session (id, result.stdout, uid);
        }

        internal static GamingUpdateSession parse_session (string id, string properties, uint uid) {
            var fields = properties.ascii_down ().split ("\n");
            if ("active=yes" in fields && "user=%u".printf (uid) in fields) {
                if ("desktop=gamescope" in fields || "desktop=gamescope-wayland" in fields)
                    return new GamingUpdateSession (GamingUpdateSessionMode.GAMING, id);
                if ("type=x11" in fields || "type=wayland" in fields)
                    return new GamingUpdateSession (GamingUpdateSessionMode.DESKTOP, id);
            }
            return new GamingUpdateSession (GamingUpdateSessionMode.UNKNOWN);
        }

        private bool has_owner () {
            Posix.Stat stat;
            // A malformed or temporarily unreadable marker also defers the timer.
            return Posix.lstat (Path.build_filename (directory, "automatic-v1"), out stat) == 0 ||
                Posix.errno != Posix.ENOENT;
        }

        public async ReturnCode timer_boundary () {
            if (!has_owner ())
                return ReturnCode.RUNNER_INSTALLED;
            var current = yield session ();
            if (!has_owner ())
                return ReturnCode.RUNNER_INSTALLED;
            // A live Big Picture observer owns scheduling even while game state is unknown.
            var active_observation = current.mode == GamingUpdateSessionMode.DESKTOP &&
                parse_observation (observation (true), current.id, null, get_real_time () / 1000) != GamingGameState.UNOBSERVED;
            return current.mode != GamingUpdateSessionMode.DESKTOP || active_observation
                ? ReturnCode.DECKY_SCHEDULE_OWNER : ReturnCode.RUNNER_INSTALLED;
        }

        private string[]? observation (bool automatic) {
            try {
                var filename = automatic ? "observation-v1" : "manual-observation-v1";
                return Utils.Filesystem.read_regular_text (Path.build_filename (directory, filename)).strip ().split ("\n");
            } catch (Error e) {
                return null;
            }
        }

        internal static GamingGameState parse_observation (string[]? fields, string session_id, string? epoch, int64 now_ms) {
            int64 stamp = 0;
            if (fields == null || fields.length != 4 || fields[0] != session_id ||
                fields[1] == "" || (epoch != null && fields[1] != epoch) ||
                !int64.try_parse (fields[2], out stamp) || stamp <= 0 || stamp > now_ms ||
                now_ms - stamp >= MAX_OBSERVATION_AGE_MS)
                return GamingGameState.UNOBSERVED;
            switch (fields[3]) {
            case "unknown": return GamingGameState.UNKNOWN;
            case "playing": return GamingGameState.PLAYING;
            case "idle": return GamingGameState.IDLE;
            default: return GamingGameState.UNOBSERVED;
            }
        }

        internal async ReturnCode companion_boundary (bool bind_epoch = false) {
            if (bind_epoch) {
                apply_epoch = null;
                apply_session = null;
            }
            var current = yield session ();
            var automatic = has_owner ();
            // Keep the observation source and session fixed through staging and recovery.
            if (current.mode == GamingUpdateSessionMode.UNKNOWN || (!bind_epoch &&
                (apply_epoch == null || current.id != apply_session || current.mode != apply_mode || automatic != apply_automatic)))
                return ReturnCode.GAMING_STATE_UNKNOWN;
            var fields = observation (automatic);
            switch (parse_observation (fields, current.id, apply_epoch, get_real_time () / 1000)) {
            case GamingGameState.PLAYING:
                return ReturnCode.GAMING_ACTIVE;
            case GamingGameState.IDLE:
                if (bind_epoch) {
                    apply_epoch = fields[1];
                    apply_session = current.id;
                    apply_mode = current.mode;
                    apply_automatic = automatic;
                }
                return ReturnCode.RUNNER_INSTALLED;
            default:
                return ReturnCode.GAMING_STATE_UNKNOWN;
            }
        }
    }
}
