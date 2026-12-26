namespace ProtonPlus.Services {
    internal delegate void FlatpakStorageGrantRequired (FlatpakStorageGrant grant);

    public class ToolStorageLease : Object {
        private int fd;

        public ToolStorageLease (int fd) {
            this.fd = fd;
        }

        public void release () {
            if (fd >= 0) {
                Posix.close (fd);
                fd = -1;
            }
        }

        ~ToolStorageLease () {
            release ();
        }
    }

    public class ToolCollection : Object {
        public string root;
        public string id;
        public string layout;
        internal Models.Group[] groups = {};
        internal Gee.Set<string> paths = new Gee.HashSet<string> ();
        public bool primary;

        public ToolCollection (string root, Models.Group group, bool primary) {
            this.root = root;
            this.primary = primary;
            id = Checksum.compute_for_string (ChecksumType.SHA256, root);
            var target = group.launcher.tool_target_id;
            if (!primary)
                target += "-legacy-" + id.substring (0, 12);
            layout = Path.build_filename (group.id, target);
        }

        public string title () {
            var names = new Gee.ArrayList<string> ();
            foreach (var group in groups) {
                var name = "%s (%s)".printf (group.launcher.title, group.launcher.get_installation_type_title ());
                if (!names.contains (name))
                    names.add (name);
            }
            return string.joinv (", ", names.to_array ());
        }
    }

    public class ToolStorageReview : Object {
        public ToolCollection collection;
        public string source;
        public string destination;
        public string identity = "";
        public bool unavailable;
        public bool mixed;
        public bool eligible;
        public bool pending_reinstall;
        internal int recorded_build_count;
        public string? conflict;
        internal Gee.Map<string, KeyFile> builds = new Gee.HashMap<string, KeyFile> ();
        internal Gee.List<string> unmanaged_names = new Gee.ArrayList<string> ();
        internal Gee.Map<string, SharedToolPayload> payloads = new Gee.HashMap<string, SharedToolPayload> ();
        internal Gee.Set<string> existing_payloads = new Gee.HashSet<string> ();
        internal Gee.Set<string> checked_builds = new Gee.HashSet<string> ();
        internal FlatpakStorageGrant? flatpak_grant;
        internal uint64? staging_bytes;
        internal bool staging_checked;

        internal int build_count { get { return builds.size; } }

        public ToolStorageReview (ToolCollection collection, string destination) {
            this.collection = collection;
            this.source = collection.root;
            this.destination = destination;
        }

        public string? shared_destination (string name) {
            return payloads.get (name)?.path_in (Path.get_dirname (destination));
        }
    }

    internal class FlatpakStorageGrant : Object {
        internal string app_id { get; private set; }
        internal string launcher { get; private set; }
        internal string folder { get; private set; }

        internal FlatpakStorageGrant (string app_id, string launcher, string folder) {
            this.app_id = app_id;
            this.launcher = launcher;
            this.folder = folder;
        }

        internal string[] command (bool in_flatpak) {
            string[] host = in_flatpak ? new string[] { "flatpak-spawn", "--host" } : new string[] {};
            host += "flatpak";
            host += "override";
            host += "--user";
            host += "--filesystem=" + folder + ":ro";
            host += app_id;
            return host;
        }

        internal async void apply () throws Error {
            var process = new Subprocess.newv (command (Globals.IS_FLATPAK),
                SubprocessFlags.STDOUT_SILENCE | SubprocessFlags.STDERR_PIPE);
            string? message;
            yield process.communicate_utf8_async (null, null, null, out message);
            var detail = message?.strip () ?? "";
            if (!process.get_successful ())
                throw new IOError.PERMISSION_DENIED (detail == "" ? _("Could not grant storage access.") : detail);
        }
    }

    public class ToolStorage : Object {
        public delegate void AccessCheck (ToolCollection collection, string path) throws Error;
        public enum MovePhase { COPIED, PREPARED, SWITCHED }
        public delegate void MoveCheckpoint (MovePhase phase) throws Error;
        public enum RelocationPhase { CHECKING_SOURCE, COPYING, VERIFYING, SHARING, SWITCHING, COMMITTED }
        // A zero total represents an indeterminate phase.
        public delegate void RelocationProgress (RelocationPhase phase, uint64 processed, uint64 total);

        // A Cancellable argument on an async method makes GTask override even
        // a committed success. Only preparation observes the batch token.
        public class MoveBatch : Object {
            internal Cancellable token = new Cancellable ();

            public void cancel () { token.cancel (); }
            public bool is_cancelled () { return token.is_cancelled (); }
        }

        private static ToolStorage? default_instance;
        public static ToolStorage instance {
            get {
                if (default_instance == null)
                    default_instance = new ToolStorage (host_data_root ());
                return default_instance;
            }
        }

        [CCode (cname = "flock", cheader_filename = "sys/file.h")]
        private static extern int flock (int fd, int operation);

        private string state;
        public string default_folder { get; private set; }
        private AccessCheck? access_check;
        public MoveCheckpoint? checkpoint;
        public signal void changed ();

        public ToolStorage (string data_root, owned AccessCheck? access_check = null) {
            default_folder = InstallationService.operation_target (Path.build_filename (data_root, "tools"));
            state = Path.build_filename (data_root, "tool-storage");
            this.access_check = (owned) access_check;
        }

        private static string host_data_root () {
            var data = Globals.IS_FLATPAK
                ? Environment.get_variable ("HOST_XDG_DATA_HOME") : Environment.get_user_data_dir ();
            if (data == null || !Path.is_absolute (data))
                data = Path.build_filename (Environment.get_home_dir (), ".local", "share");
            return Path.build_filename (data, "ProtonPlus");
        }

        public virtual ToolStorageLease lock (bool exclusive, string name = "operations") throws Error {
            ToolStorageFiles.mkdir (state);
            var path = Path.build_filename (state, name + ".lock");
            int fd = Posix.open (path, Posix.O_CREAT | Posix.O_RDWR | Posix.O_NOFOLLOW |
                Posix.O_CLOEXEC | Posix.O_NONBLOCK, 0600);
            if (fd < 0)
                throw ToolStorageFiles.failure (path);
            Posix.Stat info;
            if (Posix.fstat (fd, out info) != 0 || !Posix.S_ISREG (info.st_mode)) {
                Posix.close (fd);
                throw new IOError.INVALID_DATA (_("The storage lock is invalid."));
            }
            if (flock (fd, (exclusive ? 2 : 1) | 4) != 0) {
                Posix.close (fd);
                throw new IOError.BUSY (_("Another compatibility tool operation is in progress."));
            }
            return new ToolStorageLease (fd);
        }

        private static KeyFile read (string path) throws Error {
            var data = new KeyFile ();
            if (ToolStorageFiles.present (path)) {
                var contents = Utils.Filesystem.read_regular_text (path);
                data.load_from_data (contents, contents.length, KeyFileFlags.NONE);
            }
            return data;
        }

        private static string value (KeyFile data, string section, string key) {
            try {
                return data.get_string (section, key);
            } catch (KeyFileError e) {
                return "";
            }
        }

        private static void write (string path, KeyFile data) throws Error {
            Utils.Filesystem.replace_text_durably (path, data.to_data ());
        }

        private string settings_path () {
            return Path.build_filename (state, "preferences");
        }

        public string preferred_folder () throws Error {
            var folder = value (read (settings_path ()), "Storage", "folder");
            return folder == "" ? default_folder : folder;
        }

        public bool banner_dismissed () throws Error {
            return value (read (settings_path ()), "Storage", "dismissed") == "true";
        }

        public void dismiss_banner () throws Error {
            var lease = lock (true, "preferences");
            var data = read (settings_path ());
            data.set_string ("Storage", "dismissed", "true");
            write (settings_path (), data);
            lease.release ();
        }

        public void set_preferred_folder (string? folder) throws Error {
            var lease = lock (true, "preferences");
            var data = read (settings_path ());
            string? resolved = null;
            if (folder != null) {
                resolved = Posix.realpath (folder);
                if (resolved == null || !FileUtils.test (resolved, FileTest.IS_DIR) ||
                    Posix.access (resolved, Posix.W_OK | Posix.X_OK) != 0)
                    throw new IOError.PERMISSION_DENIED (_("ProtonPlus cannot write to %s.").printf (folder));
                verify_symbolic_links (resolved);
            }
            if (resolved == null || resolved == default_folder) {
                data.set_string ("Storage", "folder", "");
                data.set_string ("Storage", "marker", "");
            } else {
                data.set_string ("Storage", "folder", resolved);
                if (!preferred_available (data, resolved)) {
                    var marker = Uuid.string_random ();
                    Utils.Filesystem.replace_text_durably (Path.build_filename (resolved, ".protonplus-storage-" + marker), marker);
                    data.set_string ("Storage", "marker", marker);
                }
            }
            write (settings_path (), data);
            lease.release ();
        }

        private static void verify_symbolic_links (string folder) throws Error {
            var probe = Path.build_filename (folder, ".protonplus-link-" + Uuid.string_random ());
            if (Posix.symlink (".", probe) != 0)
                throw new IOError.NOT_SUPPORTED (_("Storage at %s must support symbolic links and Unix permissions.").printf (folder));
            if (FileUtils.unlink (probe) != 0)
                throw ToolStorageFiles.failure (probe);
        }

        private static bool preferred_available (KeyFile settings, string folder) {
            var marker = value (settings, "Storage", "marker");
            if (!Uuid.string_is_valid (marker) || FileUtils.test (folder, FileTest.IS_SYMLINK))
                return false;
            try {
                return Utils.Filesystem.read_regular_text (Path.build_filename (folder,
                    ".protonplus-storage-" + marker)) == marker;
            } catch (Error e) {
                return false;
            }
        }

        private void require_preferred_folder (string folder) throws Error {
            var settings = read (settings_path ());
            var selected = value (settings, "Storage", "folder");
            if ((selected == "" || selected == default_folder) && folder == default_folder) {
                ToolStorageFiles.mkdir (folder);
                return;
            }
            if (folder != selected || !preferred_available (settings, folder))
                throw new IOError.NOT_MOUNTED (_("Storage unavailable") + "\n" + folder);
        }

        public static Gee.List<ToolCollection> bind (Gee.Iterable<Models.Launcher> launchers,
            ToolStorage storage) {
            var collections = new Gee.HashMap<string, ToolCollection> ();
            // Bind primary roots first so a legacy alias cannot change the layout.
            foreach (var launcher in launchers) {
                foreach (var group in launcher.groups) {
                    group.storage = storage;
                    group.primary_collection = bind_root (collections, group,
                        launcher.get_primary_managed_tool_directory (group), true);
                }
            }
            foreach (var launcher in launchers) {
                foreach (var group in launcher.groups) {
                    foreach (var root in launcher.get_managed_tool_directories (group))
                        group.storage_collections += bind_root (collections, group, root, false);
                }
            }
            var result = new Gee.ArrayList<ToolCollection> ();
            result.add_all (collections.values);
            result.sort ((a, b) => strcmp (a.root, b.root));
            return result;
        }

        private static ToolCollection bind_root (Gee.Map<string, ToolCollection> collections,
            Models.Group group, string path, bool primary) {
            var root = InstallationService.operation_target (path);
            var collection = collections.get (root);
            if (collection == null) {
                collection = new ToolCollection (root, group, primary);
                collections.set (root, collection);
            }
            collection.paths.add (Filename.canonicalize (path));
            foreach (var member in collection.groups)
                if (member == group)
                    return collection;
            collection.groups += group;
            return collection;
        }

        internal static Gee.List<ToolCollection> collections_for (Gee.Iterable<Models.Launcher> launchers) {
            var result = new Gee.ArrayList<ToolCollection> ();
            foreach (var launcher in launchers)
                foreach (var group in launcher.groups)
                    foreach (var collection in group.storage_collections)
                        if (!result.contains (collection))
                            result.add (collection);
            result.sort ((a, b) => strcmp (a.root, b.root));
            return result;
        }

        private string mapping_path (ToolCollection collection) {
            return mapping_file (collection.id);
        }

        private string mapping_file (string id) {
            return Path.build_filename (state, id + ".collection");
        }

        private static bool owns_link (string root, KeyFile mapping) {
            var target = value (mapping, "Collection", "target");
            return target != "" && ToolStorageFiles.link_target (root) == target &&
                ToolStorageFiles.identity (root) == value (mapping, "Collection", "link") &&
                ToolStorageFiles.link_revision (root) == value (mapping, "Collection", "link-revision");
        }

        private static bool available (KeyFile mapping) {
            return ToolStorageFiles.owned_directory (value (mapping, "Collection", "target"),
                value (mapping, "Collection", "token"));
        }

        internal bool is_managed (ToolCollection collection) throws Error {
            var map = read (mapping_path (collection));
            return owns_link (collection.root, map) && available (map);
        }

        public string? collection_error (ToolCollection collection) throws Error {
            var map = read (mapping_path (collection));
            return mapping_error (collection.root, map);
        }

        private static string? mapping_error (string root, KeyFile map) {
            if (map.has_group ("Move") && !owns_link (root, map)) {
                var destination = value (map, "Move", "destination");
                if (ToolStorageFiles.link_target (root) == destination &&
                    !ToolStorageFiles.owned_directory (destination, value (map, "Move", "token")))
                    return _("Storage unavailable");
                return _("Finish reviewing the interrupted storage move.");
            }
            if (!map.has_group ("Collection"))
                return null;
            if (!owns_link (root, map))
                return _("The launcher’s collection path changed outside ProtonPlus.");
            return available (map) ? null : _("Storage unavailable");
        }

        internal ToolCollection? collection_for_path (Models.Group group, string path) {
            var parent = InstallationService.operation_target (Path.get_dirname (path));
            foreach (var collection in group.storage_collections)
                if (collection.root == parent)
                    return collection;
            return null;
        }

        public void ensure_collection (ToolCollection collection) throws Error {
            ensure_collection_with_access (collection, null);
        }

        internal void ensure_collection_with_access (ToolCollection collection,
            FlatpakStorageGrantRequired? grant_required) throws Error {
            var lease = lock (true, "initialize");
            var map = read (mapping_path (collection));
            var error = mapping_error (collection.root, map);
            if (error != null)
                throw new IOError.NOT_MOUNTED (error);
            if (ToolStorageFiles.present (collection.root))
                return;
            var folder = preferred_folder ();
            require_preferred_folder (folder);
            var review = new ToolStorageReview (collection, Path.build_filename (folder, collection.layout));
            try {
                switch_collection (review, map, "", false, null);
            } catch (Error error) {
                if (review.flatpak_grant != null && grant_required != null)
                    grant_required ((!) review.flatpak_grant);
                throw error;
            }
        }

        public async void recover_interrupted (Gee.List<ToolCollection> collections) {
            ToolStorageLease? lease = null;
            var receipts = new Gee.ArrayList<ToolCollection> ();
            SourceFunc resume = recover_interrupted.callback;
            new Thread<void> ("storage-journal", () => {
                try {
                    if (collections.any_match ((collection) => ToolStorageFiles.present (mapping_path (collection)))) {
                        lease = lock (true);
                        var categories = new Gee.HashSet<string> ();
                        foreach (var collection in collections) {
                            try {
                                var map = read (mapping_path (collection));
                                var destination = value (map, "Move", "destination");
                                var source = value (map, "Move", "source");
                                finish_move (collection, map);
                                categories.add_all_array (moved_payload_categories (source, collection.root, destination));
                                if (destination == "") {
                                    if (owns_link (collection.root, map) && available (map))
                                        ArchiveOperation.clean_stages (value (map, "Collection", "target"), ArchiveOperation.STAGE_PREFIX);
                                    var category = collection_payload_category (collection, map);
                                    if (category != null)
                                        categories.add (category);
                                }
                                if (value (map, "Collection", "steam-change-pending") == "true")
                                    receipts.add (collection);
                            } catch (Error e) {
                                debug ("Storage journal for %s: %s", collection.root, e.message);
                            }
                        }
                        foreach (var category in categories)
                            sweep_payloads (category);
                    }
                } catch (Error e) {
                    debug ("Storage recovery postponed: %s", e.message);
                }
                Idle.add ((owned) resume);
            });
            yield;
            foreach (var collection in receipts) {
                try {
                    if (InstallationService.instance.record_collection_change (collection))
                        yield acknowledge_steam_change (collection);
                } catch (Error e) {
                    debug ("Could not record the Steam restart for %s: %s", collection.root, e.message);
                }
            }
            lease?.release ();
        }

        private async void acknowledge_steam_change (ToolCollection collection) throws Error {
            Error? failure = null;
            SourceFunc resume = acknowledge_steam_change.callback;
            new Thread<void> ("storage-steam-receipt", () => {
                try {
                    var path = mapping_path (collection);
                    var map = read (path);
                    map.set_string ("Collection", "steam-change-pending", "false");
                    write (path, map);
                } catch (Error e) {
                    failure = e;
                }
                Idle.add ((owned) resume);
            });
            yield;
            if (failure != null)
                throw (owned) failure;
        }

        public async Gee.List<ToolStorageReview> review (Gee.List<ToolCollection> collections,
            string folder, bool check_sharing = false) throws Error {
            var entries = new Gee.HashMap<ToolCollection, Gee.Map<string, KeyFile>> ();
            var seen = new Gee.HashSet<Models.Group> ();
            foreach (var collection in collections) {
                var builds = new Gee.HashMap<string, KeyFile> ();
                entries.set (collection, builds);
                foreach (var group in collection.groups) {
                    if (seen.add (group))
                        yield group.refresh_installed_state_async ();
                    collect_builds (collection, group, builds);
                }
            }

            var result = new Gee.ArrayList<ToolStorageReview> ();
            Error? failure = null;
            SourceFunc resume = review.callback;
            new Thread<void> ("storage-review", () => {
                try {
                    var verified_pools = new Gee.HashMap<string, SharedToolPayload> ();
                    foreach (var collection in collections) {
                        var item = inspect (collection, folder, entries.get (collection));
                        if (check_sharing && item.eligible && item.conflict == null)
                            inspect_move (item, verified_pools);
                        if (item.eligible || item.unavailable || item.pending_reinstall || item.conflict != null)
                            result.add (item);
                    }
                } catch (Error e) {
                    failure = e;
                }
                Idle.add ((owned) resume);
            });
            yield;
            if (failure != null)
                throw (owned) failure;
            return result;
        }

        public async void check_move (Gee.List<ToolStorageReview> selection, Cancellable cancellable) throws Error {
            var checks = new Gee.HashMap<ToolStorageReview, ToolStorageReview> ();
            foreach (var item in selection) {
                if (!item.eligible || item.conflict != null)
                    continue;
                var checked = new ToolStorageReview (item.collection, item.destination);
                checked.source = item.source;
                checked.builds = item.builds;
                checked.payloads.set_all (item.payloads);
                checked.checked_builds.add_all (item.checked_builds);
                checked.staging_bytes = item.staging_bytes;
                checked.staging_checked = item.staging_checked;
                checks.set (item, checked);
            }
            Error? failure = null;
            SourceFunc resume = check_move.callback;
            new Thread<void> ("storage-move-check", () => {
                try {
                    var candidates = sharing_candidates (checks.values, cancellable);
                    var verified_pools = new Gee.HashMap<string, SharedToolPayload> ();
                    foreach (var checked in checks.values)
                        inspect_move (checked, verified_pools, candidates, cancellable);
                } catch (Error e) {
                    failure = e;
                }
                Idle.add ((owned) resume);
            });
            yield;
            cancellable.set_error_if_cancelled ();
            if (failure != null)
                throw (owned) failure;
            foreach (var check in checks.entries) {
                var item = check.key;
                var checked = check.value;
                item.payloads = checked.payloads;
                item.checked_builds = checked.checked_builds;
                item.existing_payloads = checked.existing_payloads;
                item.staging_bytes = checked.staging_bytes;
                item.staging_checked = checked.staging_checked;
                item.conflict = checked.conflict;
            }
        }

        private static Models.Providers.ProviderDefinition? sharing_definition (ToolCollection collection, string provider) {
            foreach (var group in collection.groups)
                foreach (var tool in group.tools)
                    if (tool is Models.Tools.ProviderTool && tool.provider_id == provider)
                        return ((Models.Tools.ProviderTool) tool).definition;
            return null;
        }

        // Pressure-vessel mounts the selected Proton entry, but the shared
        // runtime is a sibling of its collection. In particular /var and /run
        // are rebuilt inside the container. Prefer a private installation when
        // the pool is outside the usual home, temporary and data mounts.
        private static bool supports_pool (ToolCollection collection, string category) {
            if (!SharedToolPayload.supports (collection))
                return false;
            if (Path.get_dirname (collection.layout) != "proton")
                return true;
            var home = Posix.realpath (Environment.get_home_dir ());
            if (home != null && category.has_prefix (home + "/"))
                return true;
            foreach (var prefix in new string[] { "/run/media/", "/media/", "/mnt/", "/var/mnt/",
                    "/srv/", "/var/srv/", "/opt/", "/var/opt/", "/tmp/", "/var/tmp/" })
                if (category.has_prefix (prefix))
                    return true;
            return false;
        }

        private static Gee.Set<string> sharing_candidates (Gee.Iterable<ToolStorageReview> items,
            Cancellable cancellable) throws Error {
            var seen = new Gee.HashSet<string> ();
            var categories = new Gee.HashSet<string> ();
            var candidates = new Gee.HashSet<string> ();
            foreach (var item in items) {
                cancellable.set_error_if_cancelled ();
                var category = Path.get_dirname (item.destination);
                var supports_private = supports_pool (item.collection, category);
                if (supports_private && categories.add (category))
                    add_destination_candidates (category, candidates);
                foreach (var entry in item.builds.entries) {
                    cancellable.set_error_if_cancelled ();
                    var path = Path.build_filename (item.source, entry.key);
                    string? version;
                    try {
                        version = SharedToolPayload.registered_version (path);
                    } catch (Error e) {
                        // Full inspection reports invalid registrations on their collection.
                        continue;
                    }
                    if (version == null && supports_private) {
                        var tag = value (entry.value, "Build", "tag");
                        var definition = sharing_definition (item.collection, value (entry.value, "Build", "provider"));
                        version = SharedToolPayload.candidate_key (definition, tag);
                    }
                    if (version != null) {
                        var key = Path.build_filename (category, version);
                        if (!seen.add (key))
                            candidates.add (key);
                    }
                }
            }
            return candidates;
        }

        private static void add_destination_candidates (string category, Gee.Set<string> candidates) {
            try {
                var entries = Dir.open (category);
                string? name;
                while ((name = entries.read_name ()) != null) {
                    var version = SharedToolPayload.pool_version (name);
                    if (version != null)
                        candidates.add (Path.build_filename (category, version));
                }
            } catch (FileError e) {
                // A missing or unreadable category supplies no pool hints.
            }
        }

        private static void inspect_move (ToolStorageReview item, Gee.Map<string, SharedToolPayload> verified_pools,
            Gee.Set<string>? candidates = null, Cancellable? cancellable = null) throws Error {
            inspect_payloads (item, verified_pools, candidates, cancellable);
            if (item.conflict != null || item.staging_checked)
                return;
            try {
                item.staging_bytes = ToolStorageFiles.estimate_tree_bytes (item.source, cancellable);
            } catch (IOError.CANCELLED e) {
                throw e;
            } catch (Error e) {
                debug ("Could not estimate move size at %s: %s", item.source, e.message);
            }
            item.staging_checked = true;
        }

        public static uint64? estimate_staging_bytes (Gee.Iterable<ToolStorageReview> selection,
            Gee.Set<string> share) {
            var pools = new Gee.HashSet<string> ();
            foreach (var item in selection)
                pools.add_all (item.existing_payloads);

            uint64 total = 0;
            foreach (var item in selection) {
                if (!item.eligible)
                    continue;
                if (item.staging_bytes == null)
                    return null;
                var bytes = (!) item.staging_bytes;
                var category = Path.get_dirname (item.destination);
                foreach (var payload in item.payloads.values) {
                    var target = payload.path_in (category);
                    if (payload.registered) {
                        if (pools.add (target))
                            bytes += payload.bytes;
                    } else if (share.contains (target) && !pools.add (target)) {
                        bytes -= uint64.min (bytes, payload.bytes);
                    }
                }
                total += bytes;
            }
            return total;
        }

        private static void collect_builds (ToolCollection collection, Models.Group group,
            Gee.Map<string, KeyFile> builds) {
            var inventory = group.installed_tool_inventory;
            foreach (var tool in group.tools) {
                foreach (var entry in inventory.get_installations_for_tool (tool)) {
                    if (!collection.paths.contains (Filename.canonicalize (Path.get_dirname (entry.path))))
                        continue;
                    var record = build_record (entry.directory_name, tool.id, entry.tag, entry.release_id,
                        entry.variant_id, entry.internal_title, entry.install_mode);
                    record.set_string ("Build", "provider", tool.provider_id);
                    if (entry.install_mode == "" && tool is Models.Tools.ProviderTool &&
                        inventory.is_latest_installation (entry, (Models.Tools.ProviderTool) tool))
                        record.set_string ("Build", "mode", "latest");
                    builds.set (entry.directory_name, record);
                }
            }
        }

        private static void inspect_payloads (ToolStorageReview item, Gee.Map<string, SharedToolPayload> verified_pools,
            Gee.Set<string>? candidates, Cancellable? cancellable) throws Error {
            var category = Path.get_dirname (item.destination);
            var supports_private = supports_pool (item.collection, category);
            foreach (var entry in item.builds.entries) {
                cancellable?.set_error_if_cancelled ();
                var path = Path.build_filename (item.source, entry.key);
                var tag = value (entry.value, "Build", "tag");
                var definition = sharing_definition (item.collection, value (entry.value, "Build", "provider"));
                var key = SharedToolPayload.candidate_key (definition, tag);
                var registered = ToolStorageFiles.present (Path.build_filename (path, SharedToolPayload.REFERENCE));
                if (!registered && (!supports_private || key == null ||
                    (candidates != null && !candidates.contains (Path.build_filename (category, key)))))
                    continue;
                if (!item.checked_builds.add (entry.key))
                    continue;
                try {
                    var payload = SharedToolPayload.inspect (path, definition, tag, cancellable, null, verified_pools);
                    if (payload != null)
                        item.payloads.set (entry.key, payload);
                } catch (IOError.CANCELLED e) {
                    throw e;
                } catch (Error e) {
                    item.conflict = e.message;
                    return;
                }
            }
            foreach (var payload in item.payloads.values) {
                var target = payload.path_in (category);
                if (SharedToolPayload.is_owned (target))
                    item.existing_payloads.add (target);
            }
        }

        private ToolStorageReview inspect (ToolCollection collection, string folder,
            Gee.Map<string, KeyFile> builds) throws Error {
            var item = new ToolStorageReview (collection, Path.build_filename (folder, collection.layout));
            item.builds = builds;
            var root = collection.root;
            var map = read (mapping_path (collection));
            item.identity = ToolStorageFiles.identity (root);
            item.source = owns_link (root, map) ? value (map, "Collection", "target") : root;
            if (map.has_group ("Move")) {
                var destination = value (map, "Move", "destination");
                if (ToolStorageFiles.link_target (root) == destination &&
                    !ToolStorageFiles.owned_directory (destination, value (map, "Move", "token"))) {
                    item.unavailable = true;
                    item.source = destination;
                    item.recorded_build_count = missing_records (collection).size;
                }
                item.conflict = _("Finish reviewing the interrupted storage move.");
                return item;
            }
            if (map.has_group ("Collection")) {
                if (!owns_link (root, map)) {
                    item.conflict = _("The launcher’s collection path changed outside ProtonPlus.");
                    return item;
                }
                if (!available (map)) {
                    item.unavailable = true;
                    item.recorded_build_count = missing_records (collection).size;
                    if (ToolStorageFiles.present (item.source))
                        item.conflict = _("An unexpected directory occupies the recorded collection location.");
                    return item;
                }
            } else if (FileUtils.test (root, FileTest.IS_SYMLINK)) {
                if (builds.size > 0)
                    item.conflict = _("The launcher’s collection path is a user-created link.");
                return item;
            }
            if (value (map, "Collection", "recovered") == "true") {
                item.recorded_build_count = missing_records (collection).size;
                item.pending_reinstall = item.recorded_build_count > 0;
            }
            if (item.source == item.destination || !FileUtils.test (item.source, FileTest.IS_DIR))
                return item;
            if (!map.has_group ("Collection") &&
                ToolStorageFiles.present (Path.build_filename (item.source, ToolStorageFiles.OWNER))) {
                item.conflict = _("A storage marker already exists in the launcher’s collection.");
                return item;
            }
            if (Posix.access (Path.get_dirname (item.source), Posix.W_OK | Posix.X_OK) != 0) {
                item.conflict = _("The source collection’s parent folder is not writable.");
                return item;
            }
            var can_share = supports_pool (collection, Path.get_dirname (item.destination));
            var children = Dir.open (item.source);
            string? name;
            while ((name = children.read_name ()) != null) {
                if (name == ToolStorageFiles.OWNER || ToolStorageFiles.is_installation_lock (item.source, name))
                    continue;
                if (!can_share && builds.has_key (name) &&
                    !FileUtils.test (Path.build_filename (item.source, name), FileTest.IS_SYMLINK) &&
                    ToolStorageFiles.present (Path.build_filename (item.source, name, SharedToolPayload.REFERENCE))) {
                    item.conflict = _("Choose a folder in your home or on a mounted drive so Proton can access its shared files.");
                    return item;
                }
                if (!builds.has_key (name))
                    item.unmanaged_names.add (Filename.display_name (name));
            }
            item.unmanaged_names.sort ((a, b) => strcmp (a, b));
            item.mixed = !item.unmanaged_names.is_empty;
            item.eligible = builds.size > 0;
            if (item.eligible && (ToolStorageFiles.present (item.destination) ||
                item.destination.has_prefix (item.source + "/") || item.destination.has_prefix (root + "/")))
                item.conflict = _("The destination overlaps an existing collection or is already in use.");
            return item;
        }

        internal string space_for (string folder) throws Error {
            if (folder != default_folder) {
                var settings = read (settings_path ());
                if (!preferred_available (settings, folder))
                    return _("Storage unavailable");
            }
            return available_space (folder);
        }

        internal static string available_space (string folder) {
            var path = folder;
            while (!ToolStorageFiles.present (path) && path != "/")
                path = Path.get_dirname (path);
            Posix.statvfs info;
            if (Posix.statvfs_exec (path, out info) != 0)
                return _("Unknown");
            return GLib.format_size ((uint64) info.f_bavail * info.f_frsize);
        }

        public async void relocate (ToolStorageReview item, bool consent, bool recovery,
            InstallationService installation, Gee.Set<string>? share = null,
            RelocationProgress? progress = null, MoveBatch? batch = null) throws Error {
            var cancellable = batch?.token;
            cancellable?.set_error_if_cancelled ();
            var collection = item.collection;
            item.flatpak_grant = null;
            ToolStorageLease? lease = null;
            Error? failure = null;
            SourceFunc resume = relocate.callback;
            new Thread<void> ("storage-lock", () => {
                try {
                    lease = lock (true);
                } catch (Error e) {
                    failure = e;
                }
                Idle.add ((owned) resume);
            });
            yield;
            if (failure != null)
                throw (owned) failure;
            try {
                var builds = new Gee.HashMap<string, KeyFile> ();
                foreach (var group in collection.groups) {
                    cancellable?.set_error_if_cancelled ();
                    yield group.refresh_installed_state_async ();
                    collect_builds (collection, group, builds);
                }
                var folder = Path.get_dirname (Path.get_dirname (item.destination));
                ToolStorageReview? refreshed = null;
                SourceFunc inspected = relocate.callback;
                new Thread<void> ("storage-revalidate", () => {
                    try {
                        refreshed = inspect (collection, folder, builds);
                    } catch (Error e) {
                        failure = e;
                    }
                    Idle.add ((owned) inspected);
                });
                yield;
                if (failure != null)
                    throw (owned) failure;
                cancellable?.set_error_if_cancelled ();
                var current = (!) refreshed;
                if (current.identity != item.identity || current.source != item.source ||
                    current.destination != item.destination || current.conflict != null ||
                    (recovery ? (!current.unavailable || folder != default_folder) :
                        (!current.eligible || (current.mixed && !consent))))
                    throw new IOError.BUSY (current.conflict ?? _("The storage review changed. Review the collection again."));
                if (!recovery)
                    yield installation.check_collection_processes (collection);

                var context = MainContext.ref_thread_default ();
                SourceFunc done = relocate.callback;
                new Thread<void> ("storage-move", () => {
                    int root_lock = -1;
                    try {
                        if (!recovery) {
                            root_lock = InstallationService.lock_steam_tool_root (collection.root, true);
                            if (root_lock < 0)
                                throw new IOError.BUSY (_("The collection could not be locked."));
                        }
                        require_preferred_folder (folder);
                        var map = read (mapping_path (collection));
                        if (!recovery) {
                            foreach (var entry in current.builds.entries)
                                save_build (collection, entry.key, entry.value, true);
                        }
                        switch_collection (current, map, recovery ? "" : current.source, recovery,
                            () => {
                                Mutex mutex = Mutex ();
                                Cond condition = Cond ();
                                Error? blocked = null;
                                bool checked = false;
                                var dispatch = new IdleSource ();
                                dispatch.set_callback (() => {
                                    installation.check_collection_processes.begin (collection, (obj, result) => {
                                        mutex.lock ();
                                        try {
                                            installation.check_collection_processes.end (result);
                                        } catch (Error e) {
                                            blocked = e;
                                        }
                                        checked = true;
                                        condition.signal ();
                                        mutex.unlock ();
                                    });
                                    return Source.REMOVE;
                                });
                                mutex.lock ();
                                dispatch.attach (context);
                                while (!checked)
                                    condition.wait (mutex);
                                mutex.unlock ();
                                if (blocked != null)
                                    throw (owned) blocked;
                            }, item.payloads, share, (phase, processed, total) => {
                                if (progress == null)
                                    return;
                                var dispatch = new IdleSource ();
                                dispatch.set_callback (() => {
                                    progress (phase, processed, total);
                                    return Source.REMOVE;
                                });
                                dispatch.attach (context);
                            }, cancellable);
                    } catch (Error e) {
                        failure = e;
                    } finally {
                        item.flatpak_grant = current.flatpak_grant;
                        if (!recovery)
                            sweep_moved_payloads (current.source, collection.root, current.destination);
                        if (root_lock >= 0)
                            Posix.close (root_lock);
                    }
                    var completed = new IdleSource ();
                    completed.set_callback ((owned) done);
                    completed.attach (context);
                });
                yield;
                if (failure != null)
                    throw (owned) failure;
                if (installation.record_collection_change (collection))
                    yield acknowledge_steam_change (collection);
            } finally {
                lease?.release ();
                foreach (var group in collection.groups)
                    group.invalidate_installed_state ();
                changed ();
            }
        }

        private delegate void BeforeSwitch () throws Error;

        private void switch_collection (ToolStorageReview item, KeyFile map, string source,
            bool recovery, BeforeSwitch? before_switch, Gee.Map<string, SharedToolPayload>? reviewed = null,
            Gee.Set<string>? share = null, RelocationProgress? progress = null,
            Cancellable? cancellable = null) throws Error {
            cancellable?.set_error_if_cancelled ();
            var collection = item.collection;
            var root = collection.root;
            var destination = item.destination;
            var token = Uuid.string_random ();
            var parent = Path.get_dirname (destination);
            var folder = Path.get_dirname (parent);
            if (destination == root || destination.has_prefix (root + "/") ||
                (source != "" && destination.has_prefix (source + "/")) ||
                ToolStorageFiles.present (destination))
                throw new IOError.EXISTS (_("The storage destination is already in use or overlaps the collection."));
            ToolStorageFiles.mkdir (Path.get_dirname (root));
            if (FileUtils.test (parent, FileTest.IS_SYMLINK))
                throw new IOError.INVALID_ARGUMENT (_("The storage destination contains a symbolic link."));
            ToolStorageFiles.mkdir (parent);
            if (Posix.realpath (parent) != parent)
                throw new IOError.INVALID_ARGUMENT (_("The storage destination contains a symbolic link."));
            require_preferred_folder (folder);
            var stage = Path.build_filename (parent, ".protonplus-move-" + token);
            var swap = Path.build_filename (Path.get_dirname (root), ".protonplus-switch-" + token);
            var old_link = value (map, "Collection", "target");
            var map_path = mapping_path (collection);
            if (ToolStorageFiles.identity (root) != item.identity)
                throw new IOError.BUSY (_("The launcher’s collection path changed outside ProtonPlus."));
            if (source != "" && collection_has_flatpak (collection))
                probe_collection_access (item, parent, true, cancellable);
            if (DirUtils.create (stage, 0700) != 0)
                throw ToolStorageFiles.failure (stage);
            var move = new StorageMoveProgress (progress, cancellable);
            try {
                Utils.Filesystem.replace_text_durably (Path.build_filename (stage, ToolStorageFiles.OWNER), token);
                map.set_string ("Move", "token", token);
                map.set_string ("Move", "destination", destination);
                map.set_string ("Move", "destination-parent", ToolStorageFiles.identity (parent));
                map.set_string ("Move", "folder-marker", value (read (settings_path ()), "Storage", "marker"));
                map.set_string ("Move", "recovered", recovery || value (map, "Collection", "recovered") == "true"
                    ? "true" : "false");
                if ((source != "" || recovery) && collection.groups.length > 0 &&
                    collection.groups[0].launcher.tool_target_family_id == Models.Launchers.Steam.FAMILY_ID)
                    map.set_string ("Move", "steam-change-pending", "true");
                map.set_string ("Move", "source", source);
                map.set_string ("Move", "source-id", item.identity);
                map.set_string ("Move", "old-target-id", ToolStorageFiles.identity (old_link));
                map.set_string ("Move", "old-token", value (map, "Collection", "token"));
                write (map_path, map);
                string fingerprint = "";
                uint64 source_bytes = 0;
                if (source != "") {
                    var shared_names = move_shared_names (item, parent, reviewed, share);
                    uint64 copy_bytes = 0;
                    try {
                        source_bytes = ToolStorageFiles.estimate_copy_bytes (source, shared_names, out copy_bytes, cancellable);
                    } catch (IOError.CANCELLED e) {
                        throw e;
                    } catch (Error e) {
                        // Copy and verification still run with indeterminate progress.
                    }
                    // Share the initial file digests only within this move's source
                    // projections. The stage, pools and final source are read afresh.
                    var source_digests = shared_names.is_empty ? null : new Gee.HashMap<string, string> ();
                    if (source_digests != null) {
                        move.begin (RelocationPhase.CHECKING_SOURCE, source_bytes);
                        fingerprint = ToolStorageFiles.fingerprint (source, move, null, null, null, null,
                            ToolStorageCopyMode.COMPLETE, source_digests);
                    }
                    move.begin (RelocationPhase.COPYING, copy_bytes);
                    var copied = ToolStorageFiles.fingerprint (source, move, stage, destination, root, shared_names,
                        ToolStorageCopyMode.COMPLETE, source_digests);
                    move.begin (RelocationPhase.VERIFYING, copy_bytes);
                    if (copied != ToolStorageFiles.fingerprint (stage, move))
                        throw new IOError.INVALID_DATA (_("The copied collection failed verification."));
                    if (checkpoint != null)
                        checkpoint (MovePhase.COPIED);
                    if (shared_names.is_empty) {
                        fingerprint = copied;
                    } else {
                        // The work depends on which pools already exist at the destination.
                        move.begin (RelocationPhase.SHARING);
                        foreach (var name in shared_names)
                            prepare_moved_payload (item, name, stage, parent, reviewed, move, (!) source_digests);
                    }
                } else if (Posix.chmod (stage, 0755) != 0) {
                    throw ToolStorageFiles.failure (stage);
                }
                cancellable?.set_error_if_cancelled ();
                require_preferred_folder (folder);
                ToolStorageFiles.rename (stage, destination);
                ToolStorageFiles.sync (parent, move);
                verify_symbolic_links (destination);
                probe_collection_access (item, destination, false, cancellable);
                ToolStorageFiles.sync (destination, move);
                if (Posix.symlink (destination, swap) != 0)
                    throw ToolStorageFiles.failure (swap);
                map.set_string ("Move", "link", ToolStorageFiles.identity (swap));
                write (map_path, map);
                if (checkpoint != null)
                    checkpoint (MovePhase.PREPARED);
                if (source != "") {
                    move.begin (RelocationPhase.CHECKING_SOURCE, source_bytes);
                    if (ToolStorageFiles.fingerprint (source, move) != fingerprint)
                        throw new IOError.BUSY (_("The source collection changed during the move."));
                }
                cancellable?.set_error_if_cancelled ();
                if (before_switch != null)
                    before_switch ();
                require_preferred_folder (folder);
                if (ToolStorageFiles.identity (root) != item.identity ||
                    !ToolStorageFiles.owned_directory (destination, token) ||
                    (recovery && (!owns_link (root, map) || available (map))))
                    throw new IOError.BUSY (_("The storage paths changed during the move."));
                // Last cancellation point. Once we start the atomic exchange,
                // finish the journal and Steam receipt even if the batch stops.
                cancellable?.set_error_if_cancelled ();
                move.begin (RelocationPhase.SWITCHING);
                ToolStorageFiles.rename (swap, root, item.identity != "");
                move.begin (RelocationPhase.COMMITTED);
                ToolStorageFiles.sync (Path.get_dirname (root), move);
                if (checkpoint != null)
                    checkpoint (MovePhase.SWITCHED);
                finish_move (collection, map);
            } catch (Error e) {
                // Reopen the journal so cleanup also works after a partial
                // commit. A checkpoint interruption is recovered on discovery.
                if (checkpoint == null || cancellable?.is_cancelled () == true)
                    finish_move (collection, read (map_path));
                throw e;
            } finally {
                if (source != "")
                    move.log_profile ();
            }
        }

        private Gee.Set<string> move_shared_names (ToolStorageReview item, string parent,
            Gee.Map<string, SharedToolPayload>? reviewed, Gee.Set<string>? share) throws Error {
            var names = new Gee.HashSet<string> ();
            var children = Dir.open (item.source);
            string? name;
            while ((name = children.read_name ()) != null) {
                var path = Path.build_filename (item.source, name);
                if (FileUtils.test (path, FileTest.IS_SYMLINK) || !FileUtils.test (path, FileTest.IS_DIR))
                    continue;
                SharedToolPayload? previous = reviewed == null ? null : reviewed.get (name);
                bool linked = ToolStorageFiles.present (Path.build_filename (path, SharedToolPayload.REFERENCE));
                var selected = previous != null && share != null && share.contains (previous.path_in (parent));
                if (!linked && !selected)
                    continue;
                if (!item.builds.has_key (name) || !supports_pool (item.collection, parent))
                    throw new IOError.INVALID_DATA (_("The shared launcher entry at %s has changed.").printf (name));
                names.add (name);
            }
            if (reviewed != null && share != null)
                foreach (var plan in reviewed.entries)
                    if (share.contains (plan.value.path_in (parent)) && !names.contains (plan.key))
                        throw new IOError.BUSY (_("The storage review changed. Review the collection again."));
            return names;
        }

        private void prepare_moved_payload (ToolStorageReview item, string name, string stage, string parent,
            Gee.Map<string, SharedToolPayload>? reviewed, StorageMoveProgress progress,
            Gee.Map<string, string> source_digests) throws Error {
            var original = Path.build_filename (item.source, name);
            var entry = Path.build_filename (stage, name);
            var build = item.builds.get (name);
            SharedToolPayload? previous = reviewed == null ? null : reviewed.get (name);
            var definition = sharing_definition (item.collection, value (build, "Build", "provider"));
            var payload = SharedToolPayload.inspect (original, definition,
                value (build, "Build", "tag"), progress.cancellable, progress, null, source_digests);
            if (payload == null || (previous != null && payload.digest != previous.digest))
                throw new IOError.BUSY (_("The storage review changed. Review the collection again."));
            var target = payload.path_in (parent);
            var metadata_only = payload.registered || SharedToolPayload.is_owned (target);
            var mode = metadata_only ? ToolStorageCopyMode.LAUNCHER_METADATA : ToolStorageCopyMode.UNPUBLISHED_SHARED_PAYLOAD;
            if (DirUtils.create (entry, 0700) != 0)
                throw ToolStorageFiles.failure (entry);
            var copied = ToolStorageFiles.fingerprint (original, progress, entry, Path.build_filename (item.destination, name),
                Path.build_filename (item.collection.root, name), null, mode, source_digests);
            if (copied != ToolStorageFiles.fingerprint (entry, progress))
                throw new IOError.INVALID_DATA (_("The copied collection failed verification."));
            if (ToolStorageFiles.present (target)) {
                if (!recorded_pool (payload_record_path (target), target))
                    throw new IOError.EXISTS (_("The storage destination is already in use or overlaps the collection."));
            } else {
                remember_payload (target);
            }
            payload.link_entry (entry, target, progress.cancellable, "", progress);
            if (payload.registered && SharedToolPayload.has_private_prefix (original))
                SharedToolPayload.migrate_prefix (original, entry, progress);
            verify_access (item.collection, payload.access_path (target), false, item, false, progress.cancellable);
            if (payload.registered && target != payload.source) {
                var record = payload_record_path (payload.source);
                try {
                    if (Utils.Filesystem.read_regular_text (record) == payload.source)
                        SharedToolTemplate.copy_or_remove_records (record, payload.source, payload_record_path (target));
                } catch (Error e) {
                    debug ("Could not relocate shared templates: %s", e.message);
                }
            }
        }

        internal void finish_move (ToolCollection collection, KeyFile map) throws Error {
            if (!map.has_group ("Move"))
                return;
            var token = value (map, "Move", "token");
            var destination = value (map, "Move", "destination");
            var root = collection.root;
            var source = value (map, "Move", "source");
            var source_id = value (map, "Move", "source-id");
            var link_id = value (map, "Move", "link");
            if (!Uuid.string_is_valid (token) || !Path.is_absolute (destination))
                throw new IOError.INVALID_DATA (_("The storage move journal is invalid."));
            var stage = Path.build_filename (Path.get_dirname (destination), ".protonplus-move-" + token);
            var swap = Path.build_filename (Path.get_dirname (root), ".protonplus-switch-" + token);
            var map_path = mapping_path (collection);

            if (link_id != "" && ToolStorageFiles.link_target (root) == destination &&
                ToolStorageFiles.identity (root) == link_id) {
                if (!ToolStorageFiles.owned_directory (destination, token))
                    throw new IOError.NOT_MOUNTED (_("Storage unavailable"));
                // Keep the old directory or link until the new mapping has
                // reached disk. This branch is also safe to repeat after cleanup.
                map.set_string ("Collection", "root", root);
                map.set_string ("Collection", "target", destination);
                map.set_string ("Collection", "token", token);
                map.set_string ("Collection", "link", link_id);
                map.set_string ("Collection", "link-revision", ToolStorageFiles.link_revision (root));
                map.set_string ("Collection", "recovered", value (map, "Move", "recovered"));
                map.set_string ("Collection", "steam-change-pending", value (map, "Move", "steam-change-pending"));
                write (map_path, map);
                if (ToolStorageFiles.identity (swap) == source_id && source_id != "")
                    ToolStorageFiles.delete_tree (swap);
                if (source != "" && source != root &&
                    ToolStorageFiles.identity (source) == value (map, "Move", "old-target-id") &&
                    ToolStorageFiles.owned_directory (source, value (map, "Move", "old-token")))
                    ToolStorageFiles.delete_tree (source);
            } else if (ToolStorageFiles.identity (root) == source_id) {
                if (ToolStorageFiles.link_target (swap) == destination &&
                    (link_id == "" || ToolStorageFiles.identity (swap) == link_id))
                    ToolStorageFiles.delete_tree (swap);
                var parent = Path.get_dirname (destination);
                if (ToolStorageFiles.identity (parent) != value (map, "Move", "destination-parent") &&
                    !ToolStorageFiles.owned_directory (stage, token) &&
                    !ToolStorageFiles.owned_directory (destination, token)) {
                    var marker = value (map, "Move", "folder-marker");
                    var settings = new KeyFile ();
                    settings.set_string ("Storage", "marker", marker);
                    if (!preferred_available (settings, Path.get_dirname (parent)))
                        throw new IOError.NOT_MOUNTED (_("Storage unavailable"));
                }
                // An I/O error can hide a stage or its marker after a disconnect.
                // Only forget rollback once the owned paths are durably gone.
                foreach (var path in new string[] { stage, destination }) {
                    Posix.Stat info;
                    if (Posix.lstat (path, out info) != 0) {
                        if (Posix.errno != Posix.ENOENT)
                            throw ToolStorageFiles.failure (path);
                        continue;
                    }
                    if (!ToolStorageFiles.owned_directory (path, token))
                        throw new IOError.NOT_MOUNTED (_("Storage unavailable"));
                    ToolStorageFiles.delete_tree (path);
                }
                ToolStorageFiles.sync (parent);
            } else {
                throw new IOError.BUSY (_("The launcher’s collection path changed during an interrupted move."));
            }
            map.remove_group ("Move");
            write (map_path, map);
        }

        private static bool collection_has_flatpak (ToolCollection collection) {
            foreach (var group in collection.groups)
                if (group.launcher.installation_type == Models.Launcher.InstallationTypes.FLATPAK)
                    return true;
            return false;
        }

        private void probe_collection_access (ToolStorageReview item, string directory,
            bool flatpak_only = false, Cancellable? cancellable = null) throws Error {
            cancellable?.set_error_if_cancelled ();
            var probe = Path.build_filename (directory, ".protonplus-access-" + Uuid.string_random ());
            try {
                Utils.Filesystem.replace_text_durably (probe, "#!/bin/sh\nexit 0\n");
                if (Posix.chmod (probe, 0755) != 0)
                    throw ToolStorageFiles.failure (probe);
                verify_access (item.collection, probe, true, item, flatpak_only, cancellable);
            } finally {
                FileUtils.unlink (probe);
            }
        }

        private void verify_access (ToolCollection collection, string executable, bool execute,
            ToolStorageReview? review = null, bool flatpak_only = false, Cancellable? cancellable = null) throws Error {
            if (Posix.access (executable, Posix.R_OK | Posix.X_OK) != 0)
                throw new IOError.PERMISSION_DENIED (_("Compatibility tools cannot run from %s.").printf (executable));
            if (access_check != null) {
                access_check (collection, executable);
                return;
            }
            foreach (var group in collection.groups) {
                var launcher = group.launcher;
                var mode = launcher.installation_type;
                if (flatpak_only && mode != Models.Launcher.InstallationTypes.FLATPAK)
                    continue;
                if (mode == Models.Launcher.InstallationTypes.SYSTEM && !Globals.IS_FLATPAK)
                    continue;
                string[] args = Globals.IS_FLATPAK ? new string[] { "flatpak-spawn", "--host" } : new string[] {};
                string? app = null;
                if (mode == Models.Launcher.InstallationTypes.FLATPAK) {
                    app = launcher.flatpak_application_id ();
                    if (app == null)
                        throw new IOError.NOT_SUPPORTED (_("Cannot verify storage access for %s.").printf (launcher.title));
                    args += "flatpak";
                    args += "run";
                    args += "--command=sh";
                    args += app;
                } else if (mode == Models.Launcher.InstallationTypes.SNAP) {
                    args += "snap";
                    args += "run";
                    args += "--shell";
                    args += launcher.family_id;
                } else {
                    args += "sh";
                }
                args += "-c";
                args += execute ? "test -r \"$1\" && test -x \"$1\" && \"$1\"" : "test -r \"$1\" && test -x \"$1\"";
                args += "protonplus-storage";
                args += executable;
                var process = new Subprocess.newv (args, SubprocessFlags.STDOUT_SILENCE | SubprocessFlags.STDERR_SILENCE);
                var timeout = Timeout.add_seconds (15, () => {
                    process.force_exit ();
                    return Source.CONTINUE;
                });
                bool success = false;
                try {
                    process.wait (cancellable);
                    success = process.get_successful ();
                } catch (IOError.CANCELLED e) {
                    process.force_exit ();
                    throw e;
                } finally {
                    Source.remove (timeout);
                }
                if (success)
                    continue;
                var folder = Path.get_dirname (executable);
                var message = _("%s cannot run compatibility tools from %s.").printf (launcher.title, folder);
                if (app != null) {
                    var scope = review == null ? folder : Path.get_dirname (review.destination);
                    if (review != null && Path.is_absolute (scope) && !scope.contains (":"))
                        review.flatpak_grant = new FlatpakStorageGrant (app, launcher.title, scope);
                    var command = "flatpak override --user --filesystem=%s %s".printf (
                        Shell.quote (scope + ":ro"), Shell.quote (app));
                    message += "\n\n" + _("Allow this Flatpak to access the collection folder and retry.") + "\n" + command;
                }
                throw new IOError.PERMISSION_DENIED (message);
            }
        }

        private string records_path (string id) {
            return Path.build_filename (state, id + ".builds");
        }

        private string payload_record_path (string target) {
            return Path.build_filename (state, "payloads",
                Checksum.compute_for_string (ChecksumType.SHA256, target));
        }

        private void remember_payload (string target) throws Error {
            var record = payload_record_path (target);
            ToolStorageFiles.mkdir (Path.get_dirname (record));
            Utils.Filesystem.replace_text_durably (record, target);
        }

        private void sweep_moved_payloads (string source, string root, string destination) {
            foreach (var category in moved_payload_categories (source, root, destination))
                sweep_payloads (category);
        }

        private static string[] moved_payload_categories (string source, string root, string destination) {
            string[] categories = {};
            if (destination != "")
                categories += Path.get_dirname (destination);
            if (source != "" && source != root && Path.get_dirname (source) != Path.get_dirname (destination))
                categories += Path.get_dirname (source);
            return categories;
        }

        // An exclusive operations lease protects the scan from promotions and
        // replacements. Unavailable, unfamiliar, or unreadable paths are left
        // alone, and transaction backups count as references.
        private void sweep_payloads (string category) {
            var category_name = Path.get_basename (category);
            if ((category_name != "proton" && category_name != "dxvk" && category_name != "vkd3d") || Posix.realpath (category) != category)
                return;
            try {
                var retained = new Gee.HashSet<string> ();
                var pools = new Gee.ArrayList<string> ();
                var children = Dir.open (category);
                string? name;
                while ((name = children.read_name ()) != null) {
                    var path = Path.build_filename (category, name);
                    if (FileUtils.test (path, FileTest.IS_SYMLINK) || !FileUtils.test (path, FileTest.IS_DIR))
                        continue;
                    if (SharedToolPayload.is_incomplete (path)) {
                        ToolStorageFiles.delete_tree (path);
                        continue;
                    }
                    if (SharedToolPayload.is_owned (path)) {
                        if (ToolStorageFiles.present (payload_record_path (path)))
                            pools.add (path);
                        continue;
                    }
                    var entries = Dir.open (path);
                    string? entry;
                    while ((entry = entries.read_name ()) != null) {
                        var build = Path.build_filename (path, entry);
                        if (FileUtils.test (build, FileTest.IS_SYMLINK) || !FileUtils.test (build, FileTest.IS_DIR))
                            continue;
                        var target = SharedToolPayload.reference (build);
                        if (target != "")
                            retained.add (target);
                        // A missing or stale record must not strand live links.
                        // Every supported layout links at least one root item.
                        var files = Dir.open (build);
                        string? child;
                        while ((child = files.read_name ()) != null) {
                            var link = ToolStorageFiles.link_target (Path.build_filename (build, child));
                            if (link.has_prefix (category + "/"))
                                retained.add (Path.get_dirname (link));
                        }
                    }
                }
                foreach (var pool in pools) {
                    var record = payload_record_path (pool);
                    if (!retained.contains (pool) && Utils.Filesystem.read_regular_text (record) == pool) {
                        ToolStorageFiles.delete_tree (pool);
                        ToolStorageFiles.sync (category);
                        SharedToolTemplate.copy_or_remove_records (record, pool);
                        FileUtils.unlink (record);
                    }
                }
            } catch (Error e) {
                debug ("Shared storage cleanup postponed: %s", e.message);
            }
        }

        private void sweep_collection_payloads (ToolCollection collection, KeyFile map) {
            var category = collection_payload_category (collection, map);
            if (category != null)
                sweep_payloads (category);
        }

        private static string? collection_payload_category (ToolCollection collection, KeyFile map) {
            if (SharedToolPayload.supports (collection) && owns_link (collection.root, map) && available (map))
                return Path.get_dirname (value (map, "Collection", "target"));
            return null;
        }

        private bool recorded_pool (string record, string pool) throws Error {
            if (!ToolStorageFiles.present (record))
                return false;
            try {
                return Utils.Filesystem.read_regular_text (record) == pool;
            } catch (IOError.INVALID_DATA e) {
                return false;
            } catch (FileError.ACCES e) {
                return false;
            }
        }

        internal SharedToolPayload? find_payload (ToolCollection collection, string key, string archive,
            string identity, Cancellable cancellable) throws Error {
            var category = collection_payload_category (collection, read (mapping_path (collection)));
            if (category == null || !supports_pool (collection, category) || Posix.realpath (category) != category)
                return null;
            var children = Dir.open (category);
            string? name;
            while ((name = children.read_name ()) != null) {
                cancellable.set_error_if_cancelled ();
                if (!name.has_prefix (key + "-"))
                    continue;
                var pool = Path.build_filename (category, name);
                var record = payload_record_path (pool);
                if (!recorded_pool (record, pool))
                    continue;
                var payload = SharedToolPayload.candidate (pool, key, archive, record, identity);
                if (payload != null)
                    return payload;
            }
            return null;
        }

        internal void verify_payload (ToolCollection collection, SharedToolPayload payload,
            Cancellable cancellable) throws Error {
            cancellable.set_error_if_cancelled ();
            verify_access (collection, payload.access_path (payload.source), false, null, false, cancellable);
            payload.verify (cancellable);
        }

        internal void share_fresh_payload (ToolCollection collection, string staged, SharedToolPayload payload,
            string archive_digest, Cancellable cancellable, SharedToolTemplate? pristine) throws Error {
            var map = read (mapping_path (collection));
            if (!owns_link (collection.root, map) || !available (map))
                throw new IOError.NOT_MOUNTED (_("Storage unavailable"));
            var category = Path.get_dirname (value (map, "Collection", "target"));
            if (!supports_pool (collection, category))
                return;
            var target = payload.path_in (category);
            var record = payload_record_path (target);
            if (ToolStorageFiles.present (target)) {
                if (!SharedToolPayload.is_owned (target) || !recorded_pool (record, target) ||
                    !SharedToolPayload.matches_archive (target, archive_digest))
                    return;
            } else {
                remember_payload (target);
            }
            payload.link_entry (staged, target, cancellable, archive_digest);
            verify_access (collection, payload.access_path (target), false, null, false, cancellable);
            if (pristine != null) {
                try {
                    pristine.save (record, target);
                } catch (Error e) {
                    // A missing optional template only disables future reuse.
                    debug ("Could not save shared templates: %s", e.message);
                }
            }
        }

        internal async void cleanup_failed_payload (ToolCollection collection) {
            SourceFunc resume = cleanup_failed_payload.callback;
            new Thread<void> ("shared-payload-cleanup", () => {
                try {
                    sweep_collection_payloads (collection, read (mapping_path (collection)));
                } catch (Error e) {
                    debug ("Shared storage cleanup postponed: %s", e.message);
                }
                Idle.add ((owned) resume);
            });
            yield;
        }

        private static KeyFile build_record (string name, string tool, string tag, string release, string variant,
            string steam_key, string mode) {
            var build = new KeyFile ();
            build.set_string ("Build", "name", name);
            build.set_string ("Build", "tool", tool);
            build.set_string ("Build", "tag", tag);
            build.set_string ("Build", "release", release);
            build.set_string ("Build", "variant", variant);
            build.set_string ("Build", "steam-key", steam_key);
            build.set_string ("Build", "mode", mode);
            return build;
        }

        private string build_path (ToolCollection collection, string name) {
            return Path.build_filename (records_path (collection.id),
                Checksum.compute_for_string (ChecksumType.SHA256, name));
        }

        private void save_build (ToolCollection collection, string name, KeyFile build,
            bool preserve_asset = false) throws Error {
            var path = build_path (collection, name);
            if (preserve_asset)
                build.set_string ("Build", "asset", value (read (path), "Build", "asset"));
            ToolStorageFiles.mkdir (Path.get_dirname (path));
            write (path, build);
        }

        internal void record_build (InstallJob job, string asset, bool removed) throws Error {
            var collection = collection_for_path (job.tool.group, job.install_location);
            if (collection == null)
                return;
            var map = read (mapping_path (collection));
            if (!owns_link (collection.root, map) || !available (map))
                return;
            var name = Path.get_basename (job.install_location);
            if (removed) {
                var path = build_path (collection, name);
                if (ToolStorageFiles.present (path) && FileUtils.unlink (path) != 0)
                    throw ToolStorageFiles.failure (path);
                sweep_collection_payloads (collection, map);
                return;
            }
            var manifest = Utils.VDF.CompatibilityToolLoader.try_from_paths (job.install_location, job.install_location);
            var build = build_record (name, job.tool.id, job.release.source_tag,
                job.release.upstream_release_id, job.selected_variant_identity (), manifest?.internal_title ?? "",
                job.mode == InstallJob.Mode.LATEST ? "latest" : job.mode == InstallJob.Mode.TINKER_GAME ? "tinkergame" : "versioned");
            build.set_string ("Build", "asset", asset);
            save_build (collection, name, build);
            sweep_collection_payloads (collection, map);
        }

        internal void deduplicate (ToolCollection collection, string staged, string asset, Cancellable cancellable) throws Error {
            var directories = Dir.open (state);
            string? name;
            while ((name = directories.read_name ()) != null) {
                if (!name.has_suffix (".collection") || name == collection.id + ".collection")
                    continue;
                var id = name.substring (0, name.length - ".collection".length);
                var map = read (mapping_file (id));
                var root = value (map, "Collection", "root");
                if (!owns_link (root, map) || !available (map) || !FileUtils.test (records_path (id), FileTest.IS_DIR))
                    continue;
                var records = Dir.open (records_path (id));
                string? entry;
                while ((entry = records.read_name ()) != null) {
                    var build = read (Path.build_filename (records_path (id), entry));
                    var leaf = value (build, "Build", "name");
                    if (valid_leaf (leaf) && value (build, "Build", "asset") == asset) {
                        var source = Path.build_filename (value (map, "Collection", "target"), leaf);
                        if (!FileUtils.test (source, FileTest.IS_DIR) || FileUtils.test (source, FileTest.IS_SYMLINK))
                            continue;
                        ToolStorageFiles.deduplicate (source, staged, cancellable);
                        return;
                    }
                }
            }
        }

        private static bool valid_leaf (string leaf) {
            return leaf != "" && leaf != "." && leaf != ".." && Path.get_basename (leaf) == leaf;
        }

        private Gee.List<KeyFile> missing_records (ToolCollection collection) throws Error {
            var list = new Gee.ArrayList<KeyFile> ();
            var folder = records_path (collection.id);
            if (!FileUtils.test (folder, FileTest.IS_DIR))
                return list;
            var entries = Dir.open (folder);
            string? entry;
            while ((entry = entries.read_name ()) != null) {
                var record = read (Path.build_filename (folder, entry));
                var name = value (record, "Build", "name");
                if (valid_leaf (name) && !ToolStorageFiles.present (Path.build_filename (collection.root, name)))
                    list.add (record);
            }
            return list;
        }

        public async string[] reinstall (ToolCollection collection, InstallationService service,
            Cancellable cancellable, bool install_builds = true) throws Error {
            Gee.List<KeyFile>? records = null;
            Error? failure = null;
            SourceFunc resume = reinstall.callback;
            new Thread<void> ("storage-build-records", () => {
                try {
                    if (!is_managed (collection))
                        throw new IOError.NOT_MOUNTED (_("Storage unavailable"));
                    records = missing_records (collection);
                } catch (Error e) {
                    failure = e;
                }
                Idle.add ((owned) resume);
            });
            yield;
            if (failure != null)
                throw (owned) failure;
            var results = new Gee.ArrayList<string> ();
            foreach (var build in (!) records) {
                cancellable.set_error_if_cancelled ();
                var name = value (build, "Build", "name");
                if (!valid_leaf (name))
                    continue;
                if (!install_builds) {
                    results.add (name);
                    continue;
                }
                var tag = value (build, "Build", "tag");
                var id = value (build, "Build", "tool");
                Models.Tool? tool = null;
                foreach (var group in collection.groups) {
                    tool = group.tools.first_match ((candidate) => candidate.id == id);
                    if (tool != null)
                        break;
                }
                var catalog = tool?.release_catalog;
                var release_id = value (build, "Build", "release");
                if ((tag == "" && release_id == "") || catalog == null || tool == null) {
                    results.add (_("%s — build unavailable").printf (name));
                    continue;
                }
                var lookup = yield catalog.find_recorded_release (tag, release_id, cancellable);
                if (!lookup.has_release) {
                    results.add (_("%s — build unavailable").printf (name));
                    continue;
                }
                var mode = value (build, "Build", "mode");
                var job = new InstallJob (lookup.require_release (), tool, mode == "latest" ? InstallJob.Mode.LATEST :
                    mode == "tinkergame" ? InstallJob.Mode.TINKER_GAME : InstallJob.Mode.VERSIONED,
                    Path.build_filename (collection.root, name));
                var variant = value (build, "Build", "variant");
                if (variant != "")
                    job.set_selected_variant (null, null, variant);
                job.recovery_steam_key = value (build, "Build", "steam-key");
                job.recovery_archive_digest = value (build, "Build", "asset");
                if (mode == "tinkergame")
                    job.recovery_steam_key = "";
                var code = yield service.install (job, false);
                results.add (_("%s — %s").printf (name, job.error_message ?? get_return_code_message (code)));
            }
            return results.to_array ();
        }
    }
}
