namespace ProtonPlus.Utils.VDF {
    public struct Shortcut {
        int32 AppID;
        bool AllowDesktopConfig;
        bool AllowOverlay;
        string AppName;
        int32 Devkit;
        string DevkitGameID;
        int32 DevkitOverrideAppID;
        string Exe;
        string FlatpakAppID;
        bool IsHidden;
        int32 LastPlayTime;
        string LaunchOptions;
        int32 OpenVR;
        string ShortcutPath;
        string StartDir;
        string Icon;
        Node shortcut_node;
        Node shortcut_node_tags;
    }

    public class Shortcuts : Binary {
        // Steam replaces IDs outside its non-Steam range when loading the file.
        private const uint PROTONPLUS_APP_ID = 0xc0a15074U;
        private string shortcuts_file_path;

        private Shortcuts (string path) {
            base (path);
            shortcuts_file_path = path;
        }

        public new static Shortcuts load (string path) throws Error {
            var shortcuts = new Shortcuts (path);
            shortcuts.parse ();
            return shortcuts;
        }

        /* Profile discovery must be read-only.  This provides the same safe
         * empty collection a missing shortcuts.vdf represents without creating
         * Steam-owned storage until an authorized mutation is requested. */
        public static Shortcuts empty (string path) {
            var shortcuts = new Shortcuts (path);
            shortcuts.nodes.set ("shortcuts", new VDF.Node ("shortcuts"));
            return shortcuts;
        }

        public async bool install () {
            return install_for_current_environment ();
        }

        /* This deliberately has no Steam/session policy.  Callers that write
         * shortcuts.vdf must go through SteamConfigurationService first. */
        public bool install_for_current_environment () {
            if (find_shortcut_by_appid (PROTONPLUS_APP_ID) != null || get_installed_status ())
                return false;
            Shortcut pp_shortcut = {};

            string exe = "";
            string launch_options = "LC_ALL=%s".printf (Shell.quote (Environment.get_variable ("LANG") ?? "C")) + " %command%";

            if (FileUtils.test ("/.flatpak-info", FileTest.EXISTS)) {
                exe = "\"/usr/bin/flatpak\"";
                launch_options += " \"run\" \"--branch=stable\" \"--arch=x86_64\" \"--command=protonplus\" \"com.vysp3r.ProtonPlus\"";
            } else {
                var executable = Environment.find_program_in_path ("protonplus");
                if (executable == null)
                    return false;
                exe = (!) executable;
            }

            var icon_path = install_icon ();
            if (icon_path == null)
            return false;

            try {
                pp_shortcut.AppID = (int32) PROTONPLUS_APP_ID;
                pp_shortcut.AppName = "ProtonPlus";
                pp_shortcut.Exe = exe;
                pp_shortcut.StartDir = "./";
                pp_shortcut.Icon = icon_path;
                pp_shortcut.ShortcutPath = "";
                pp_shortcut.LaunchOptions = launch_options;
                pp_shortcut.IsHidden = false;
                pp_shortcut.AllowDesktopConfig = true;
                pp_shortcut.AllowOverlay = true;
                pp_shortcut.OpenVR = 0;
                pp_shortcut.Devkit = 0;
                pp_shortcut.DevkitGameID = "\0";
                pp_shortcut.DevkitOverrideAppID = 0;
                pp_shortcut.LastPlayTime = 0;
                pp_shortcut.FlatpakAppID = "";

                append_shortcut (pp_shortcut);
                save ();

                return true;
            } catch (Error e) {
                /* install_icon precedes the binary VDF write.  Do not leave a
                 * stale icon if that write fails. */
                try { remove_icon (); } catch (Error cleanup_error) { }
                if (!(e is IOError.WRONG_ETAG))
                    warning (e.message);
                return false;
            }
        }

        private string? install_icon () {
            try {
                var icon_resource = resources_lookup_data (
                    "/com/vysp3r/ProtonPlus/com.vysp3r.ProtonPlus.png",
                    ResourceLookupFlags.NONE
                );
                var icon_path = get_icon_path ();
                var input_stream = new MemoryInputStream.from_bytes (icon_resource);
                var icon_file = File.new_for_path (icon_path);
                var output_stream = icon_file.replace (null, false, FileCreateFlags.PRIVATE);
                output_stream.splice (
                    input_stream,
                    OutputStreamSpliceFlags.CLOSE_SOURCE | OutputStreamSpliceFlags.CLOSE_TARGET
                );
                return icon_path;
            } catch (Error e) {
                warning (e.message);
                return null;
            }
        }

        private void remove_icon () throws Error {
            var icon_file = File.new_for_path (get_icon_path ());
            if (icon_file.query_exists ())
                icon_file.delete ();
        }

        private string get_icon_path () {
            return Path.build_filename (
                Path.get_dirname (shortcuts_file_path),
                "com.vysp3r.ProtonPlus.png"
            );
        }

        public bool uninstall () {
            try {
                remove_shortcut_by_name ("ProtonPlus");
                save ();
                remove_icon ();
                return true;
            } catch (Error e) {
                if (!(e is IOError.WRONG_ETAG))
                    warning (e.message);
                return false;
            }
        }

