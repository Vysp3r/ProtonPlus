namespace ProtonPlus.Services {
    public class LsfgVkProfile : Object {
        public string name { get; private set; }
        public int multiplier { get; private set; }
        public int flow_scale_percent { get; private set; }
        public bool performance_mode { get; private set; }
        public bool allow_half_precision { get; private set; }
        public string path { get; private set; }
        internal string? etag { get; set; }

        internal LsfgVkProfile (string name, string path, int multiplier, int flow_scale_percent,
            bool performance_mode, bool allow_half_precision) {
            this.name = name;
            this.multiplier = multiplier;
            this.flow_scale_percent = flow_scale_percent;
            this.performance_mode = performance_mode;
            this.allow_half_precision = allow_half_precision;
            this.path = path;
        }
    }

    public class LsfgVkProfileStore : Object {
        public string directory { get; private set; }
        public const int MIN_FLOW_SCALE_PERCENT = 10;
        private const string PROFILE_ATTRIBUTES = "standard::type,etag::value,unix::device,unix::inode";
        private LsfgVkProbeBackend backend;

        [CCode (cname = "flock", cheader_filename = "sys/file.h")]
        private static extern int flock (int fd, int operation);
        private const int LOCK_EXCLUSIVE = 2;
        private const int LOCK_NONBLOCKING = 4;

        public LsfgVkProfileStore (string? directory = null, LsfgVkProbeBackend? backend = null) {
            this.directory = directory ?? Path.build_filename (Environment.get_user_data_dir (), "ProtonPlus", "lsfg-vk-profiles");
            this.backend = backend ?? new LsfgVkSubprocessProbe ();
        }

        public bool owns_path (string? path) {
            if (path == null || Path.get_dirname (path) != directory)
                return false;
            var filename = Path.get_basename (path);
            return filename.has_suffix (".toml") && Uuid.string_is_valid (filename.substring (0, filename.length - 5));
        }

        public static bool valid_name (string name) {
            return name.length <= 160 && name.validate () && LaunchOptions.LsfgVkOptions.valid_profile (name) &&
                !Regex.match_simple ("[\\x00-\\x1f\\x7f]", name);
        }

        private static string serialize (LsfgVkProfile profile, bool legacy = false) {
            var encoded = Base64.encode (profile.name.data);
            var quoted = profile.name.replace ("\\", "\\\\").replace ("\"", "\\\"");
            var header = "# ProtonPlus %d %s".printf (profile.multiplier, encoded);
            if (!legacy)
                header += " %d %s %s".printf (profile.flow_scale_percent, profile.performance_mode.to_string (),
                    profile.allow_half_precision.to_string ());
            var contents = new StringBuilder (header + "\nversion = 2\n\n[global]\n");
            if (!legacy)
                contents.append_printf ("allow_fp16 = %s\n", profile.allow_half_precision.to_string ());
            contents.append_printf ("\n[[profile]]\nname = \"%s\"\nactive_in = []\nmultiplier = %d\n", quoted, profile.multiplier);
            if (!legacy) {
                // Write a TOML decimal independently of the user's locale.
                contents.append_printf ("flow_scale = %d.%02d\nperformance_mode = %s\n",
                    profile.flow_scale_percent / 100, profile.flow_scale_percent % 100, profile.performance_mode.to_string ());
            }
            return contents.str;
        }

        private static void validate_settings (string name, int multiplier, int flow_scale_percent) throws Error {
            if (!valid_name (name) || multiplier < 2 || multiplier > 4)
                throw new IOError.INVALID_ARGUMENT (_("Enter a valid profile name and a multiplier from 2 to 4."));
            if (flow_scale_percent < MIN_FLOW_SCALE_PERCENT || flow_scale_percent > 100)
                throw new IOError.INVALID_ARGUMENT (_("Enter a flow scale from 10 to 100 percent."));
        }

        private void check_directory () throws Error {
            var root = File.new_for_path (directory);
            if (root.query_file_type (FileQueryInfoFlags.NOFOLLOW_SYMLINKS) != FileType.DIRECTORY)
                throw new IOError.NOT_DIRECTORY (_("Could not open the lsfg-vk profile directory."));
        }

        public LsfgVkProfile create_profile (string name, int multiplier, int flow_scale_percent = 100,
            bool performance_mode = false, bool allow_half_precision = true) throws Error {
            validate_settings (name, multiplier, flow_scale_percent);
            if (DirUtils.create_with_parents (directory, 0700) != 0)
                throw new IOError.FAILED (_("Could not create the lsfg-vk profile directory."));
            check_directory ();
            var path = Path.build_filename (directory, Uuid.string_random () + ".toml");
            var profile = new LsfgVkProfile (name, path, multiplier, flow_scale_percent, performance_mode, allow_half_precision);
            Utils.Filesystem.replace_text_durably (path, serialize (profile));
            profile.etag = File.new_for_path (path).query_info (FileAttribute.ETAG_VALUE, FileQueryInfoFlags.NOFOLLOW_SYMLINKS).get_etag ();
            return profile;
        }

        public LsfgVkProfile edit_profile (LsfgVkProfile expected, int multiplier, int flow_scale_percent,
            bool performance_mode, bool allow_half_precision) throws Error {
            validate_settings (expected.name, multiplier, flow_scale_percent);
            var lock_fd = lock_changes ();
            try {
                var current = read_current_profile (expected);
                if (current.multiplier == multiplier && current.flow_scale_percent == flow_scale_percent &&
                    current.performance_mode == performance_mode && current.allow_half_precision == allow_half_precision)
                    return current;

                var updated = new LsfgVkProfile (current.name, current.path, multiplier, flow_scale_percent,
                    performance_mode, allow_half_precision);
                var contents = serialize (updated);
                string? etag;
                File.new_for_path (current.path).replace_contents (contents.data, current.etag, false,
                    FileCreateFlags.PRIVATE | FileCreateFlags.REPLACE_DESTINATION, out etag);
                updated.etag = etag;
                return updated;
            } catch (IOError.WRONG_ETAG error) {
                throw new IOError.WRONG_ETAG (_("This profile changed. Reopen it before saving."));
            } finally {
                Posix.close (lock_fd);
            }
        }

        public void delete_profile (LsfgVkProfile expected) throws Error {
            var lock_fd = lock_changes ();
            try {
                var current = read_current_profile (expected);
                File.new_for_path (current.path).delete ();
            } catch (IOError.WRONG_ETAG error) {
                throw new IOError.WRONG_ETAG (_("This profile changed. Reopen it before deleting."));
            } finally {
                Posix.close (lock_fd);
            }
        }

        private LsfgVkProfile read_current_profile (LsfgVkProfile expected) throws Error {
            if (!owns_path (expected.path))
                throw new IOError.INVALID_ARGUMENT (_("Only ProtonPlus lsfg-vk profiles can be changed here."));
            var current = read_profile (expected.path);
            // Local GIO etags can collide when two writes share a modification timestamp.
            if (current == null || current.etag == null || current.etag != expected.etag || current.name != expected.name ||
                current.multiplier != expected.multiplier || current.flow_scale_percent != expected.flow_scale_percent ||
                current.performance_mode != expected.performance_mode || current.allow_half_precision != expected.allow_half_precision)
                throw new IOError.WRONG_ETAG (_("This profile changed."));
            return current;
        }

        private int lock_changes () throws Error {
            // The profile files are replaced in place. Lock the directory so edits and deletes share a stable inode.
            var fd = Posix.open (directory, Posix.O_RDONLY | Posix.O_DIRECTORY | Posix.O_NOFOLLOW | Posix.O_CLOEXEC);
            if (fd < 0)
                throw new IOError.NOT_DIRECTORY (_("Could not open the lsfg-vk profile directory."));
            if (flock (fd, LOCK_EXCLUSIVE | LOCK_NONBLOCKING) != 0) {
                Posix.close (fd);
                throw new IOError.BUSY (_("Could not lock the lsfg-vk profile folder. Try again."));
            }
            return fd;
        }

        public Gee.List<LsfgVkProfile> list_profiles () throws Error {
            var profiles = new Gee.ArrayList<LsfgVkProfile> ();
            var root = File.new_for_path (directory);
            try {
                var info = root.query_info (FileAttribute.STANDARD_TYPE, FileQueryInfoFlags.NOFOLLOW_SYMLINKS);
                if (info.get_file_type () != FileType.DIRECTORY)
                    throw new IOError.NOT_DIRECTORY (_("Could not open the lsfg-vk profile directory."));
                var entries = root.enumerate_children ("standard::name,standard::type,standard::size", FileQueryInfoFlags.NOFOLLOW_SYMLINKS);
                FileInfo? entry;
                while ((entry = entries.next_file ()) != null) {
                    var path = entries.get_child (entry).get_path ();
                    if (entry.get_file_type () != FileType.REGULAR || entry.get_size () > 2048 || !owns_path (path))
                        continue;
                    try {
                        var profile = read_profile (path);
                        if (profile != null)
                            profiles.add (profile);
                    } catch (Error error) {
                        debug ("Could not read a managed lsfg-vk profile: %s", error.message);
                    }
                }
            } catch (IOError.NOT_FOUND error) {
                return profiles;
            }
            profiles.sort ((a, b) => a.name.collate (b.name));
            return profiles;
        }

        private static LsfgVkProfile? read_profile (string path) throws Error {
            var file = File.new_for_path (path);
            var initial = file.query_info (PROFILE_ATTRIBUTES, FileQueryInfoFlags.NOFOLLOW_SYMLINKS);
            if (initial.get_file_type () != FileType.REGULAR)
                return null;
            // Open the generated file only, with a bound on reads and no link traversal.
            var fd = Posix.open (path, Posix.O_RDONLY | Posix.O_NOFOLLOW | Posix.O_NONBLOCK | Posix.O_CLOEXEC);
            if (fd < 0)
                return null;
            var stream = new UnixInputStream (fd, true);
            Posix.Stat info;
            if (Posix.fstat (fd, out info) != 0 || !Posix.S_ISREG (info.st_mode) || info.st_size > 2048)
                return null;
            uint8[] bytes = new uint8[2049];
            size_t count;
            stream.read_all (bytes[0:2048], out count);
            if (count != info.st_size)
                return null;
            var latest = file.query_info (PROFILE_ATTRIBUTES, FileQueryInfoFlags.NOFOLLOW_SYMLINKS);
            if (latest.get_file_type () != FileType.REGULAR || latest.get_etag () != initial.get_etag () ||
                latest.get_attribute_uint64 (FileAttribute.UNIX_INODE) != info.st_ino ||
                latest.get_attribute_uint32 (FileAttribute.UNIX_DEVICE) != (uint32) info.st_dev)
                return null;
            var contents = (string) bytes;
            var header = contents.split ("\n", 2)[0].split (" ");
            bool legacy = header.length == 4;
            int multiplier = 0;
            if ((!legacy && header.length != 7) || header[0] != "#" || header[1] != "ProtonPlus" ||
                !int.try_parse (header[2], out multiplier) || multiplier < 2 || multiplier > 4)
                return null;
            int flow_scale_percent = 100;
            if (!legacy && (!int.try_parse (header[4], out flow_scale_percent) ||
                flow_scale_percent < MIN_FLOW_SCALE_PERCENT || flow_scale_percent > 100))
                return null;
            var decoded = Base64.decode (header[3]);
            decoded += 0;
            string name = (string) decoded;
            if (!valid_name (name))
                return null;
            var profile = new LsfgVkProfile (name, path, multiplier, flow_scale_percent,
                !legacy && header[5] == "true", legacy || header[6] == "true");
            profile.etag = latest.get_etag ();
            return serialize (profile, legacy) == contents ? profile : null;
        }

        public static string? flatpak_id (Models.Launcher launcher) {
            if (launcher.installation_type != Models.Launcher.InstallationTypes.FLATPAK)
                return null;
            if (launcher is Models.Launchers.Steam)
                return "com.valvesoftware.Steam";
            return (launcher is Models.Launchers.Lutris) ? "net.lutris.Lutris" : null;
        }

        public async bool can_read (Models.Launcher launcher, string path, Cancellable request) {
            var id = flatpak_id (launcher);
            if (id == null) {
                if (launcher.installation_type != Models.Launcher.InstallationTypes.SYSTEM)
                    return false;
                try {
                    var info = yield File.new_for_path (path).query_info_async ("standard::type,access::can-read",
                        FileQueryInfoFlags.NOFOLLOW_SYMLINKS, Priority.DEFAULT, request);
                    return info.get_file_type () == FileType.REGULAR && info.get_attribute_boolean (FileAttribute.ACCESS_CAN_READ);
                } catch (Error error) {
                    return false;
                }
            }
            var argv = host_flatpak_command ();
            argv += "run";
            argv += "--command=sh";
            argv += Utils.System.FLATPAK_RUNNER_PROBE_OPTION;
            argv += id;
            argv += "-c";
            argv += "test -f \"$1\" && test -r \"$1\" && printf readable || printf blocked";
            argv += "lsfg-vk-profile";
            argv += path;
            return (yield backend.inspect (argv, request)) == "readable";
        }

        public async bool grant_read_access (Models.Launcher launcher, Cancellable request) {
            var id = flatpak_id (launcher);
            if (id == null || !Path.is_absolute (directory) || directory.contains (":"))
                return false;
            var argv = host_flatpak_command ();
            argv += "override";
            argv += "--user";
            argv += "--filesystem=" + directory + ":ro";
            argv += id;
            return (yield backend.inspect (argv, request)) != null;
        }

        private static string[] host_flatpak_command () {
            return Globals.IS_FLATPAK ? new string[] { "flatpak-spawn", "--host", "--watch-bus", "flatpak" }
                : new string[] { "flatpak" };
        }
    }
}
