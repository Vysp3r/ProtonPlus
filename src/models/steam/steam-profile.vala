namespace ProtonPlus.Models {
    public class SteamProfile : Object {
        const int64 steamid64ident = 76561197960265728;
        public Launchers.Steam launcher { get; set; }
        public string userdata_path { get; set; }
        public string localconfig_path { get; set; }
        public Utils.VDF.Shortcuts? shortcuts { get; set; }
        public string steam_id { get; set; }
        public string account_id { get; set; }
        public string username { get; set; }
        public string image_path { get; set; }
        public string default_compatibility_tool { get; set; }
        public HashTable<uint, string> launch_options_hashtable;
        public List<Games.Steam> non_steam_games;
        internal SteamGameLibraryIssue? load_issue { get; private set; }

        public SteamProfile (Launchers.Steam launcher, string username, string steam_id, string userdata_path) {
            this.for_discovery (launcher, username, steam_id, userdata_path);
            read_shortcuts (true);
        }

        private SteamProfile.for_discovery (Launchers.Steam launcher, string username,
            string steam_id, string userdata_path) {
            this.launcher = launcher;
            this.steam_id = steam_id;
            this.username = username;
            this.userdata_path = userdata_path;
            this.launch_options_hashtable = new HashTable<uint, string> (null, null);
            this.non_steam_games = new List<Games.Steam> ();

            this.account_id = steam_id_to_account_id (steam_id);

            this.localconfig_path = "%s/config/localconfig.vdf".printf (userdata_path);

            this.image_path = "%s/config/avatarcache/%s.png".printf (launcher.directory, steam_id);
        }

        private void read_shortcuts (bool report_error = false) {
            var path = Path.build_filename (userdata_path, "config", "shortcuts.vdf");
            try {
                var file_type = File.new_for_path (path).query_info (
                    FileAttribute.STANDARD_TYPE, FileQueryInfoFlags.NONE
                ).get_file_type ();
                if (file_type != FileType.REGULAR)
                    throw new IOError.NOT_REGULAR_FILE ("Expected a regular file");
                shortcuts = Utils.VDF.Shortcuts.load (path);
            } catch (Error error) {
                if (error is IOError.NOT_FOUND) {
                    shortcuts = Utils.VDF.Shortcuts.empty (path);
                } else {
                    if (report_error)
                        warning (error.message);
                    var problem = error.domain == GLib.Quark.from_string ("vala-vdf")
                        ? SteamGameLibraryProblem.INVALID : SteamGameLibraryProblem.UNREADABLE;
                    load_issue = new SteamGameLibraryIssue (problem, "shortcuts.vdf");
                }
            }
        }

        private async void load_shortcuts () {
            SourceFunc callback = load_shortcuts.callback;
            new Thread<void> ("steam-shortcuts", () => {
                read_shortcuts ();
                Idle.add ((owned) callback, Priority.DEFAULT);
            });
            yield;
        }

        public async bool load_extra_data () {
            load_issue = null;
            var launch_options_loaded = yield load_launch_options ();
            if (!launch_options_loaded)
            return false;

            if (shortcuts == null)
                yield load_shortcuts ();
            var non_steam_games_loaded = yield load_non_steam_games ();
            if (!non_steam_games_loaded)
            return false;

            /* Non-Steam entries do not exist until the binary VDF was read,
             * so their persisted effective-state overlay belongs after this
             * load step, not beside ordinary localconfig launch options. */
            var configuration = ProtonPlus.Services.SteamConfigurationService.instance;
            if (configuration != null)
                configuration.overlay_profile_effective_state (this);

            return true;
        }

        async bool load_launch_options () {
            this.launch_options_hashtable = new HashTable<uint, string> (null, null);

            SteamGameLibraryIssue? issue;
            var config_store = yield SteamGameLibraryIssue.read_section (
                localconfig_path, "localconfig.vdf", "UserLocalConfigStore", out issue
            );
            if (config_store == null) {
                load_issue = issue;
                return false;
            }

            var software = config_store.get_child ("Software");
            var valve = software != null ? software.get_child ("Valve") : null;
            var steam = valve != null ? valve.get_child ("Steam") : null;
            var apps = steam != null ? steam.get_child ("apps") : null;
            if (apps == null || apps.value != null) {
                load_issue = new SteamGameLibraryIssue (SteamGameLibraryProblem.INVALID, "localconfig.vdf");
                return false;
            }

            foreach (var app in apps.children) {
                uint appid;
                if (!uint.try_parse (app.key, out appid))
                    continue;

                var launch_options = app.get_child ("LaunchOptions");
                if (launch_options == null || launch_options.value == null)
                    continue;

                launch_options_hashtable.set (appid, launch_options.value);
            }

            foreach (var game in (List<Games.Steam>) launcher.games) {
                var launch_options = launch_options_hashtable.get (game.appid);
                if (launch_options == null)
                    launch_options = "";
                this.launch_options_hashtable.set (game.appid, launch_options);
            }

            var configuration = ProtonPlus.Services.SteamConfigurationService.instance;
            if (configuration != null)
                configuration.overlay_profile_effective_state (this);

            return true;
        }

        async bool load_non_steam_games () {
            this.non_steam_games = new List<Games.Steam> ();
            var shortcuts = this.shortcuts;
            if (shortcuts == null)
                return false;

            foreach (var entry in shortcuts.nodes.entries) {
                if (!is_shortcut_node_path (entry.key))
                    continue;

                var appid_value = get_shortcut_field (entry.value, "appid", VariantType.INT32);
                var name_value = get_shortcut_field (entry.value, "AppName", VariantType.STRING);
                var launch_options_value = get_shortcut_field (entry.value, "LaunchOptions", VariantType.STRING);
                if (appid_value == null || name_value == null || launch_options_value == null)
                    continue;

                uint appid = (uint) appid_value.get_int32 ();
                string name = name_value.get_string ();
                if (name == "ProtonPlus")
                    continue;

                string launch_options = launch_options_value.get_string ().replace ("\\\"", "\"");

                var compatibility_tool = launcher.compatibility_tool_hashtable.get (appid);
                if (compatibility_tool == null)
                    compatibility_tool = "Default";

                var executable = get_shortcut_field (entry.value, "Exe", VariantType.STRING);
                var start_directory = get_shortcut_field (entry.value, "StartDir", VariantType.STRING);
                var game = new Games.Steam.non_steam (appid, name, launch_options, compatibility_tool, launcher,
                    executable?.get_string () ?? "", start_directory?.get_string () ?? "");

                non_steam_games.append (game);
            }

            return true;
        }

        private static bool is_shortcut_node_path (string path) {
            var components = path.split (".");
            int id = -1;
            return components.length == 2
                && components[0] == "shortcuts"
                && int.try_parse (components[1], out id)
                && id >= 0;
        }

        private static GLib.Variant? get_shortcut_field (Utils.VDF.Node node, string name, VariantType type) {
            if (!node.has_key (name))
                return null;

            var value = node.get (name);
            return value != null && value.is_of_type (type) ? value : null;
        }

        static string steam_id_to_account_id (string steam_id) {
            var steam_id2 = "STEAM_0:";
            var steam_id2_account = int64.parse (steam_id) - steamid64ident;

            if (steam_id2_account % 2 == 0)
            steam_id2 += "0:";
            else
            steam_id2 += "1:";

            steam_id2 += Math.floor (steam_id2_account / 2).to_string ();

            var steam_id2_split = steam_id2.split (":");
            var steam_id3 = "[U:1:";

            var y = int.parse (steam_id2_split[1]);
            var z = int.parse (steam_id2_split[2]);

            var account_id = z * 2 + y;

            steam_id3 += "%i]".printf (account_id);

            return account_id.to_string ();
        }

        internal static async List<SteamProfile> get_profiles (Launchers.Steam launcher,
            bool most_recent_only, out SteamGameLibraryIssue? issue) {
            var profiles = new List<SteamProfile> ();

            var users = yield SteamGameLibraryIssue.read_section (
                Path.build_filename (launcher.directory, "config", "loginusers.vdf"),
                "loginusers.vdf", "users", out issue
            );
            if (users == null)
                return profiles;

            string? most_recent = null;
            if (most_recent_only) {
                foreach (var user in users.children) {
                    if (user.get_child ("MostRecent")?.value != "1")
                        continue;
                    if (most_recent != null)
                        return profiles;
                    most_recent = user.key;
                }
                if (most_recent == null) {
                    if (users.children.size != 1)
                        return profiles;
                    most_recent = users.children[0].key;
                }
            }

            var userdata_hashtable = yield get_userdata_hashtable (launcher, out issue);

            foreach (var user in users.children) {
                if (most_recent_only && user.key != most_recent)
                    continue;
                var persona_name = user.get_child ("PersonaName");
                if (persona_name == null || persona_name.value == null)
                    continue;

                var userdata_path = userdata_hashtable.get (user.key);
                if (userdata_path == null)
                    continue;

                var profile = new SteamProfile.for_discovery (launcher, persona_name.value, user.key, userdata_path);

                profiles.append (profile);
            }

            return profiles;
        }

        static async HashTable<string, string> get_userdata_hashtable (Launchers.Steam launcher,
            out SteamGameLibraryIssue? issue) {
            var userdata_hashtable = new HashTable<string, string> (str_hash, str_equal);
            var userdata_path = Path.build_filename (launcher.directory, "userdata");
            FileEnumerator? directory = null;
            issue = null;

            try {
                directory = yield File.new_for_path (userdata_path).enumerate_children_async (
                    "standard::name,standard::type", FileQueryInfoFlags.NONE
                );
                List<FileInfo> entries;
                while ((entries = yield directory.next_files_async (32)) != null) {
                    foreach (var entry in entries) {
                        int64 account_id = 0;
                        var name = entry.get_name ();
                        if (entry.get_file_type () != FileType.DIRECTORY
                            || !int64.try_parse (name, out account_id)
                            || account_id < 0 || account_id > int64.MAX - steamid64ident)
                            continue;

                        userdata_hashtable.set ((account_id + steamid64ident).to_string (),
                            Path.build_filename (userdata_path, name));
                    }
                }
            } catch (Error error) {
                issue = new SteamGameLibraryIssue (SteamGameLibraryIssue.read_problem (error), "userdata");
            } finally {
                if (directory != null) {
                    try { yield directory.close_async (); } catch (Error error) {}
                }
            }

            return userdata_hashtable;
        }
    }
}
