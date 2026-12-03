namespace ProtonPlus.LaunchOptions {
    public enum LsfgVkMode {
        AUTOMATIC,
        PROFILE,
        DISABLED,
        MIXED
    }

    public class LsfgVkOptions : Object {
        public const string PROFILE_ID = "lsfg-vk-profile";
        public const string DISABLE_ID = "lsfg-vk-disable";
        public const string PROFILE = "LSFGVK_PROFILE";
        public const string DISABLE = "DISABLE_LSFGVK";

        public string? profile { get; private set; }
        public string? disable { get; private set; }
        public bool custom_environment { get; private set; }

        public LsfgVkMode mode {
            get {
                if (disable != null)
                    return LsfgVkMode.DISABLED;
                return profile != null ? LsfgVkMode.PROFILE : LsfgVkMode.AUTOMATIC;
            }
        }

        public LsfgVkOptions (string? profile, string? disable, bool custom_environment = false) {
            this.profile = profile;
            this.disable = disable;
            this.custom_environment = custom_environment;
        }

        public static LsfgVkOptions from_command (LaunchCommandParseResult parsed) {
            string? profile = null;
            string? disable = null;
            foreach (var occurrence in parsed.occurrences) {
                if (occurrence.option_id == PROFILE_ID)
                    profile = occurrence.environment_value;
                if (occurrence.option_id == DISABLE_ID)
                    disable = occurrence.environment_value;
            }
            var custom = false;
            foreach (var item in parsed.unrecognized_tokens) {
                if (item.kind != LaunchCommandUnrecognizedKind.UNKNOWN_ENVIRONMENT_ASSIGNMENT)
                    continue;
                var token = item.token.value;
                custom |= token.has_prefix ("LSFGVK_CONFIG=") || token.has_prefix ("LSFGVK_ENV=") ||
                    token.has_prefix ("LSFGVK_DLL_PATH=");
            }
            return new LsfgVkOptions (profile, disable, custom);
        }

        public static LsfgVkMode shared_mode (Gee.List<LsfgVkOptions> options) {
            var first = options[0];
            foreach (var item in options) {
                if (item.profile != first.profile || item.disable != first.disable)
                    return LsfgVkMode.MIXED;
            }
            return first.mode;
        }

        public static bool valid_profile (string name) {
            return Regex.match_simple ("""(*UCP)\S""", name) && !Regex.match_simple ("""\R""", name);
        }
    }
}