        public bool get_installed_status () {
            var shortcut = get_shortcut_by_name ("ProtonPlus");

            return shortcut.AppName != null;
        }

        // The launch target must be unambiguous and run this installation of ProtonPlus.
        // Leave user-edited and unrelated shortcuts alone.
        internal bool inspect_companion_shortcut (out uint appid, bool flatpak) {
            appid = 0;
            var occupied_ids = new Gee.HashSet<uint> ();
            var duplicate_ids = new Gee.HashSet<uint> ();
            foreach (var entry in nodes.entries) {
                if (!is_shortcut_node (entry.key))
                    continue;
                var id = (uint) get_int_field (entry.value, "appid");
                if (!occupied_ids.add (id))
                    duplicate_ids.add (id);
                if (get_string_field (entry.value, "AppName") != "ProtonPlus")
                    continue;
                if (appid != 0 || id == 0 || !is_protonplus_command (read_shortcut (entry.value), flatpak))
                    return false;
                appid = id;
            }
            return appid == 0 ? !occupied_ids.contains (PROTONPLUS_APP_ID) : !duplicate_ids.contains (appid);
        }

        private static bool is_protonplus_command (Shortcut shortcut, bool flatpak) {
            var executable = flatpak ? "/usr/bin/flatpak" : Environment.find_program_in_path ("protonplus");
            if (executable == null || (shortcut.Exe != executable && shortcut.Exe != "\"%s\"".printf ((!) executable)))
                return false;
            var raw = shortcut.LaunchOptions ?? "";
            if (raw.contains ("\n") || raw.contains ("\r"))
                return false;
            string[] args;
            try {
                Shell.parse_argv (raw, out args);
            } catch (ShellError error) {
                return false;
            }
            int index = 0;
            if (args.length > index && args[index].has_prefix ("LC_ALL=")) {
                if (!Regex.match_simple ("^LC_ALL=[A-Za-z0-9_.@-]+$", args[index]))
                    return false;
                index++;
            }
            if (args.length > index && args[index] == "%command%")
                index++;
            if (!flatpak)
                return args.length == index;
            if (args.length - index == 2)
                return args[index] == "run" && args[index + 1] == Config.APP_ID;
            return args.length - index == 5 && args[index] == "run" &&
                args[index + 1] == "--branch=stable" && args[index + 2] == "--arch=x86_64" &&
                args[index + 3] == "--command=protonplus" && args[index + 4] == Config.APP_ID;
        }

        private bool get_shortcut_id_from_path (string path, out int id) {
            var components = path.split (".");
            id = -1;

            return components.length >= 2
                && components[0] == "shortcuts"
                && int.try_parse (components[1], out id)
                && id >= 0;
        }

        private bool is_shortcut_node (string path) {
            int id;
            return path.split (".").length == 2 && get_shortcut_id_from_path (path, out id);
        }

        private int get_first_unused_shortcut_id () {
            var used_ids = new Gee.HashSet<int> ();
            foreach (var entry in nodes.entries) {
                int id;
                if (get_shortcut_id_from_path (entry.key, out id))
                    used_ids.add (id);
            }

            var id = 0;
            while (used_ids.contains (id))
                id++;

            return id;
        }

        public VDF.Shortcut get_shortcut_by_name (string name) {
            VDF.Shortcut shortcut = {};
            foreach (var entry in nodes.entries) {
                if (is_shortcut_node (entry.key) && get_string_field (entry.value, "AppName") == name)
                    shortcut = read_shortcut (entry.value);
            }
            return shortcut;
        }

        public VDF.Shortcut get_shortcut_by_appid (uint appid) {
            return read_shortcut (find_shortcut_by_appid (appid));
        }

        private static VDF.Shortcut read_shortcut (Node? node) {
            VDF.Shortcut shortcut = {};
            if (node == null)
                return shortcut;

            shortcut.AppID = get_int_field (node, "appid");
            shortcut.AllowDesktopConfig = get_int_field (node, "AllowDesktopConfig") > 0;
            shortcut.AllowOverlay = get_int_field (node, "AllowOverlay") > 0;
            shortcut.AppName = get_string_field (node, "AppName");
            shortcut.Devkit = get_int_field (node, "Devkit");
            shortcut.DevkitGameID = get_string_field (node, "DevkitGameID");
            shortcut.DevkitOverrideAppID = get_int_field (node, "DevkitOverrideAppID");
            shortcut.Exe = get_string_field (node, "Exe");
            shortcut.FlatpakAppID = get_string_field (node, "FlatpakAppID");
            shortcut.IsHidden = get_int_field (node, "IsHidden") > 0;
            shortcut.LastPlayTime = get_int_field (node, "LastPlayTime");
            shortcut.LaunchOptions = get_string_field (node, "LaunchOptions");
            shortcut.OpenVR = get_int_field (node, "OpenVR");
            shortcut.ShortcutPath = get_string_field (node, "ShortcutPath");
            shortcut.StartDir = get_string_field (node, "StartDir");
            shortcut.Icon = get_string_field (node, "icon");
            return shortcut;
        }

