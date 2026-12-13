namespace ProtonPlus.Models {
    using ProtonPlus.Models.Providers;
    public class Launcher : Object {
        public string family_id { get; private set; }
        public string instance_id { get; private set; }
        // Launcher IDs identify the UI selection. Tool target IDs identify the
        // physical storage location and may intentionally be shared.
        public string tool_target_family_id { get; private set; }
        public string tool_target_id { get; private set; }
        internal Services.LutrisConfigurationService[] lutris_libraries = {};
        internal Gee.Map<string, SteamRestartTarget> shared_steam_targets =
            new Gee.HashMap<string, SteamRestartTarget> ();
        internal Gee.Set<string> shared_tool_roots = new Gee.HashSet<string> ();
        public string title;
        public string icon_path;
        public string directory;
        public bool installed;
        public bool has_library_support;
        internal virtual bool prepare_tool_directories_on_startup { get { return true; } }
        public virtual bool load_library_on_startup { get { return true; } }
        public virtual bool supports_bulk_game_edit { get { return true; } }
        public virtual string? game_library_error { get { return null; } }
        public virtual string? game_library_warning { get { return null; } }
        public bool game_library_loading { get; protected set; }
        public bool game_library_available { get; protected set; default = false; }
        public List<Game> games;
        public Gee.LinkedList<CompatibilityTool> compatibility_tools;

        public Group[] groups;

        public InstallationTypes installation_type;


        public enum InstallationTypes {
            SYSTEM,
            FLATPAK,
            SNAP
        }

        public Launcher (
            string title,
            InstallationTypes installation_type,
            string icon_path,
            string[] directories,
            string family_id = "unknown",
            string[]? detection_markers = null,
            string? tool_target_directory = null,
            string? tool_target_family_id = null,
            string? tool_target_id = null
        ) {
            this.family_id = family_id;
            this.instance_id = "%s-%s".printf (family_id, get_installation_type_id (installation_type));
            this.tool_target_family_id = tool_target_family_id ?? family_id;
            this.tool_target_id = tool_target_id ?? this.instance_id;
            this.title = title;
            this.installation_type = installation_type;
            this.icon_path = icon_path;
            this.directory = "";

            var installed = false;
            if (detection_markers != null) {
                foreach (var marker in detection_markers) {
                    if (!FileUtils.test (marker, FileTest.EXISTS))
                        continue;
                    installed = true;
                    break;
                }
            } else {
                foreach (var current_path in directories) {
                    if (!FileUtils.test (current_path, FileTest.IS_DIR))
                        continue;

                    var steam_installation_valid = !(this is Launchers.Steam)
                                                   || (FileUtils.test (Path.build_filename (current_path, "steamclient.dll"), FileTest.IS_REGULAR)
                                                       && FileUtils.test (Path.build_filename (current_path, "steamclient64.dll"), FileTest.IS_REGULAR));
                    if (!steam_installation_valid)
                        continue;

                    this.directory = current_path;
                    installed = true;
                    break;
                }
            }

            if (tool_target_directory != null)
                this.directory = tool_target_directory;

            compatibility_tools = new Gee.LinkedList<CompatibilityTool> ();
            games = new List<Game> ();
            groups = {};

            this.installed = installed;
        }

        internal string? flatpak_application_id () {
            switch (family_id) {
            case Launchers.Steam.FAMILY_ID:
                return "com.valvesoftware.Steam";
            case Launchers.FaugusLauncher.FAMILY_ID:
                return Launchers.FaugusLauncher.FLATPAK_ID;
            case Launchers.Lutris.FAMILY_ID:
                return "net.lutris.Lutris";
            case Launchers.HeroicGamesLauncher.FAMILY_ID:
                return Launchers.HeroicGamesLauncher.FLATPAK_ID;
            case Launchers.Bottles.FAMILY_ID:
                return "com.usebottles.bottles";
            case Launchers.WineZGUI.FAMILY_ID:
                return "io.github.fastrizwaan.WineZGUI";
            default:
                return null;
            }
        }

        public string get_installation_type_title () {
            switch (installation_type) {
            case InstallationTypes.SYSTEM:
                return "System";
            case InstallationTypes.FLATPAK:
                return "Flatpak";
            case InstallationTypes.SNAP:
                return "Snap";
            default:
                return "Invalid type";
            }
        }

        private static string get_installation_type_id (InstallationTypes installation_type) {
            switch (installation_type) {
            case InstallationTypes.SYSTEM:
                return "system";
            case InstallationTypes.FLATPAK:
                return "flatpak";
            case InstallationTypes.SNAP:
                return "snap";
            default:
                return "unknown";
            }
        }

        public virtual async bool load_game_library () {
            return true;
        }

        /*
         * A launcher UI identity is not necessarily a Steam installation
         * identity.  Consumers that need to observe a Steam session use this
         * narrow, read-only capability instead of inspecting launcher types.
         */
        public virtual SteamRestartTarget? get_steam_restart_target () {
            return null;
        }

        internal static Launcher[] detect_candidates () {
            var native_steam = new Launchers.Steam (InstallationTypes.SYSTEM);

            return {
                native_steam,
                new Launchers.Steam (InstallationTypes.FLATPAK),
                new Launchers.Steam (InstallationTypes.SNAP),
                new Launchers.ProtonAutogen (native_steam),
                new Launchers.FaugusLauncher (InstallationTypes.SYSTEM),
                new Launchers.FaugusLauncher (InstallationTypes.FLATPAK),
                new Launchers.Lutris (InstallationTypes.SYSTEM),
                new Launchers.Lutris (InstallationTypes.FLATPAK),
                new Launchers.Bottles (InstallationTypes.SYSTEM),
                new Launchers.Bottles (InstallationTypes.FLATPAK),
                new Launchers.HeroicGamesLauncher (InstallationTypes.SYSTEM),
                new Launchers.HeroicGamesLauncher (InstallationTypes.FLATPAK),
                new Launchers.WineZGUI (InstallationTypes.SYSTEM),
                new Launchers.WineZGUI (InstallationTypes.FLATPAK)
            };
        }

        internal static async Launcher[] detect_candidates_async () {
            Launcher[] candidates = {};
            SourceFunc resume = detect_candidates_async.callback;
            new Thread<void> ("launcher-detection", () => {
                candidates = detect_candidates ();
                Idle.add ((owned) resume);
            });
            yield;
            return candidates;
        }

        internal static async Gee.LinkedList<Launcher> detect_installed () {
            var launchers = new Gee.LinkedList<Launcher> ();
            foreach (var launcher in yield detect_candidates_async ()) {
                if (launcher.installed)
                    launchers.add (launcher);
            }
            return launchers;
        }

        public static async bool get_all (bool read_only, out Gee.LinkedList<Launcher> launchers) {
            launchers = yield detect_installed ();
            if (launchers.is_empty)
                return true;

            var definitions = new ProviderRegistry ();
            if (read_only)
                return yield initialize_launcher_groups (launchers, definitions, true);
            return yield initialize_launcher_session (launchers, definitions, true);
        }

        public static async bool initialize_launchers (Gee.LinkedList<Launcher> launchers, ProviderRegistry definitions) {
            return yield initialize_launcher_session (launchers, definitions, false);
        }

        private static async bool initialize_launcher_session (Gee.LinkedList<Launcher> launchers,
            ProviderRegistry definitions, bool managed_storage) {
            if (!yield initialize_launcher_groups (launchers, definitions, managed_storage, managed_storage))
                return false;

            foreach (var launcher in launchers) {
                if (!managed_storage && launcher.prepare_tool_directories_on_startup) {
                    foreach (var group in launcher.groups) {
                        if (!yield launcher.ensure_group_directory (group.directory)) {
                            warning (
                                "Could not prepare group directory for launcher '%s': %s",
                                launcher.instance_id,
                                launcher.directory + group.directory
                            );
                        }
                    }
                }

                if (launcher.installed && launcher.load_library_on_startup) {
                    /* Game/profile data is optional launcher state.  A broken
                     * library must not discard otherwise usable tool groups or
                     * prevent later launchers from being initialized. */
                    yield launcher.load_profile_library ();
                }
            }
            return true;
        }

        internal static async bool initialize_launcher_groups (
            Gee.LinkedList<Launcher> launchers, ProviderRegistry definitions, bool managed_storage = false,
            bool recover_storage = false
        ) {
            foreach (var launcher in launchers) {
                var categories = get_categories_for_launcher (launcher);
                if (categories == null)
                    return false;

                var launcher_groups = new Gee.ArrayList<Group> ();

                foreach (var category in categories) {
                    var group_title = get_group_title (category);
                    var group_description = get_group_description (category);
                    var group_directory = get_group_directory (launcher, category);

                    if (group_directory == null)
                        return false;

                    var app_group = new Group (
                                               group_title,
                                               Utils.safe_translate (group_description),
                                               group_directory,
                                               launcher,
                                               get_group_id (category)
                    );
                    app_group.tools = new Gee.LinkedList<Tool> ();

                    foreach (var definition in definitions.get (category)) {
                        if (!launcher.supports_provider_definition (definition))
                            continue;
                        var tool = ProviderCatalog.create_tool (definition, app_group);
                        if (tool != null) {
                            app_group.tools.add (tool);
                        }
                    }

                    if (launcher is Launchers.Steam && category == Category.PROTON) {
                        app_group.tools.add (new Tools.TinkerGame (app_group));
                        app_group.tools.add (new Tools.SteamTinkerLaunch (app_group));
                    }

                    launcher_groups.add (app_group);
                }

                launcher.groups = launcher_groups.to_array ();
            }

            SourceFunc resume = initialize_launcher_groups.callback;
            new Thread<void> ("launcher-tool-storage", () => {
                bind_shared_tool_storage (launchers);
                Idle.add ((owned) resume);
            });
            yield;
            if (managed_storage)
                yield initialize_tool_storage (launchers, Services.ToolStorage.instance, recover_storage);
            return true;
        }

        public static async Gee.List<Services.ToolCollection> initialize_tool_storage (Gee.Iterable<Launcher> launchers,
            Services.ToolStorage storage, bool recover) {
            Gee.List<Services.ToolCollection>? collections = null;
            SourceFunc resume = initialize_tool_storage.callback;
            new Thread<void> ("tool-collections", () => {
                collections = Services.ToolStorage.bind (launchers, storage);
                Idle.add ((owned) resume);
            });
            yield;
            if (recover)
                yield storage.recover_interrupted ((!) collections);
            return (!) collections;
        }

        internal static string physical_tool_path (string path) {
            return Posix.realpath (path) ?? Filename.canonicalize (path);
        }

        private static void bind_shared_tool_storage (Gee.LinkedList<Launcher> launchers) {
            Services.LutrisConfigurationService[] libraries = {};
            foreach (var launcher in launchers) {
                var lutris = launcher as Launchers.Lutris;
                if (lutris != null)
                    libraries += lutris.configuration;
            }
            if (libraries.length == 0)
                return;

            foreach (var launcher in launchers) {
                launcher.lutris_libraries = libraries;
                foreach (var other in launchers) {
                    if (launcher.tool_target_id == other.tool_target_id)
                        continue;
                    var steam = other.get_steam_restart_target ();
                    foreach (var group in other.groups) {
                        foreach (var directory in other.get_managed_tool_directories (group)) {
                            var root = Services.InstallationService.operation_target (directory);
                            if (steam != null)
                                launcher.shared_steam_targets.set (root, steam);
                            if (launcher is Launchers.Lutris || other is Launchers.Lutris)
                                launcher.shared_tool_roots.add (root);
                        }
                    }
                }
            }
        }

        internal bool shares_tool_root (string physical_root) {
            foreach (var root in shared_tool_roots)
                if (physical_tool_path (root) == physical_root)
                    return true;
            return false;
        }

        internal SteamRestartTarget? shared_steam_target (string physical_root) {
            foreach (var entry in shared_steam_targets.entries)
                if (physical_tool_path (entry.key) == physical_root)
                    return entry.value;
            return null;
        }

        private static Category[]? get_categories_for_launcher (Launcher launcher) {
            if (launcher is Launchers.Steam || launcher is Launchers.FaugusLauncher || launcher is Launchers.ProtonAutogen)
                return { Category.PROTON };

            if (launcher is Launchers.Lutris)
                return { Category.PROTON, Category.WINE, Category.DXVK, Category.VKD3D };

            if (launcher is Launchers.HeroicGamesLauncher)
                return { Category.PROTON, Category.WINE };

            if (launcher is Launchers.Bottles)
                return { Category.PROTON, Category.WINE, Category.DXVK };

            if (launcher is Launchers.WineZGUI)
                return { Category.WINE };

            return null;
        }

        private static string get_group_title (Category category) {
            switch (category) {
            case Category.DXVK:
                return "DXVK";
            case Category.VKD3D:
                return "VKD3D";
            case Category.PROTON:
                return "Proton";
            case Category.WINE:
                return "Wine";
            }

            return "";
        }

        private static string get_group_id (Category category) {
            switch (category) {
            case Category.DXVK:
                return "dxvk";
            case Category.VKD3D:
                return "vkd3d";
            case Category.PROTON:
                return "proton";
            case Category.WINE:
                return "wine";
            }

            return "unknown";
        }

        private static string get_group_description (Category category) {
            switch (category) {
            case Category.DXVK:
                return N_ ("Vulkan-based implementation of Direct3D 8, 9, 10 and 11 for Linux/Wine.");
            case Category.VKD3D:
                return N_ ("Variant of Wine's VKD3D which aims to implement the full Direct3D 12 API on top of Vulkan.");
            case Category.PROTON:
                return N_ ("Compatibility tools by Valve for running Windows software on Linux.");
            case Category.WINE:
                return N_ ("Compatibility tools for running Windows software on Linux.");
            }

            return "";
        }

        private static string? get_group_directory (Launcher launcher, Category category) {
            if ((launcher is Launchers.Steam || launcher is Launchers.FaugusLauncher || launcher is Launchers.ProtonAutogen)
                && category == Category.PROTON)
                return "/compatibilitytools.d";

            if (launcher is Launchers.Lutris) {
                switch (category) {
                case Category.PROTON:
                case Category.WINE:
                    return "/runners/wine";
                case Category.DXVK:
                    return "/runtime/dxvk";
                case Category.VKD3D:
                    return "/runtime/vkd3d";
                }
            }

            if (launcher is Launchers.HeroicGamesLauncher) {
                switch (category) {
                case Category.PROTON:
                    return "/tools/proton";
                case Category.WINE:
                    return "/tools/wine";
                default:
                    return null;
                }
            }

            if (launcher is Launchers.Bottles) {
                switch (category) {
                case Category.PROTON:
                case Category.WINE:
                    return "/runners";
                case Category.DXVK:
                    return "/dxvk";
                default:
                    return null;
                }
            }

            if (launcher is Launchers.WineZGUI && category == Category.WINE)
                return "/Runners";

            return null;
        }

        public virtual async bool load_profile_library () {
            if (game_library_loading)
                return false;
            game_library_loading = true;
            game_library_available = yield load_game_library ();
            game_library_loading = false;
            return game_library_available;
        }

        public virtual List<string> get_managed_tool_directories (Group group) {
            var directories = new List<string> ();
            directories.append (get_primary_managed_tool_directory (group));
            return directories;
        }

        public virtual string get_primary_managed_tool_directory (Group group) {
            return this.directory + group.directory;
        }

        public virtual async bool ensure_group_directory (string group_directory) {
            var target_directory = this.directory + group_directory;
            if (FileUtils.test (target_directory, FileTest.IS_DIR))
                return true;
            return yield Utils.Filesystem.create_directory_async (target_directory);
        }

        /* Launcher-owned target layouts may provide focused remediation before
         * a workflow downloads an archive. */
        public virtual string? get_install_target_error (string target_directory) {
            return null;
        }

        public virtual bool supports_provider_definition (ProviderDefinition definition) {
            return true;
        }

        public virtual string get_default_game_tool_title () {
            return _ ("Default");
        }

        public virtual async bool refresh_game_compatibility_tools () {
            return false;
        }

        public virtual int get_compatibility_tool_usage_count (string compatibility_tool_name) {
            return 0;
        }

        public virtual int get_installed_tool_usage_count (string compatibility_tool_name, string path) {
            return get_compatibility_tool_usage_count (compatibility_tool_name);
        }

        public virtual void register_compatibility_tool_from_path (string tool_path) {}

        public virtual void unregister_compatibility_tool_by_path (string tool_path) {}
    }
}
