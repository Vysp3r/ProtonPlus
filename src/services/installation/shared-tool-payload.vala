namespace ProtonPlus.Services {
    // The launcher entry remains a directory. Only payload items are linked;
    // Steam and umu still read the manifests alongside their own entry point.
    internal class SharedToolPayload : Object {
        internal const string REFERENCE = ".protonplus-payload-reference";
        private const string OWNER = ".protonplus-shared-payload";
        private const string ARCHIVE = ".protonplus-payload-archive";
        private const string STAGE_PREFIX = ".protonplus-payload-";
        private const string STAGE_MARKER = ".protonplus-payload-staging";

        internal string source { get; private set; }
        internal string version { get; private set; }
        internal string digest { get; private set; }
        internal uint64 bytes { get; private set; }
        internal bool registered { get; private set; }

        private SharedToolPayload (string source, string version, string digest, uint64 bytes, bool registered) {
            this.source = source;
            this.version = version;
            this.digest = digest;
            this.bytes = bytes;
            this.registered = registered;
        }

        internal string path_in (string category) {
            return Path.build_filename (category, version + "-" + digest);
        }

        internal static bool supports (ToolCollection collection) {
            if (Path.get_dirname (collection.layout) != "proton")
                return false;
            foreach (var group in collection.groups) {
                var launcher = group.launcher;
                if (launcher.tool_target_family_id != Models.Launchers.Steam.FAMILY_ID &&
                    launcher.tool_target_family_id != Models.Launchers.Lutris.FAMILY_ID)
                    return false;
            }
            return true;
        }

        internal static bool is_private (string name) {
            return name == Utils.Metadata.FILENAME || name == "compatibilitytool.vdf" ||
                name == "toolmanifest.vdf" || name == "user_settings.py" ||
                name == "__pycache__" || name == REFERENCE || name == OWNER || name == ARCHIVE ||
                name == STAGE_MARKER;
        }

        internal static Gee.List<string> payload_names (string directory, bool root = true) throws Error {
            var names = new Gee.ArrayList<string> ();
            var dir = Dir.open (directory);
            string? name;
            while ((name = dir.read_name ()) != null)
                if (!root || !is_private (name))
                    names.add (name);
            names.sort ((left, right) => strcmp (left, right));
            return names;
        }

        private static bool regular (string path) {
            Posix.Stat info;
            return Posix.lstat (path, out info) == 0 && Posix.S_ISREG (info.st_mode);
        }

        private static bool real_directory (string path) {
            Posix.Stat info;
            return Posix.lstat (path, out info) == 0 && Posix.S_ISDIR (info.st_mode);
        }

        // Python recreates bytecode from source and ignores stale entries in
        // __pycache__ whose source no longer exists. Unknown entries and links
        // are ordinary payload data and remain part of the comparison.
        internal static bool generated_python_cache (string path) throws Error {
            if (Path.get_basename (path) != "__pycache__" || !real_directory (path))
                return false;
            var directory = Dir.open (path);
            var parent = Path.get_dirname (path);
            var pattern = /^(.*)\.cpython-[0-9]+(\.opt-[0-9]+)?\.pyc$/;
            string? name;
            while ((name = directory.read_name ()) != null) {
                MatchInfo match;
                if (!pattern.match (name, 0, out match))
                    return false;
                var module = Path.build_filename (parent, match.fetch (1) + ".py");
                if (ToolStorageFiles.present (module) && !regular (module))
                    return false;
                var file = Path.build_filename (path, name);
                if (!regular (file))
                    return false;
                var fd = Posix.open (file, Posix.O_RDONLY | Posix.O_NOFOLLOW | Posix.O_NONBLOCK | Posix.O_CLOEXEC);
                if (fd < 0)
                    return false;
                uint8[] header = new uint8[16];
                var count = Posix.read (fd, header, header.length);
                Posix.close (fd);
                if (count != header.length || header[2] != '\r' || header[3] != '\n')
                    return false;
            }
            return true;
        }

        private static bool valid_leaf (string name) {
            return Regex.match_simple ("^GE-Proton[0-9]+-[0-9]+-[a-f0-9]{64}$", name);
        }

        internal static string? pool_version (string leaf) {
            return valid_leaf (leaf) ? leaf.substring (0, leaf.length - 65) : null;
        }

        internal static bool supports_version (string provider, string tag) {
            return provider == "proton-ge" && Regex.match_simple ("^GE-Proton[0-9]+-[0-9]+$", tag);
        }

        internal static string? registered_version (string entry) throws Error {
            if (!real_directory (entry))
                return null;
            var target = reference (entry);
            return target == "" ? null : pool_version (Path.get_basename (target));
        }

        internal static string reference (string entry) throws Error {
            var marker = Path.build_filename (entry, REFERENCE);
            if (!ToolStorageFiles.present (marker))
                return "";
            var target = Utils.Filesystem.read_regular_text (marker);
            if (!Path.is_absolute (target) || Filename.canonicalize (target) != target ||
                !valid_leaf (Path.get_basename (target)))
                throw new IOError.INVALID_DATA (_("The shared storage record at %s is invalid.").printf (entry));
            return target;
        }

        internal static bool is_owned (string path) {
            var leaf = Path.get_basename (path);
            if (!valid_leaf (leaf) || !real_directory (path))
                return false;
            try {
                return Utils.Filesystem.read_regular_text (Path.build_filename (path, OWNER)) ==
                    leaf.substring (leaf.length - 64);
            } catch (Error e) {
                return false;
            }
        }

        internal static bool matches_archive (string path, string digest) throws Error {
            var marker = Path.build_filename (path, ARCHIVE);
            return !ToolStorageFiles.present (marker) || Utils.Filesystem.read_regular_text (marker) == digest;
        }

        internal static bool is_incomplete (string path) {
            var name = Path.get_basename (path);
            if (!name.has_prefix (STAGE_PREFIX) || !real_directory (path))
                return false;
            var token = name.substring (STAGE_PREFIX.length);
            if (!Uuid.string_is_valid (token))
                return false;
            try {
                var marker = Path.build_filename (path, STAGE_MARKER);
                if (ToolStorageFiles.present (marker))
                    return Utils.Filesystem.read_regular_text (marker) == token;
                var digest = Utils.Filesystem.read_regular_text (Path.build_filename (path, OWNER));
                return Regex.match_simple ("^[a-f0-9]{64}$", digest);
            } catch (Error e) {
                return false;
            }
        }

        internal static SharedToolPayload? inspect (string entry, string provider, string tag,
            Cancellable? cancellable = null, StorageMoveProgress? progress = null,
            Gee.Map<string, SharedToolPayload>? verified_pools = null) throws Error {
            if (!real_directory (entry))
                return null;
            var shared = reference (entry);
            if (shared != "") {
                if (!is_owned (shared))
                    throw new IOError.NOT_MOUNTED (_("Storage unavailable") + "\n" + shared);
                var leaf = Path.get_basename (shared);
                var digest = leaf.substring (leaf.length - 64);
                var names = payload_names (entry);
                if (names.size != payload_names (shared).size ||
                    names.any_match ((name) => ToolStorageFiles.link_target (Path.build_filename (entry, name)) !=
                        Path.build_filename (shared, name) || !ToolStorageFiles.present (Path.build_filename (shared, name))))
                    throw new IOError.INVALID_DATA (_("The shared launcher entry at %s has changed.").printf (entry));
                SharedToolPayload? payload = verified_pools == null ? null : verified_pools.get (shared);
                if (payload == null) {
                    uint64 bytes;
                    var fingerprint = ToolStorageFiles.payload_fingerprint (shared, false, out bytes, cancellable, progress);
                    payload = new SharedToolPayload (shared, leaf.substring (0, leaf.length - 65), fingerprint, bytes, true);
                    verified_pools?.set (shared, payload);
                }
                if (payload.digest != digest)
                    throw new IOError.INVALID_DATA (_("The shared payload at %s failed verification.").printf (shared));
                return payload;
            }

            // Start with the GE layout exercised in Steam and umu. Runtime
            // builds that generate or patch files in their own tree stay private.
            if (!supports_version (provider, tag) ||
                ToolStorageFiles.present (Path.build_filename (entry, OWNER)) ||
                ToolStorageFiles.present (Path.build_filename (entry, ARCHIVE)) ||
                ToolStorageFiles.present (Path.build_filename (entry, STAGE_MARKER)) ||
                ToolStorageFiles.present (Path.build_filename (entry, "steampipe_fixups.json")) ||
                ToolStorageFiles.present (Path.build_filename (entry, "dist")) ||
                !real_directory (Path.build_filename (entry, "files")) ||
                !real_directory (Path.build_filename (entry, "files", "share")) ||
                !real_directory (Path.build_filename (entry, "files", "share", "default_pfx")) ||
                !regular (Path.build_filename (entry, "files", "share", "default_pfx", "system.reg")) ||
                !regular (Path.build_filename (entry, "files", "share", "default_pfx", "user.reg")) ||
                !regular (Path.build_filename (entry, "proton")) ||
                !FileUtils.test (Path.build_filename (entry, "proton"), FileTest.IS_EXECUTABLE) ||
                !regular (Path.build_filename (entry, "toolmanifest.vdf")))
                return null;
            try {
                var version = Utils.Filesystem.read_regular_text (Path.build_filename (entry, "version"));
                if (!Regex.match_simple ("^[0-9]+ " + tag + "$", version.strip ()))
                    return null;
                uint64 bytes;
                var digest = ToolStorageFiles.payload_fingerprint (entry, false, out bytes, cancellable, progress);
                return new SharedToolPayload (entry, tag, digest, bytes, false);
            } catch (IOError.CANCELLED e) {
                throw e;
            } catch (Error e) {
                debug ("Keeping a private payload at %s: %s", entry, e.message);
                return null;
            }
        }

        // The caller holds the exclusive storage lease and owns this unpublished entry.
        // The source collection of a move remains intact throughout this work.
        internal void link_entry (string entry, string destination, Cancellable? cancellable = null,
            string archive_digest = "", StorageMoveProgress? progress = null) throws Error {
            var parent = Path.get_dirname (destination);
            if (Posix.realpath (parent) != parent)
                throw new IOError.INVALID_ARGUMENT (_("The storage destination contains a symbolic link."));
            Posix.Stat registration;
            if (Posix.lstat (entry, out registration) != 0 || !Posix.S_ISDIR (registration.st_mode) ||
                Posix.chmod (entry, registration.st_mode | 0700) != 0)
                throw ToolStorageFiles.failure (entry);
            if (source != destination && !ToolStorageFiles.present (destination)) {
                var token = Uuid.string_random ();
                var stage = Path.build_filename (parent, STAGE_PREFIX + token);
                if (DirUtils.create (stage, 0700) != 0)
                    throw ToolStorageFiles.failure (parent);
                try {
                    var marker = Path.build_filename (stage, STAGE_MARKER);
                    Utils.Filesystem.replace_text_durably (marker, token);
                    if (registered) {
                        ToolStorageFiles.fingerprint (source, progress, stage, null, null, null,
                            ToolStorageCopyMode.UNPUBLISHED_SHARED_PAYLOAD);
                        if (Posix.chmod (stage, 0700) != 0)
                            throw ToolStorageFiles.failure (stage);
                    } else {
                        Utils.Filesystem.replace_text_durably (Path.build_filename (stage, OWNER), digest);
                        if (archive_digest != "")
                            Utils.Filesystem.replace_text_durably (Path.build_filename (stage, ARCHIVE), archive_digest);
                        foreach (var name in payload_names (entry))
                            ToolStorageFiles.rename (Path.build_filename (entry, name), Path.build_filename (stage, name));
                    }
                    if (FileUtils.unlink (marker) != 0)
                        throw ToolStorageFiles.failure (marker);
                    uint64 unused;
                    if (ToolStorageFiles.payload_fingerprint (stage, true, out unused, cancellable, progress) != digest)
                        throw new IOError.INVALID_DATA (_("The shared payload at %s failed verification.").printf (destination));
                    ToolStorageFiles.rename (stage, destination);
                    ToolStorageFiles.sync (parent, progress);
                } catch (Error e) {
                    try {
                        ToolStorageFiles.delete_tree (stage);
                    } catch (Error cleanup_error) {
                        debug ("Shared payload staging cleanup postponed: %s", cleanup_error.message);
                    }
                    throw e;
                }
            } else {
                uint64 unused;
                if (!is_owned (destination) ||
                    ToolStorageFiles.payload_fingerprint (destination, false, out unused, cancellable, progress) != digest)
                    throw new IOError.INVALID_DATA (_("The shared payload at %s failed verification.").printf (destination));
                foreach (var name in payload_names (entry))
                    ToolStorageFiles.delete_tree (Path.build_filename (entry, name));
            }
            foreach (var name in payload_names (destination)) {
                var link = Path.build_filename (entry, name);
                if (registered && ToolStorageFiles.present (link))
                    ToolStorageFiles.delete_tree (link);
                if (Posix.symlink (Path.build_filename (destination, name), link) != 0)
                    throw ToolStorageFiles.failure (link);
            }
            Utils.Filesystem.replace_text_durably (Path.build_filename (entry, REFERENCE), destination);
            Posix.timespec[] times = { registration.st_atim, registration.st_mtim };
            if (Posix.chmod (entry, registration.st_mode & 07777) != 0 ||
                Posix.utimensat (-100, entry, times, 0) != 0)
                throw ToolStorageFiles.failure (entry);
            ToolStorageFiles.sync (entry, progress);
        }
    }
}