        private static string? get_string_field (Node node, string key) {
            var field = node.get (key);
            return field != null && field.is_of_type (VariantType.STRING) ? field.get_string () : null;
        }

        private static int32 get_int_field (Node node, string key) {
            var field = node.get (key);
            return field != null && field.is_of_type (VariantType.INT32) ? field.get_int32 () : 0;
        }

        private Node? find_shortcut_by_appid (uint appid) {
            foreach (var entry in nodes.entries) {
                if (!is_shortcut_node (entry.key))
                    continue;
                var id = entry.value.get ("appid");
                if (id != null && id.is_of_type (VariantType.INT32) && (uint) id.get_int32 () == appid)
                    return entry.value;
            }
            return null;
        }

        public string? get_launch_options (uint appid) {
            var node = find_shortcut_by_appid (appid);
            if (node == null)
                return null;
            var options = node.get ("LaunchOptions");
            if (options == null)
                return "";
            return options.is_of_type (VariantType.STRING) ? options.get_string () : null;
        }

        public bool set_launch_options (uint appid, string value) {
            var node = find_shortcut_by_appid (appid);
            if (node == null)
                return false;
            var options = node.get ("LaunchOptions");
            if (options != null && !options.is_of_type (VariantType.STRING))
                return false;
            node.set ("LaunchOptions", new Variant.string (value));
            return true;
        }

        public int get_shortcut_id_by_name (string name) throws Error {
            foreach (var entry in nodes.entries) {
                if (is_shortcut_node (entry.key)) {
                    if (get_string_field (entry.value, "AppName") == name) {
                        int id;
                        get_shortcut_id_from_path (entry.key, out id);
                        return id;
                    }
                }
            }


            throw new GLib.Error (GLib.Quark.from_string ("vala-vdf"), 0, @"Could not find the shortcut named $(name).");
        }

        public void remove_shortcut_by_name (string name) throws Error {
            try {
                Gee.TreeMap<string, Node> new_nodes = new Gee.TreeMap<string, Node> ();
                var node_base_id = get_shortcut_id_by_name (name);
                var node_base_name = @"shortcuts.$(node_base_id)";

                foreach (var entry in nodes.entries) {
                    if (entry.key != node_base_name && !entry.key.has_prefix (node_base_name + ".")) {
                        var curr_key = entry.key;
                        int curr_id;
                        if (get_shortcut_id_from_path (entry.key, out curr_id)) {
                            var new_id = curr_id - 1;
                            if (curr_id > node_base_id) {
                                var components = entry.key.split (".");
                                components[1] = new_id.to_string ("%d");
                                curr_key = string.joinv (".", components);
                            }
                        }
                        new_nodes.set (curr_key, entry.value);
                    }
                }

                nodes = new_nodes;
            } catch (Error e) {
                throw e;
            }
        }

        private void write_shortcut_on_node (Node node, VDF.Shortcut shortcut) {
            node.set ("appid", new GLib.Variant.int32 (shortcut.AppID));
            node.set ("AllowDesktopConfig", new GLib.Variant.int32 (shortcut.AllowDesktopConfig ? 1 : 0));
            node.set ("AllowOverlay", new GLib.Variant.int32 (shortcut.AllowOverlay ? 1 : 0));
            node.set ("AppName", new GLib.Variant.string (shortcut.AppName));
            node.set ("Devkit", new GLib.Variant.int32 (shortcut.Devkit));
            node.set ("DevkitGameID", new GLib.Variant.string (shortcut.DevkitGameID));
            node.set ("DevkitOverrideAppID", new GLib.Variant.int32 (shortcut.DevkitOverrideAppID));
            node.set ("Exe", new GLib.Variant.string (shortcut.Exe));
            node.set ("FlatpakAppID", new GLib.Variant.string (shortcut.FlatpakAppID));
            node.set ("IsHidden", new GLib.Variant.int32 (shortcut.IsHidden ? 1 : 0));
            node.set ("LastPlayTime", new GLib.Variant.int32 (shortcut.LastPlayTime));
            node.set ("LaunchOptions", new GLib.Variant.string (shortcut.LaunchOptions));
            node.set ("OpenVR", new GLib.Variant.int32 (shortcut.OpenVR));
            node.set ("ShortcutPath", new GLib.Variant.string (shortcut.ShortcutPath));
            node.set ("StartDir", new GLib.Variant.string (shortcut.StartDir));
            node.set ("icon", new GLib.Variant.string (shortcut.Icon));
        }

        public void append_shortcut (VDF.Shortcut shortcut) {
            var new_node_id = get_first_unused_shortcut_id ();
            shortcut.shortcut_node = new VDF.Node (@"shortcuts.$(new_node_id)");
            shortcut.shortcut_node_tags = new VDF.Node (@"shortcuts.$(new_node_id).tags");

            write_shortcut_on_node (shortcut.shortcut_node, shortcut);

            nodes.set (@"shortcuts.$(new_node_id)", shortcut.shortcut_node);
            nodes.set (@"shortcuts.$(new_node_id).tags", shortcut.shortcut_node_tags);
        }
    }
}
