namespace ProtonPlus.Services {
    using Models.Providers;

    // The launcher entry remains a directory. Only payload items are linked;
    // Steam and umu still read the manifests alongside their own entry point.
    internal class SharedToolPayload : Object {
        internal const string REFERENCE = ".protonplus-payload-reference";
        private const string OWNER = ".protonplus-shared-payload";
        private const string ARCHIVE = ".protonplus-payload-archive";
        private const string STAGE_PREFIX = ".protonplus-payload-";
        private const string STAGE_MARKER = ".protonplus-payload-staging";
        private const string LIBRARY_KEY = "pp1-dll-";
        private const string PROTON_KEY = "pp1-proton-";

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

        internal static bool is_library (string key) {
            return key.has_prefix (LIBRARY_KEY);
        }

        internal string access_path (string pool) {
            return is_library (version) ? pool : Path.build_filename (pool, "proton");
        }

        internal static bool supports (ToolCollection collection) {
            var category = Path.get_dirname (collection.layout);
            if (category != "proton" && category != "dxvk" && category != "vkd3d")
                return false;
            foreach (var group in collection.groups) {
                var family = group.launcher.tool_target_family_id;
                if (family != Models.Launchers.Lutris.FAMILY_ID &&
                    !(category == "proton" && family == Models.Launchers.Steam.FAMILY_ID) &&
                    !(category == "dxvk" && family == Models.Launchers.Bottles.FAMILY_ID))
                    return false;
            }
            return true;
        }

        internal SharedToolTemplate? pristine;
        private Posix.Stat verified_root;

        internal static SharedToolPayload? candidate (string pool, string key, string archive,
            string record, string identity) throws Error {
            var leaf = Path.get_basename (pool);
            if (pool_version (leaf) != key || !is_owned (pool) || !matches_archive (pool, archive))
                return null;
            var template = SharedToolTemplate.load (record, pool, identity, is_library (key));
            if (template == null)
                return null;
            var payload = new SharedToolPayload (pool, key, leaf.substring (leaf.length - 64), 0, true);
            payload.pristine = template;
            return payload;
        }

        internal void verify (Cancellable cancellable) throws Error {
            uint64 unused;
            cancellable.set_error_if_cancelled ();
            if (!is_owned (source) || Posix.lstat (source, out verified_root) != 0 ||
                ToolStorageFiles.payload_fingerprint (source, false, out unused, cancellable, null, true) != digest)
                throw new IOError.INVALID_DATA (_("The shared payload at %s failed verification.").printf (source));
        }

        internal static bool is_private (string name) {
            return name == Utils.Metadata.FILENAME || SharedToolTemplate.includes (name) ||
                name == "__pycache__" || name == REFERENCE || name == OWNER || name == ARCHIVE ||
                name == STAGE_MARKER;
        }

        internal static Gee.List<string> payload_names (string directory, bool root = true,
            bool require_sealed = false) throws Error {
            var names = new Gee.ArrayList<string> ();
            var dir = Dir.open (directory);
            string? name;
            while ((name = dir.read_name ()) != null) {
                if (!root || !is_private (name))
                    names.add (name);
                else if (require_sealed && name != OWNER && name != ARCHIVE)
                    throw new IOError.INVALID_DATA (_("The shared payload at %s failed verification.").printf (directory));
            }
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
            return Regex.match_simple ("^(GE-Proton[0-9]+-[0-9]+|pp1-(proton|dll)-[a-f0-9]{64})-[a-f0-9]{64}$", name);
        }

        internal static string? pool_version (string leaf) {
            return valid_leaf (leaf) ? leaf.substring (0, leaf.length - 65) : null;
        }

