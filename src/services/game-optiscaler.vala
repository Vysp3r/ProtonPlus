namespace ProtonPlus.Services {
    using ProtonPlus.Models;

    public enum OptiScalerInstallStatus {
        NOT_INSTALLED,
        INSTALLED,
        MANAGE_EXISTING,
        RECOVERY_REQUIRED
    }

    public class OptiScalerSettings : Object {
        public string before { get; private set; }
        public string after { get; private set; }
        public string summary { get; private set; }

        public OptiScalerSettings (string before, string after, string summary) {
            this.before = before;
            this.after = after;
            this.summary = summary;
        }
    }

    internal class OptiScalerInstallation : Object {
        public string? release { get; private set; }
        public string directory { get; private set; }
        public string dll { get; private set; }
        internal string receipt_snapshot { get; private set; }

        internal OptiScalerInstallation (string? release, string directory, string dll, string receipt_snapshot) {
            this.release = release;
            this.directory = directory;
            this.dll = dll;
            this.receipt_snapshot = receipt_snapshot;
        }
    }

    public abstract class GameOptiScaler : Object {
        internal const string RELEASE = "v0.9.5";
        const string ASSET = "Optiscaler_0.9.5-final.20261116";
        const string SHA256 = "77e3ed76bed04e1fb32bacb5a72799ff172f3da22ed5231c0cf3e84fe6761662";
        const string RECEIPT = ".protonplus-optiscaler";
        const string STAGE = ".protonplus-optiscaler-stage";
        internal const string[] DLLS = { "dxgi", "winmm", "version", "dbghelp", "d3d12", "wininet", "winhttp" };
        const string[] DIRECTORIES = { "D3D12_Optiscaler", "Licenses" };
        const string[] PAYLOAD = {
            "OptiScaler.ini", "fakenvapi.ini",
            "D3D12_Optiscaler/D3D12Core.dll",
            "Licenses/DirectX_LICENSE.txt", "Licenses/FidelityFX_v1_LICENSE.md",
            "Licenses/FidelityFX_v2_LICENSE.md", "Licenses/XeSS_LICENSE.txt",
            "amd_fidelityfx_dx12.dll", "amd_fidelityfx_vk.dll",
            "amd_fidelityfx_framegeneration_dx12.dll", "amd_fidelityfx_framegeneration_vk.dll",
            "amd_fidelityfx_upscaler_dx12.dll", "amd_fidelityfx_upscaler_vk.dll",
            "dlssg_to_fsr3_amd_is_better.dll", "fakenvapi.dll",
            "libxell.dll", "libxess.dll", "libxess_dx11.dll", "libxess_fg.dll"
        };

        [CCode (cname = "flock", cheader_filename = "sys/file.h")]
        static extern int flock (int fd, int operation);

        protected Game game { get; private set; }

        protected GameOptiScaler (Game game) {
            this.game = game;
        }

        internal abstract string owner ();
        public abstract async OptiScalerSettings prepare_settings (string dll) throws Error;
        internal abstract async string read_settings (string? expected = null) throws Error;
        public abstract async void write_settings (string expected, string replacement, string dll, bool installing) throws Error;
        public abstract string restore_settings (string current, string before, string after, string dll) throws Error;
        protected virtual string? standalone_receipt_path () { return null; }

        public static bool has_receipt (string root) {
            return FileUtils.test (Path.build_filename (root, RECEIPT),
                FileTest.EXISTS | FileTest.IS_SYMLINK);
        }

        public static OptiScalerInstallStatus install_status (string root) {
            return status_for_receipt (Path.build_filename (root, RECEIPT), root);
        }

        internal static OptiScalerInstallStatus status_for_receipt (string path, string? root = null) {
            if (!FileUtils.test (path, FileTest.EXISTS | FileTest.IS_SYMLINK))
                return OptiScalerInstallStatus.NOT_INSTALLED;
            try {
                var receipt = read_receipt (path);
                if (receipt.get_integer ("install", "format") == 1) {
                    switch (receipt.get_string ("install", "phase")) {
                    case "installed":
                        var game_root = canonical_root (root ?? receipt.get_string ("install", "root"));
                        var directory = receipt_directory (receipt, game_root);
                        var dll = receipt.get_string ("install", "dll");
                        validate_dll (dll);
                        if (!regular (Path.build_filename (directory, dll + ".dll")))
                            break;
                        return OptiScalerInstallStatus.INSTALLED;
                    case "deployed":
                        // Older receipts used this phase for completed installs.
                        return OptiScalerInstallStatus.MANAGE_EXISTING;
                    }
                }
            } catch (Error error) {
                debug ("Could not read OptiScaler status: %s", error.message);
            }
            return OptiScalerInstallStatus.RECOVERY_REQUIRED;
        }

        static KeyFile read_receipt (string path) throws Error {
            var receipt = new KeyFile ();
            var contents = Utils.Filesystem.read_regular_text (path);
            receipt.load_from_data (contents, contents.length, KeyFileFlags.NONE);
            return receipt;
        }

        internal async OptiScalerInstallation read_installation () throws Error {
            var external_path = standalone_receipt_path ();
            var game_directory = game.installdir;
            var receipt_owner = owner ();
            OptiScalerInstallation? installation = null;
            yield run_files (() => {
                var path = external_path ?? Path.build_filename (game_directory, RECEIPT);
                var receipt = read_receipt (path);
                validate_receipt_owner (receipt, receipt_owner);
                var phase = receipt.get_string ("install", "phase");
                if (phase != "installed" && phase != "deployed")
                    throw new IOError.BUSY (_("The OptiScaler installation changed. Try again."));
                var recorded_root = external_path == null ? game_directory : receipt.get_string ("install", "root");
                var root = canonical_root (recorded_root);
                if (external_path != null && root != recorded_root)
                    throw new IOError.INVALID_DATA (_("The recorded shortcut installation directory changed."));
                var directory = receipt_directory (receipt, root);
                var dll = receipt.get_string ("install", "dll");
                validate_dll (dll);
                if (phase == "installed" && !regular (Path.build_filename (directory, dll + ".dll")))
                    throw new IOError.BUSY (_("The OptiScaler installation changed. Try again."));
                installation = new OptiScalerInstallation (
                    receipt.has_key ("install", "release") ? receipt.get_string ("install", "release") : null,
                    directory, dll, receipt.to_data ());
            });
            return (!) installation;
        }

        static void validate_receipt_owner (KeyFile receipt, string owner) throws Error {
            if (receipt.get_integer ("install", "format") != 1 || receipt.get_string ("install", "owner") != owner)
                throw new IOError.PERMISSION_DENIED (_("Use the launcher and profile that installed OptiScaler for this game."));
        }

        public async void install (owned string executable, string dll, OptiScalerSettings settings,
            Cancellable cancellable) throws Error {
            validate_dll (dll);
            var before = settings.before;
            var after = settings.after;
            var external_path = standalone_receipt_path ();
            if (!Path.is_absolute (executable))
                throw new IOError.INVALID_FILENAME (_("Choose a Windows executable on the local filesystem."));
            var root = canonical_root (external_path == null ? game.installdir : Path.get_dirname (executable));
            if (external_path != null)
                executable = Path.build_filename (root, Path.get_basename (executable));
            else if (executable.has_prefix (game.installdir + "/"))
                executable = root + executable.substring (game.installdir.length);
            var directory = executable_directory (root, executable);
            yield read_settings (before);
            var workspace = DirUtils.make_tmp ("protonplus-optiscaler-XXXXXX");
            try {
                var archive = Path.build_filename (workspace, ASSET + ".7z");
                string? detail;
                var url = "https://github.com/optiscaler/OptiScaler/releases/download/%s/%s.7z".printf (RELEASE, ASSET);
                if (!(yield Utils.Web.download (url, archive, cancellable, null, out detail))) {
                    cancellable.set_error_if_cancelled ();
                    throw new IOError.FAILED (detail ?? _("The OptiScaler download failed."));
                }
                yield run_files (() => {
                    if (digest (archive) != SHA256)
                        throw new IOError.INVALID_DATA (_("The OptiScaler download failed integrity verification."));
                });
                var payload = yield Utils.Filesystem.extract (workspace, ASSET, ".7z", cancellable, true);
                cancellable.set_error_if_cancelled ();
                if (payload == null)
                    throw new IOError.INVALID_DATA (_("The OptiScaler archive could not be extracted."));
                cancellable.set_error_if_cancelled ();

                var lock_fd = -1;
                var state_lock_fd = -1;
                try {
                    state_lock_fd = lock_receipt_directory (external_path, true);
                    lock_fd = lock_root (root);
                    check_current_game (root, external_path);
                    executable_directory (root, executable);
                    yield read_settings (before);
                    var receipt = new KeyFile ();
                    receipt.set_integer ("install", "format", 1);
                    receipt.set_string ("install", "owner", owner ());
                    receipt.set_string ("install", "release", RELEASE);
                    if (external_path != null)
                        receipt.set_string ("install", "root", root);
                    receipt.set_string ("install", "directory", directory == root ? "." : directory.substring (root.length + 1));
                    receipt.set_string ("install", "dll", dll);
                    receipt.set_string ("install", "before", before);
                    receipt.set_string ("install", "after", after);
                    var receipt_path = external_path ?? Path.build_filename (root, RECEIPT);
                    var activation_attempted = false;
                    try {
                        yield run_files (() => {
                            validate_directory (root, directory);
                            if (external_path != null && has_receipt (root))
                                throw new IOError.EXISTS (_("This game directory already has a ProtonPlus OptiScaler installation."));
                            stage_install (receipt, receipt_path, directory, (!) payload, dll);
                        });
                        yield check_processes (root, CompatibilityProcessOperationKind.INSTALL);
                        cancellable.set_error_if_cancelled ();
                        check_current_game (root, external_path);
                        yield read_settings (before);
                        yield run_files (() => {
                            validate_directory (root, directory);
                            promote_install (receipt, receipt_path, directory, dll);
                        });
                        check_current_game (root, external_path);
                        activation_attempted = true;
                        yield write_settings (before, after, dll, true);
                        yield run_files (() => {
                            validate_directory (root, directory);
                            save_phase (receipt, receipt_path, "installed");
                        });
                    } catch (Error install_error) {
                        if (receipt.has_key ("install", "phase") && exists (receipt_path)) {
                            try {
                                if (activation_attempted)
                                    yield read_settings (before);
                                yield run_files (() => {
                                    validate_directory (root, directory);
                                    clean_install (receipt, receipt_path, directory, dll);
                                    File.new_for_path (receipt_path).delete ();
                                });
                            } catch (Error rollback_error) {
                                throw new IOError.FAILED (_("%s\n\nUse Manage OptiScaler to recover this installation. %s")
                                    .printf (install_error.message, rollback_error.message));
                            }
                        }
                        throw install_error;
                    }
                } finally {
                    if (lock_fd >= 0)
                        Posix.close (lock_fd);
                    if (state_lock_fd >= 0)
                        Posix.close (state_lock_fd);
                }
            } finally {
                yield Utils.Filesystem.delete_directory (workspace);
            }
        }

        public async void remove (string? expected_receipt = null) throws Error {
            var external_path = standalone_receipt_path ();
            var recorded_root = external_path == null ? game.installdir
                : read_receipt ((!) external_path).get_string ("install", "root");
            var root = canonical_root (recorded_root);
            if (external_path != null && root != recorded_root)
                throw new IOError.INVALID_DATA (_("The recorded shortcut installation directory changed."));
            yield check_processes (root, CompatibilityProcessOperationKind.REMOVAL);
            var lock_fd = -1;
            var state_lock_fd = -1;
            try {
                state_lock_fd = lock_receipt_directory (external_path, false);
                lock_fd = lock_root (root);
                check_current_game (root, external_path);
                var path = external_path ?? Path.build_filename (root, RECEIPT);
                var receipt = read_receipt (path);
                validate_receipt_owner (receipt, owner ());
                if (expected_receipt != null && receipt.to_data () != expected_receipt)
                    throw new IOError.WRONG_ETAG (_("The OptiScaler installation changed. Try again."));
                if (external_path != null && receipt.get_string ("install", "root") != root)
                    throw new IOError.WRONG_ETAG (_("The recorded shortcut installation directory changed."));
                var directory = receipt_directory (receipt, root);
                var dll = receipt.get_string ("install", "dll");
                if (!(dll in DLLS))
                    throw new IOError.INVALID_DATA (_("The OptiScaler installation record is invalid."));

                var before = receipt.get_string ("install", "before");
                var after = receipt.get_string ("install", "after");
                var current = yield read_settings ();
                var phase = receipt.get_string ("install", "phase");
                if (phase == "deployed" || phase == "installed") {
                    var replacement = restore_settings (current, before, after, dll);
                    yield write_settings (current, replacement, dll, false);
                }
                yield run_files (() => {
                    validate_directory (root, directory);
                    clean_install (receipt, path, directory, dll);
                    File.new_for_path (path).delete ();
                });
            } finally {
                if (lock_fd >= 0)
                    Posix.close (lock_fd);
                if (state_lock_fd >= 0)
                    Posix.close (state_lock_fd);
            }
        }

        static string canonical_root (string path) throws Error {
            if (!Path.is_absolute (path))
                throw new IOError.NOT_FOUND (_("The game directory is unavailable."));
            var root = Posix.realpath (path);
            if (root == null || root == "/" || !FileUtils.test (root, FileTest.IS_DIR))
                throw new IOError.NOT_FOUND (_("The game directory is unavailable."));
            return root;
        }

        void check_current_game (string root, string? external_path) throws Error {
            if (canonical_root (external_path == null ? game.installdir : root) != root)
                throw new IOError.BUSY (_("The game's installation changed. Try again."));
        }

        static string receipt_directory (KeyFile receipt, string root) throws Error {
            var relative = receipt.get_string ("install", "directory");
            var directory = relative == "." ? root : Path.build_filename (root, relative);
            validate_directory (root, directory);
            return directory;
        }

        static int lock_receipt_directory (string? path, bool create) throws Error {
            if (path == null)
                return -1;
            var directory = Path.get_dirname (path);
            if (create && DirUtils.create_with_parents (directory, 0700) != 0)
                throw new IOError.FAILED (_("The OptiScaler state directory could not be created."));
            return lock_root (directory);
        }

        static void validate_directory (string root, string directory) throws Error {
            if ((directory != root && !directory.has_prefix (root + "/"))
                || Posix.realpath (directory) != directory || !FileUtils.test (directory, FileTest.IS_DIR))
                throw new IOError.INVALID_FILENAME (_("Choose a directory inside the game installation without symbolic links."));
        }

        static string executable_directory (string root, string executable) throws Error {
            var directory = Path.get_dirname (executable);
            validate_directory (root, directory);
            if (!is_supported_executable (executable))
                throw new IOError.INVALID_FILENAME (_("Choose the game's 64-bit Windows executable inside the installation."));
            return directory;
        }

        public static bool is_supported_executable (string executable) {
            if (!executable.ascii_down ().has_suffix (".exe"))
                return false;
            var fd = Posix.open (executable, Posix.O_RDONLY | Posix.O_NOFOLLOW | Posix.O_NONBLOCK | Posix.O_CLOEXEC);
            if (fd < 0)
                return false;
            try {
                Posix.Stat info;
                uint8 dos[64];
                if (Posix.fstat (fd, out info) != 0 || !Posix.S_ISREG (info.st_mode)
                    || Posix.pread (fd, dos, dos.length, 0) != dos.length || dos[0] != 'M' || dos[1] != 'Z')
                    return false;
                // e_lfanew points to the PE signature and COFF header.
                var offset = (uint32) dos[60] | ((uint32) dos[61] << 8)
                    | ((uint32) dos[62] << 16) | ((uint32) dos[63] << 24);
                uint8 pe[26];
                return offset >= dos.length && Posix.pread (fd, pe, pe.length, (Posix.off_t) offset) == pe.length
                    && pe[0] == 'P' && pe[1] == 'E' && pe[2] == 0 && pe[3] == 0
                    && pe[4] == 0x64 && pe[5] == 0x86 // IMAGE_FILE_MACHINE_AMD64
                    && (pe[22] & 0x02) != 0 && (pe[23] & 0x20) == 0 // Executable image, not a DLL.
                    && pe[24] == 0x0b && pe[25] == 0x02; // PE32+
            } finally {
                Posix.close (fd);
            }
        }

        public static string? unreal_shipping_executable (string launcher) {
            if (!Path.is_absolute (launcher) || !is_supported_executable (launcher))
                return null;
            var basename = Path.get_basename (launcher);
            var project = basename.substring (0, basename.length - ".exe".length);
            if (project == "" || project.ascii_down () == "engine")
                return null;
            var root = Posix.realpath (Path.get_dirname (launcher));
            if (root == null)
                return null;
            var directory = Path.build_filename (root, project, "Binaries", "Win64");
            var shipping = Path.build_filename (directory, project + "-Win64-Shipping.exe");
            return Posix.realpath (directory) == directory && is_supported_executable (shipping) ? shipping : null;
        }

        public static string? suggest_game_executable (string folder) {
            if (!Path.is_absolute (folder))
                return null;
            var root = Posix.realpath (folder);
            if (root == null || root == "/")
                return null;
            var unity = regular (Path.build_filename (root, "UnityPlayer.dll"));
            try {
                var entries = Dir.open (root);
                string? candidate = null;
                string? entry;
                while ((entry = entries.read_name ()) != null) {
                    if (!entry.ascii_down ().has_suffix (".exe"))
                        continue;
                    var executable = Path.build_filename (root, entry);
                    var match = unreal_shipping_executable (executable);
                    if (match == null && unity) {
                        var stem = entry.substring (0, entry.length - ".exe".length);
                        var data = Path.build_filename (root, stem + "_Data");
                        if (Posix.realpath (data) == data && FileUtils.test (data, FileTest.IS_DIR)
                            && is_supported_executable (executable))
                            match = executable;
                    }
                    if (match == null)
                        continue;
                    if (candidate != null)
                        return null;
                    candidate = match;
                }
                return candidate;
            } catch (FileError error) {
                return null;
            }
        }

        static int lock_root (string root) throws Error {
            var fd = Posix.open (root, Posix.O_RDONLY | Posix.O_DIRECTORY | Posix.O_NOFOLLOW | Posix.O_CLOEXEC);
            if (fd < 0)
                throw new IOError.FAILED (_("The game directory could not be opened."));
            if (flock (fd, 2 | 4) != 0) {
                Posix.close (fd);
                throw new IOError.BUSY (_("Another operation is using this game directory."));
            }
            return fd;
        }

        async void check_processes (string root, CompatibilityProcessOperationKind operation) throws Error {
            var launcher = game.launcher;
            var guard = new CompatibilityProcessGuard.for_package (Globals.IS_FLATPAK);
            var observed = yield guard.inspect (new CompatibilityProcessOperationContext (
                operation, root, launcher.family_id, launcher.instance_id,
                launcher.tool_target_family_id, launcher.tool_target_id, true));
            if (observed.status != CompatibilityProcessInspectionStatus.CLEAR)
                throw new IOError.BUSY (_("Close the game before managing OptiScaler."));
        }

        static bool regular (string path) {
            Posix.Stat info;
            return Posix.lstat (path, out info) == 0 && Posix.S_ISREG (info.st_mode);
        }

        static bool exists (string path) {
            Posix.Stat info;
            return Posix.lstat (path, out info) == 0 || Posix.errno != Posix.ENOENT;
        }

        static string digest (string path) throws Error {
            var fd = Posix.open (path, Posix.O_RDONLY | Posix.O_NOFOLLOW | Posix.O_NONBLOCK | Posix.O_CLOEXEC);
            if (fd < 0)
                throw new IOError.INVALID_DATA (_("Expected a regular OptiScaler file at %s.").printf (path));
            try {
                Posix.Stat info;
                if (Posix.fstat (fd, out info) != 0 || !Posix.S_ISREG (info.st_mode))
                    throw new IOError.INVALID_DATA (_("Expected a regular OptiScaler file at %s.").printf (path));
                var checksum = new Checksum (ChecksumType.SHA256);
                var buffer = new uint8[65536];
                ssize_t count;
                while ((count = Posix.read (fd, buffer, buffer.length)) > 0)
                    checksum.update (buffer, (size_t) count);
                if (count < 0)
                    throw new IOError.FAILED (_("Could not verify the OptiScaler file at %s.").printf (path));
                return checksum.get_string ();
            } finally {
                Posix.close (fd);
            }
        }

        static string[] files (string dll) {
            var result = new Gee.ArrayList<string> ();
            result.add_all_array (PAYLOAD);
            result.add (dll + ".dll");
            return result.to_array ();
        }

        static void validate_dll (string dll) throws Error {
            if (!(dll in DLLS))
                throw new IOError.INVALID_ARGUMENT (_("Choose a supported OptiScaler DLL name."));
        }

        static void check_collision (string directory, string name, bool allow_exact_directory = false) throws Error {
            var entries = Dir.open (directory);
            string? entry;
            while ((entry = entries.read_name ()) != null) {
                if (entry.ascii_down () != name.ascii_down ())
                    continue;
                if (allow_exact_directory && entry == name && Posix.realpath (Path.build_filename (directory, name))
                    == Path.build_filename (directory, name) && FileUtils.test (Path.build_filename (directory, name), FileTest.IS_DIR))
                    continue;
                throw new IOError.EXISTS (_("An existing file or folder blocks the OptiScaler installation. %s").printf (
                    Path.build_filename (directory, entry)));
            }
        }

        public static void stage_install (KeyFile receipt, string receipt_path, string directory, string payload, string dll) throws Error {
            validate_dll (dll);
            if (exists (receipt_path))
                throw new IOError.EXISTS (_("This game already has a ProtonPlus OptiScaler installation."));
            validate_payload_directories (payload);
            check_collision (directory, STAGE);
            check_collision (directory, "OptiScaler.dll");
            var created = new Gee.ArrayList<string> ();
            foreach (var name in DIRECTORIES) {
                check_collision (directory, name, true);
                if (!exists (Path.build_filename (directory, name)))
                    created.add (name);
            }
            foreach (var name in files (dll)) {
                var destination = Path.build_filename (directory, name);
                var parent = Path.get_dirname (destination);
                if (exists (parent))
                    check_collision (parent, Path.get_basename (name));
                var source = Path.build_filename (payload, name == dll + ".dll" ? "OptiScaler.dll" : name);
                receipt.set_string ("files", name, digest (source));
            }
            receipt.set_string_list ("install", "created", created.to_array ());
            save_phase (receipt, receipt_path, "preparing");
            var stage = Path.build_filename (directory, STAGE);
            if (DirUtils.create (stage, 0700) != 0)
                throw new IOError.FAILED (_("Could not create the OptiScaler staging directory."));
            foreach (var name in DIRECTORIES) {
                if (DirUtils.create (Path.build_filename (stage, name), 0700) != 0)
                    throw new IOError.FAILED (_("Could not prepare the OptiScaler files."));
            }
            foreach (var name in files (dll)) {
                var source = Path.build_filename (payload, name == dll + ".dll" ? "OptiScaler.dll" : name);
                File.new_for_path (source).copy (File.new_for_path (Path.build_filename (stage, name)),
                    FileCopyFlags.NOFOLLOW_SYMLINKS);
            }
        }

        public static void promote_install (KeyFile receipt, string receipt_path, string directory, string dll) throws Error {
            validate_dll (dll);
            var stage = Path.build_filename (directory, STAGE);
            validate_directory (directory, stage);
            save_phase (receipt, receipt_path, "publishing");
            foreach (var name in receipt.get_string_list ("install", "created")) {
                if (!(name in DIRECTORIES))
                    throw new IOError.INVALID_DATA (_("The OptiScaler installation record is invalid."));
                if (DirUtils.create (Path.build_filename (directory, name), 0755) != 0)
                    throw new IOError.FAILED (_("Could not create an OptiScaler destination directory."));
            }
            foreach (var name in files (dll)) {
                var destination = Path.build_filename (directory, name);
                validate_directory (directory, Path.get_dirname (destination));
                check_collision (Path.get_dirname (destination), Path.get_basename (destination));
                File.new_for_path (Path.build_filename (stage, name)).move (File.new_for_path (destination),
                    FileCopyFlags.NOFOLLOW_SYMLINKS | FileCopyFlags.NO_FALLBACK_FOR_MOVE);
            }
            save_phase (receipt, receipt_path, "deployed");
            clean_stage (stage, dll);
        }

        static void save_phase (KeyFile receipt, string path, string phase) throws Error {
            receipt.set_string ("install", "phase", phase);
            Utils.Filesystem.replace_text_durably (path, receipt.to_data ());
        }

        static void validate_payload_directories (string payload) throws Error {
            foreach (var name in DIRECTORIES) {
                var path = Path.build_filename (payload, name);
                validate_directory (payload, path);
                if (!FileUtils.test (path, FileTest.IS_DIR))
                    throw new IOError.INVALID_DATA (_("The OptiScaler archive layout is invalid."));
            }
        }

        public static void clean_install (KeyFile receipt, string receipt_path, string directory, string dll) throws Error {
            validate_dll (dll);
            var stage = Path.build_filename (directory, STAGE);
            var phase = receipt.get_string ("install", "phase");
            if (phase == "publishing")
                validate_directory (directory, stage);
            if (phase == "publishing" || phase == "deployed" || phase == "installed") {
                foreach (var name in files (dll)) {
                    var destination = Path.build_filename (directory, name);
                    if (!exists (destination) || (phase == "publishing" && exists (Path.build_filename (stage, name))))
                        continue;
                    validate_directory (directory, Path.get_dirname (destination));
                    if (regular (destination) && digest (destination) == receipt.get_string ("files", name))
                        File.new_for_path (destination).delete ();
                }
                foreach (var name in receipt.get_string_list ("install", "created")) {
                    if (name in DIRECTORIES)
                        DirUtils.remove (Path.build_filename (directory, name));
                }
            } else if (phase != "preparing" && phase != "cleaning") {
                throw new IOError.INVALID_DATA (_("The OptiScaler installation record is invalid."));
            }
            save_phase (receipt, receipt_path, "cleaning");
            clean_stage (stage, dll);
        }

        static void clean_stage (string stage, string dll) throws Error {
            if (!exists (stage))
                return;
            if (Posix.realpath (stage) != stage || !FileUtils.test (stage, FileTest.IS_DIR))
                throw new IOError.INVALID_DATA (_("The OptiScaler staging directory is invalid."));
            foreach (var name in files (dll)) {
                var path = Path.build_filename (stage, name);
                if (!exists (path))
                    continue;
                validate_directory (stage, Path.get_dirname (path));
                File.new_for_path (path).delete ();
            }
            foreach (var name in DIRECTORIES)
                DirUtils.remove (Path.build_filename (stage, name));
            if (DirUtils.remove (stage) != 0)
                throw new IOError.FAILED (_("The OptiScaler staging directory could not be cleared."));
        }

        internal delegate void FileOperation () throws Error;

        internal static async void run_files (owned FileOperation operation) throws Error {
            Error? failure = null;
            SourceFunc resume = run_files.callback;
            new Thread<void> ("optiscaler-files", () => {
                try {
                    operation ();
                } catch (Error error) {
                    failure = error;
                }
                Idle.add ((owned) resume);
            });
            yield;
            if (failure != null)
                throw (!) failure;
        }
    }
}
