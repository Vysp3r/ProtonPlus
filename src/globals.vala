namespace ProtonPlus.Globals {
    public static Settings SETTINGS;
    public static bool IS_STEAM_OS;
    public static bool HOST_IS_STEAM_OS;
    public static bool IS_FLATPAK;
    internal static bool DEV_MODE;
    public static Models.CpuCapabilities CPU_CAPABILITIES;
    public static List<string> HWCAPS;
    public static string CACHE_PATH;
    public static bool PROTONTRICKS_INSTALLED;
    public static bool PROTON_AUTOGEN_INSTALLED;
    public static bool PROTONTRICKS_FLATPAK_INSTALLED;
    public static bool FAUGUS_FLATPAK_INSTALLED;
    public static bool MANGOHUD_INSTALLED;
    public static bool MANGOHUD_FLATPAK_INSTALLED;
    public static bool GAMESCOPE_INSTALLED;
    public static bool MANGOAPP_INSTALLED;
    public static bool SCOPEBUDDY_INSTALLED;
    public static string? SCOPEBUDDY_COMMAND;
    public static bool GAMEMODE_INSTALLED;
    public static bool GAME_PERFORMANCE_INSTALLED;
    public static bool OBS_VKCAPTURE_INSTALLED;
    public static bool OBS_GAMECAPTURE_INSTALLED;
    public static bool AMD_VULKAN_SWITCHER_INSTALLED;
    public static bool OBS_VKCAPTURE_FLATPAK_INSTALLED;
    public static bool OBS_VKCAPTURE_FLATPAK_PLUGIN_INSTALLED;
    public static bool VKBASALT_INSTALLED;
    private static bool loaded = false;
    private static bool settings_loaded = false;
    private static bool system_language_saved = false;
    private static string? system_language;

    public struct LanguageItem {
        public string code;
        public string name;
        public int index;
    }

    public static LanguageItem[] LANGUAGES () {
        return new LanguageItem[] {
                   { "system", _("System"), 0 },
                   { "ar", _("Arabic"), 1 },
                   { "be", _("Belarusian"), 2 },
                   { "bs", _("Bosnian"), 3 },
                   { "cs", _("Czech"), 4 },
                   { "de", _("German"), 5 },
                   { "en", _("English"), 6 },
                   { "el", _("Greek"), 7 },
                   { "es", _("Spanish"), 8 },
                   { "fi", _("Finnish"), 9 },
                   { "fr", _("French"), 10 },
                   { "hr", _("Croatian"), 11 },
                   { "id", _("Indonesian"), 12 },
                   { "it", _("Italian"), 13 },
                   { "ja", _("Japanese"), 14 },
                   { "ka", _("Georgian"), 15 },
                   { "nl", _("Dutch"), 16 },
                   { "pl", _("Polish"), 17 },
                   { "pt", _("Portuguese (Portugal)"), 18 },
                   { "ru", _("Russian"), 19 },
                   { "sr@latin", _("Serbian (Latin)"), 20 },
                   { "sk", _("Slovak"), 26 },
                   { "sv", _("Swedish"), 21 },
                   { "uk", _("Ukrainian"), 22 },
                   { "vi", _("Vietnamese"), 23 },
                   { "zh_CN", _("Chinese"), 24 },
                   { "zh_TW", _("Chinese (Traditional)"), 25 }
        };
    }

    public static void setupLanguage () {
        if (!system_language_saved) {
            system_language = Environment.get_variable ("LANGUAGE");
            system_language_saved = true;
        }

        string current_locale = "";

        if (Globals.SETTINGS != null) {
            int saved_enum_value = Globals.SETTINGS.get_enum ("language");

            foreach (var language in LANGUAGES ()) {
                if (language.index == saved_enum_value) {
                    current_locale = language.code;
                    break;
                }
            }
        }

        var override_language = current_locale != "system" && current_locale != "";
        string? language = override_language ? current_locale : system_language;
        if (language == null)
            Environment.unset_variable ("LANGUAGE");
        else
            Environment.set_variable ("LANGUAGE", language, true);

        Intl.setlocale (LocaleCategory.ALL, "");
        var messages_locale = Intl.setlocale (LocaleCategory.MESSAGES, null);
        // GNU gettext ignores LANGUAGE in the C locale.
        if (override_language && (messages_locale == "C" || messages_locale == "POSIX" ||
            messages_locale == "C.UTF-8" || messages_locale == "C.utf8")) {
            if (Intl.setlocale (LocaleCategory.MESSAGES, "en_US.UTF-8") == null)
                Intl.setlocale (LocaleCategory.MESSAGES, "en_GB.UTF-8");
        }

        Intl.bindtextdomain (Config.APP_ID, Environment.get_variable ("LOCALE_DIR") ?? Config.LOCALE_DIR);
        Intl.bind_textdomain_codeset (Config.APP_ID, "UTF-8");
        Intl.textdomain (Config.APP_ID);
    }

    public static void load (bool prepare_cache = true) {
        if (!loaded)
            load_environment ();

        if (prepare_cache && !FileUtils.test (CACHE_PATH, FileTest.IS_DIR))
            Utils.Filesystem.create_directory (CACHE_PATH);
    }

    internal static void load_settings () {
        if (settings_loaded)
            return;
        settings_loaded = true;

        var schema_source = SettingsSchemaSource.get_default ();

        if (schema_source != null && SETTINGS == null) {
            var schema = schema_source.lookup ("com.vysp3r.ProtonPlus.State", true);

            if (schema != null && Utils.Filesystem.is_valid_schema (schema)) {
                SETTINGS = new Settings.full (schema, null, null);
            }
        }
    }

    private static void load_environment () {
        loaded = true;
        load_settings ();

        Globals.IS_FLATPAK = FileUtils.test ("/.flatpak-info", FileTest.IS_REGULAR);

        Globals.IS_STEAM_OS = Utils.System.get_distribution_name ().ascii_down () == "steamos";
        Globals.HOST_IS_STEAM_OS = Globals.IS_FLATPAK
            ? Utils.System.get_flatpak_host_os_id () == "steamos"
            : Globals.IS_STEAM_OS;

        Globals.CPU_CAPABILITIES = Utils.System.get_cpu_capabilities ();
        Globals.HWCAPS = Utils.System.get_hwcaps_for_capabilities (Globals.CPU_CAPABILITIES);

        var components = new Utils.InstalledComponents (Globals.IS_FLATPAK);
        Globals.PROTONTRICKS_INSTALLED = components.protontricks;
        Globals.PROTON_AUTOGEN_INSTALLED = components.proton_autogen;
        Globals.PROTONTRICKS_FLATPAK_INSTALLED = components.has_flatpak ("com.github.Matoking.protontricks");
        Globals.FAUGUS_FLATPAK_INSTALLED = components.has_flatpak (
            Models.Launchers.FaugusLauncher.FLATPAK_ID
        );

        Globals.MANGOHUD_INSTALLED = components.mangohud;
        Globals.MANGOHUD_FLATPAK_INSTALLED = components.has_flatpak ("org.freedesktop.Platform.VulkanLayer.MangoHud");
        Globals.GAMESCOPE_INSTALLED = components.gamescope;
        Globals.MANGOAPP_INSTALLED = components.mangoapp;
        Globals.GAMEMODE_INSTALLED = components.gamemode;
        Globals.GAME_PERFORMANCE_INSTALLED = components.game_performance;
        Globals.OBS_VKCAPTURE_INSTALLED = components.obs_vkcapture;
        Globals.OBS_GAMECAPTURE_INSTALLED = components.obs_gamecapture;
        Globals.AMD_VULKAN_SWITCHER_INSTALLED = components.amd_vulkan_switcher;
        Globals.OBS_VKCAPTURE_FLATPAK_INSTALLED = components.has_flatpak (
            "org.freedesktop.Platform.VulkanLayer.OBSVkCapture"
        );
        Globals.OBS_VKCAPTURE_FLATPAK_PLUGIN_INSTALLED = components.has_flatpak (
            "com.obsproject.Studio.Plugin.OBSVkCapture"
        );
        Globals.SCOPEBUDDY_INSTALLED = components.scopebuddy;
        Globals.SCOPEBUDDY_COMMAND = components.scopebuddy_command;
        Globals.VKBASALT_INSTALLED = components.vkbasalt;

        Globals.CACHE_PATH = Path.build_filename (Environment.get_user_cache_dir (), "ProtonPlus");
    }
}