        internal static string? candidate_key (ProviderDefinition? definition, string tag) {
            if (definition == null || tag == "")
                return null;
            switch (definition.shared_payload_layout) {
            case SharedPayloadLayout.LEGACY_GE_PROTON:
                // Existing GE pools keep their names and contents.
                return Regex.match_simple ("^GE-Proton[0-9]+-[0-9]+$", tag) ? tag : null;
            case SharedPayloadLayout.PROTON:
            case SharedPayloadLayout.TRANSLATION_LIBRARIES:
                var key = Checksum.compute_for_string (ChecksumType.SHA256, definition.provider_id + "\n" + tag);
                return (definition.shared_payload_layout == SharedPayloadLayout.PROTON ? PROTON_KEY : LIBRARY_KEY) + key;
            default:
                return null;
            }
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
            Posix.Stat info;
            if (Posix.lstat (marker, out info) != 0) {
                if (Posix.errno == Posix.ENOENT)
                    return true; // Migrated pools predate per-archive receipts.
                throw ToolStorageFiles.failure (marker);
            }
            if (!Posix.S_ISREG (info.st_mode) || info.st_size != 64)
                return false;
            try {
                return Utils.Filesystem.read_regular_text (marker) == digest;
            } catch (IOError.INVALID_DATA e) {
                return false;
            }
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

        internal static SharedToolPayload? inspect (string entry, ProviderDefinition? definition, string tag,
            Cancellable? cancellable = null, StorageMoveProgress? progress = null,
            Gee.Map<string, SharedToolPayload>? verified_pools = null,
            Gee.Map<string, string>? source_digests = null) throws Error {
            if (!real_directory (entry))
                return null;
            var shared = reference (entry);
            if (shared != "") {
                if (!is_owned (shared))
                    throw new IOError.NOT_MOUNTED (_("Storage unavailable") + "\n" + shared);
                var leaf = Path.get_basename (shared);
                var digest = leaf.substring (leaf.length - 64);
                var names = payload_names (entry);
                var key = leaf.substring (0, leaf.length - 65);
                if (names.size != payload_names (shared).size ||
                    !matches_registration (entry, shared, key, names, cancellable))
                    throw new IOError.INVALID_DATA (_("The shared launcher entry at %s has changed.").printf (entry));
                SharedToolPayload? payload = verified_pools == null ? null : verified_pools.get (shared);
                if (payload == null) {
                    uint64 bytes;
                    var fingerprint = ToolStorageFiles.payload_fingerprint (shared, false, out bytes, cancellable, progress, true);
                    payload = new SharedToolPayload (shared, key, fingerprint, bytes, true);
                    verified_pools?.set (shared, payload);
                }
                if (payload.digest != digest)
                    throw new IOError.INVALID_DATA (_("The shared payload at %s failed verification.").printf (shared));
                return payload;
            }

            var key = candidate_key (definition, tag);
            if (key == null ||
                ToolStorageFiles.present (Path.build_filename (entry, OWNER)) ||
                ToolStorageFiles.present (Path.build_filename (entry, ARCHIVE)) ||
                ToolStorageFiles.present (Path.build_filename (entry, STAGE_MARKER)))
                return null;
            try {
                var compatible = is_library (key)
                    ? is_translation_library (entry, ((!) definition).category)
                    : is_proton_runtime (entry, tag);
                if (!compatible)
                    return null;
                uint64 bytes;
                var digest = ToolStorageFiles.payload_fingerprint (entry, false, out bytes, cancellable, progress, false, source_digests);
                return new SharedToolPayload (entry, key, digest, bytes, false);
            } catch (IOError.CANCELLED e) {
                throw e;
            } catch (Error e) {
                debug ("Keeping a private payload at %s: %s", entry, e.message);
                return null;
            }
        }

        private static bool matches_registration (string entry, string pool, string key, Gee.List<string> names,
            Cancellable? cancellable) throws Error {
            foreach (var name in names) {
                var local = Path.build_filename (entry, name);
                var shared = Path.build_filename (pool, name);
                if (!is_library (key) && name == "proton") {
                    // Older GE entries linked the script. Accept only the exact
                    // pool link and replace it on the next staged registration.
                    if (key.has_prefix ("GE-Proton") && ToolStorageFiles.link_target (local) == shared)
                        continue;
                    if (!regular (local) || !regular (shared) ||
                        ToolStorageFiles.digest (local, cancellable) != ToolStorageFiles.digest (shared, cancellable))
                        return false;
                } else if (!is_library (key) && name == "files" && real_directory (local)) {
                    if (!matches_prefix_layout (local, shared))
                        return false;
                } else if (ToolStorageFiles.link_target (local) != shared || !ToolStorageFiles.present (shared)) {
                    return false;
                }
            }
            return true;
        }

        // A migrated prefix is the only private subtree below files/. Validate
        // the complete projection before relocation so no extra files are lost.
        internal static bool has_private_prefix (string entry) {
            return real_directory (Path.build_filename (entry, "files"));
        }

        private static bool matches_prefix_layout (string local, string shared, bool share = false) throws Error {
            if (!real_directory (local) || !real_directory (shared))
                return false;
            var names = payload_names (shared, false);
            if (names.size != payload_names (local, false).size || !names.contains (share ? "default_pfx" : "share"))
                return false;
            foreach (var name in names) {
                var child = Path.build_filename (local, name);
                var target = Path.build_filename (shared, name);
                if (!share && name == "share") {
                    if (!matches_prefix_layout (child, target, true))
                        return false;
                } else if (share && name == "default_pfx") {
                    if (!real_directory (child))
                        return false;
                } else if (ToolStorageFiles.link_target (child) != target) {
                    return false;
                }
            }
            return true;
        }

        // Only replace the new entry's files link. The old entry and both
        // sealed pools remain untouched until the caller commits its journal.
        internal static void migrate_prefix (string original, string entry, StorageMoveProgress progress) throws Error {
            var source_pool = reference (original);
            var pool = reference (entry);
            var files = Path.build_filename (entry, "files");
            var old_files = Path.build_filename (original, "files");
            var prefix = Path.build_filename (old_files, "share", "default_pfx");
            var shared = Path.build_filename (pool, "files");
            var old_shared = Path.build_filename (source_pool, "files");
            if (!is_owned (pool) || !is_owned (source_pool) ||
                Posix.realpath (pool) != pool || Posix.realpath (source_pool) != source_pool ||
                ToolStorageFiles.link_target (files) != shared ||
                (!real_directory (old_files) && ToolStorageFiles.link_target (old_files) != old_shared) ||
                !real_directory (old_shared) || !real_directory (Path.build_filename (old_files, "share")) ||
                !real_directory (prefix))
                throw new IOError.INVALID_DATA (_("The shared launcher entry at %s has changed.").printf (original));
            if (FileUtils.unlink (files) != 0)
                throw ToolStorageFiles.failure (files);
            foreach (var level in new string[] { "files", "files/share" }) {
                var directory = Path.build_filename (entry, level);
                var runtime = Path.build_filename (pool, level);
                if (!real_directory (runtime) || DirUtils.create (directory, 0755) != 0)
                    throw ToolStorageFiles.failure (directory);
                foreach (var name in payload_names (runtime, false)) {
                    if (name == (level == "files" ? "share" : "default_pfx"))
                        continue;
                    var path = Path.build_filename (directory, name);
                    if (Posix.symlink (Path.build_filename (runtime, name), path) != 0)
                        throw ToolStorageFiles.failure (path);
                }
            }
            var target = Path.build_filename (files, "share", "default_pfx");
            if (DirUtils.create (target, 0700) != 0)
                throw ToolStorageFiles.failure (target);
            var mode = ToolStorageCopyMode.PRIVATE_PREFIX;
            var copied = ToolStorageFiles.fingerprint (prefix, progress, target, null, null, null, mode);
            if (copied != ToolStorageFiles.fingerprint (target, progress, null, null, null, null, mode) || !matches_prefix_layout (files, shared))
                throw new IOError.INVALID_DATA (_("The copied collection failed verification."));
            ToolStorageFiles.sync (Path.get_dirname (target), progress);
            ToolStorageFiles.sync (files, progress);
            ToolStorageFiles.sync (entry, progress);
        }

        private static bool is_proton_runtime (string entry, string tag) throws Error {
            // These layouts can generate or patch material in the runtime itself.
            if (ToolStorageFiles.present (Path.build_filename (entry, "steampipe_fixups.json")) ||
                ToolStorageFiles.present (Path.build_filename (entry, "dist")) ||
                !real_directory (Path.build_filename (entry, "files")) ||
                !real_directory (Path.build_filename (entry, "files", "share")) ||
                !real_directory (Path.build_filename (entry, "files", "share", "default_pfx")) ||
                !regular (Path.build_filename (entry, "files", "share", "default_pfx", "system.reg")) ||
                !regular (Path.build_filename (entry, "files", "share", "default_pfx", "user.reg")) ||
                !regular (Path.build_filename (entry, "proton")) ||
                !FileUtils.test (Path.build_filename (entry, "proton"), FileTest.IS_EXECUTABLE) ||
                !regular (Path.build_filename (entry, "toolmanifest.vdf")))
                return false;
            var version = Utils.Filesystem.read_regular_text (Path.build_filename (entry, "version"));
            var fields = version.strip ().split (" ", 2);
            return fields.length == 2 && Regex.match_simple ("^[0-9]+$", fields[0]) && fields[1] == tag;
        }

        private static bool is_translation_library (string entry, Category category) throws Error {
            bool has_library = false;
            var required = category == Category.DXVK ? "dxgi.dll" : "d3d12.dll";
            foreach (var name in payload_names (entry)) {
                var path = Path.build_filename (entry, name);
                if (Regex.match_simple ("^(x32|x64|x86|x86_64|aarch64|arm64|arm64ec|arm64x)$", name) && real_directory (path)) {
                    foreach (var library in payload_names (path, false)) {
                        if (!library.ascii_down ().has_suffix (".dll") || !regular (Path.build_filename (path, library)))
                            return false;
                        has_library |= library.ascii_down () == required;
                    }
                } else if (!regular (path) ||
                    (name != (category == Category.DXVK ? "setup_dxvk.sh" : "setup_vkd3d_proton.sh") &&
                    !Regex.match_simple ("^(README|LICENSE|COPYING|CHANGELOG)([-._][a-zA-Z0-9._-]+)?$", name))) {
                    return false;
                }
            }
            return has_library;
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
                    ToolStorageFiles.payload_fingerprint (destination, false, out unused, cancellable, progress, true) != digest)
                    throw new IOError.INVALID_DATA (_("The shared payload at %s failed verification.").printf (destination));
                foreach (var name in payload_names (entry))
                    ToolStorageFiles.delete_tree (Path.build_filename (entry, name));
            }
            register_entry (entry, destination, registration, cancellable, progress);
        }

