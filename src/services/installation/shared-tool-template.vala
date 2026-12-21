namespace ProtonPlus.Services {
    // One atomic, checksummed record beside the local pool ownership receipt.
    // Only the extraction path can supply originals. Never read an installed entry.
    internal class SharedToolTemplate : Object {
        private const string[] FILES = { "compatibilitytool.vdf", "toolmanifest.vdf", "user_settings.py" };
        private KeyFile data = new KeyFile ();

        internal static bool includes (string name) {
            return name in FILES;
        }

        internal static string identity (InstallJob job, string archive) {
            var tool = (Models.Tools.ProviderTool) job.tool;
            var key = new Variant ("(sssssiis)", tool.provider_id, job.selected_variant_identity (),
                job.release.source_tag, job.release.upstream_release_id, archive,
                (int) tool.definition.shared_payload_layout, (int) job.archive_install_requirement,
                tool.definition.managed_steam_manifest ? "managed" : "standard");
            return Checksum.compute_for_string (ChecksumType.SHA256, key.print (false));
        }

        internal static SharedToolTemplate? capture (string entry, string identity, bool libraries) throws Error {
            var result = new SharedToolTemplate ();
            result.data.set_string ("Reuse", "identity", identity);
            foreach (var name in FILES) {
                var path = Path.build_filename (entry, name);
                Posix.Stat info;
                if (Posix.lstat (path, out info) != 0) {
                    if (Posix.errno != Posix.ENOENT || (!libraries && name != "user_settings.py"))
                        return null;
                    continue;
                }
                if (!Posix.S_ISREG (info.st_mode) || (int64) info.st_size > 1024 * 1024 ||
                    (info.st_mode & 07000) != 0 || (name != "user_settings.py" && info.st_size == 0))
                    return null;
                uint8[] bytes;
                FileUtils.get_data (path, out bytes);
                result.data.set_string (name, "contents", Base64.encode (bytes));
                result.data.set_integer (name, "mode", (int) info.st_mode & 0777);
                result.data.set_int64 (name, "mtime", info.st_mtim.tv_sec);
                result.data.set_int64 (name, "nsec", info.st_mtim.tv_nsec);
            }
            return result;
        }

        internal void save (string record, string pool) throws Error {
            var path = record + ".reuse-" + data.get_string ("Reuse", "identity");
            Posix.Stat info;
            if (Posix.lstat (path, out info) == 0 && !Posix.S_ISREG (info.st_mode))
                return;
            data.set_string ("Reuse", "pool", Path.get_basename (pool));
            var body = data.to_data ();
            Utils.Filesystem.replace_text_durably (path, "pp-template-1\n" +
                Checksum.compute_for_string (ChecksumType.SHA256, body) + "\n" + body);
        }

        // Only touch recognized local sidecars. An incomplete copy simply causes
        // a cache miss. Moving a pool must never depend on optional templates.
        internal static void copy_or_remove_records (string record, string pool, string? destination = null) throws Error {
            var directory = Dir.open (Path.get_dirname (record));
            var prefix = Path.get_basename (record) + ".reuse-";
            string? name;
            while ((name = directory.read_name ()) != null) {
                if (!name.has_prefix (prefix))
                    continue;
                var identity = name.substring (prefix.length);
                if (!Regex.match_simple ("^[0-9a-f]{64}$", identity, RegexCompileFlags.DOLLAR_ENDONLY))
                    continue;
                if (destination == null) {
                    FileUtils.unlink (record + ".reuse-" + identity);
                } else {
                    var template = load (record, pool, identity, SharedToolPayload.is_library (Path.get_basename (pool)));
                    template?.save (destination, pool);
                }
            }
        }

        internal static SharedToolTemplate? load (string record, string pool, string identity, bool libraries) throws Error {
            var path = record + ".reuse-" + identity;
            Posix.Stat info;
            if (Posix.lstat (path, out info) != 0) {
                if (Posix.errno == Posix.ENOENT)
                    return null;
                throw ToolStorageFiles.failure (path);
            }
            if (!Posix.S_ISREG (info.st_mode) || (int64) info.st_size > 5 * 1024 * 1024)
                return null;
            try {
                var parts = Utils.Filesystem.read_regular_text (path).split ("\n", 3);
                if (parts.length != 3 || parts[0] != "pp-template-1" ||
                    parts[1] != Checksum.compute_for_string (ChecksumType.SHA256, parts[2]))
                    return null;
                var result = new SharedToolTemplate ();
                var data = result.data;
                data.load_from_data (parts[2], parts[2].length, KeyFileFlags.NONE);
                if (data.get_string ("Reuse", "identity") != identity ||
                    data.get_string ("Reuse", "pool") != Path.get_basename (pool))
                    return null;
                foreach (var name in FILES) {
                    if (!data.has_group (name) && (libraries || name == "user_settings.py"))
                        continue;
                    var mode = data.get_integer (name, "mode");
                    var contents = data.get_string (name, "contents");
                    var ns = data.get_int64 (name, "nsec");
                    data.get_int64 (name, "mtime");
                    if (mode < 0 || mode > 0777 || ns < 0 || ns >= 1000000000 ||
                        (contents == "" && name != "user_settings.py") || Base64.encode (Base64.decode (contents)) != contents)
                        return null;
                }
                return result;
            } catch (FileError.ACCES e) {
                return null;
            } catch (KeyFileError e) {
                return null;
            } catch (IOError.INVALID_DATA e) {
                return null;
            }
        }

        internal void restore (string entry, Cancellable cancellable) throws Error {
            foreach (var name in FILES) {
                cancellable.set_error_if_cancelled ();
                if (!data.has_group (name))
                    continue;
                var path = Path.build_filename (entry, name);
                var bytes = Base64.decode (data.get_string (name, "contents"));
                if (bytes.length == 0)
                    FileUtils.set_contents (path, "");
                else
                    FileUtils.set_data (path, bytes);
                Posix.timespec time = { (time_t) data.get_int64 (name, "mtime"), (long) data.get_int64 (name, "nsec") };
                Posix.timespec[] times = { time, time };
                if (Posix.chmod (path, data.get_integer (name, "mode")) != 0 ||
                    Posix.utimensat (-100, path, times, Posix.AT_SYMLINK_NOFOLLOW) != 0)
                    throw ToolStorageFiles.failure (path);
            }
        }
    }
}