        internal void link_verified (string entry, Cancellable cancellable) throws Error {
            cancellable.set_error_if_cancelled ();
            Posix.Stat current;
            if (Posix.lstat (source, out current) != 0 || current.st_dev != verified_root.st_dev ||
                current.st_ino != verified_root.st_ino || current.st_ctim.tv_sec != verified_root.st_ctim.tv_sec ||
                current.st_ctim.tv_nsec != verified_root.st_ctim.tv_nsec)
                throw new IOError.INVALID_DATA (_("The shared payload at %s failed verification.").printf (source));
            Posix.Stat registration;
            if (Posix.lstat (entry, out registration) != 0 || !Posix.S_ISDIR (registration.st_mode))
                throw ToolStorageFiles.failure (entry);
            register_entry (entry, source, registration, cancellable, null);
        }

        private void register_entry (string entry, string destination, Posix.Stat registration,
            Cancellable? cancellable, StorageMoveProgress? progress) throws Error {
            foreach (var name in payload_names (destination)) {
                cancellable?.set_error_if_cancelled ();
                var link = Path.build_filename (entry, name);
                if (registered && ToolStorageFiles.present (link))
                    ToolStorageFiles.delete_tree (link);
                var shared = Path.build_filename (destination, name);
                if (!is_library (version) && name == "proton") {
                    // Python resolves a symlinked main script before looking for
                    // imports. Keep user_settings.py discoverable in the launcher entry.
                    File.new_for_path (shared).copy (File.new_for_path (link),
                        FileCopyFlags.ALL_METADATA | FileCopyFlags.NOFOLLOW_SYMLINKS, cancellable);
                    ToolStorageFiles.sync (link, progress);
                } else if (Posix.symlink (shared, link) != 0) {
                    throw ToolStorageFiles.failure (link);
                }
            }
            cancellable?.set_error_if_cancelled ();
            Utils.Filesystem.replace_text_durably (Path.build_filename (entry, REFERENCE), destination);
            Posix.timespec[] times = { registration.st_atim, registration.st_mtim };
            if (Posix.chmod (entry, registration.st_mode & 07777) != 0 ||
                Posix.utimensat (-100, entry, times, 0) != 0)
                throw ToolStorageFiles.failure (entry);
            ToolStorageFiles.sync (entry, progress);
        }
    }
}
