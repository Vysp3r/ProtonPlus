namespace ProtonPlus.Services {
    using ProtonPlus.Models;

    public enum OptiScalerInstallStatus {
        NOT_INSTALLED,
        INSTALLED,
        MANAGE_EXISTING,
        RECOVERY_REQUIRED,
        UPDATE_RECOVERY_REQUIRED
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
        internal bool can_update { get; private set; }
        internal string receipt_snapshot { get; private set; }

        internal OptiScalerInstallation (string? release, string directory, string dll, bool can_update, string receipt_snapshot) {
            this.release = release;
            this.directory = directory;
            this.dll = dll;
            this.can_update = can_update;
            this.receipt_snapshot = receipt_snapshot;
        }
    }

    public abstract class GameOptiScaler : Object {
        internal const string RELEASE = "v0.9.5";
        const string ASSET = "Optiscaler_0.9.5-final.20261116";
        const string SHA256 = "77e3ed76bed04e1fb32bacb5a72799ff172f3da22ed5231c0cf3e84fe6761662";
        const string RECEIPT = ".protonplus-optiscaler";
        const string STAGE = ".protonplus-optiscaler-stage";
        const string UPDATE_STAGE = ".protonplus-optiscaler-update";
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
        const string[] NESTED_DIRECTORIES = { "Licenses", "OptiScaler", "OptiScaler/D3D12_OptiScaler" };
        const string[] NESTED_PAYLOAD = {
            "OptiScaler.ini",
            "Licenses/DirectX_LICENSE.txt", "Licenses/FidelityFX_v1_LICENSE.md",
            "Licenses/FidelityFX_v2_LICENSE.md", "Licenses/XeSS_LICENSE.txt",
            "OptiScaler/D3D12_OptiScaler/D3D12Core.dll",
            "OptiScaler/amd_fidelityfx_framegeneration_dx12.dll",
            "OptiScaler/amd_fidelityfx_framegeneration_vk.dll",
            "OptiScaler/amd_fidelityfx_loader_dx12.dll", "OptiScaler/amd_fidelityfx_loader_vk.dll",
            "OptiScaler/amd_fidelityfx_upscaler_dx12.dll", "OptiScaler/amd_fidelityfx_upscaler_vk.dll",
            "OptiScaler/dlssg_to_fsr3_amd_is_better.dll",
            "OptiScaler/libxell.dll", "OptiScaler/libxess.dll", "OptiScaler/libxess_dx11.dll", "OptiScaler/libxess_fg.dll"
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
                    case "update-preparing":
                    case "updating":
                    case "update-committed":
                        return OptiScalerInstallStatus.UPDATE_RECOVERY_REQUIRED;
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
                    directory, dll, phase == "installed", receipt.to_data ());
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

        internal async void update (OptiScalerInstallation installation, OptiScalerRelease latest,
            Cancellable cancellable) throws Error {
            if (!installation.can_update || installation.release == null ||
                !OptiScalerRelease.is_newer (latest.tag, installation.release))
                throw new IOError.INVALID_ARGUMENT (_("The OptiScaler installation changed. Try again."));
            var external_path = standalone_receipt_path ();
            var root = canonical_root (external_path == null ? game.installdir : installation.directory);
            var path = external_path ?? Path.build_filename (root, RECEIPT);
            yield read_settings ();
            var workspace = DirUtils.make_tmp ("protonplus-optiscaler-XXXXXX");
            try {
                var asset = latest.asset;
                var archive = Path.build_filename (workspace, asset.name);
                string? detail;
                if (!(yield Utils.Web.download (asset.download_url, archive, cancellable, null, out detail))) {
                    cancellable.set_error_if_cancelled ();
                    throw new IOError.FAILED (detail ?? _("The OptiScaler download failed."));
                }
                yield run_files (() => {
                    Posix.Stat info;
                    if (Posix.lstat (archive, out info) != 0 || info.st_size != asset.download_size ||
                        "sha256:" + digest (archive) != asset.digest)
                        throw new IOError.INVALID_DATA (_("The OptiScaler download failed integrity verification."));
                });
                var payload = yield Utils.Filesystem.extract (workspace,
                    asset.name.substring (0, asset.name.length - ".7z".length), ".7z", cancellable, true);
                cancellable.set_error_if_cancelled ();
                if (payload == null)
                    throw new IOError.INVALID_DATA (_("The OptiScaler archive could not be extracted."));

                var state_lock = -1;
                var root_lock = -1;
                try {
                    state_lock = lock_receipt_directory (external_path, false);
                    root_lock = lock_root (root);
                    check_current_game (root, external_path);
                    var receipt = read_receipt (path);
                    validate_receipt_owner (receipt, owner ());
                    if (receipt.to_data () != installation.receipt_snapshot ||
                        receipt.get_string ("install", "phase") != "installed" ||
                        (external_path != null && receipt.get_string ("install", "root") != root))
                        throw new IOError.WRONG_ETAG (_("The OptiScaler installation changed. Try again."));
                    var directory = receipt_directory (receipt, root);
                    if (directory != installation.directory)
                        throw new IOError.WRONG_ETAG (_("The OptiScaler installation changed. Try again."));
                    try {
                        yield run_files (() => stage_update (receipt, path, directory, (!) payload, installation.dll));
                        yield check_processes (root, CompatibilityProcessOperationKind.UPDATE);
                        cancellable.set_error_if_cancelled ();
                        check_current_game (root, external_path);
                        yield read_settings ();
                        yield run_files (() => {
                            validate_directory (root, directory);
                            promote_update (receipt, path, directory, installation.dll, latest.tag);
                        });
                    } catch (Error update_error) {
                        try {
                            yield run_files (() => {
                                var saved = read_receipt (path);
                                if (is_update_phase (saved.get_string ("install", "phase"))) {
                                    validate_directory (root, directory);
                                    recover_update_files (saved, path, directory, installation.dll);
                                }
                            });
                        } catch (Error recovery_error) {
                            throw new IOError.FAILED (_("%s\n\nRecover the OptiScaler update before trying again. %s")
                                .printf (update_error.message, recovery_error.message));
                        }
                        throw update_error;
                    }
                } finally {
                    if (root_lock >= 0)
                        Posix.close (root_lock);
                    if (state_lock >= 0)
                        Posix.close (state_lock);
                }
            } finally {
                yield Utils.Filesystem.delete_directory (workspace);
            }
        }

        static bool is_update_phase (string phase) {
            return phase == "update-preparing" || phase == "updating" || phase == "update-committed";
        }

        public async void remove (string? expected_receipt = null, bool recover_update = false) throws Error {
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

                var phase = receipt.get_string ("install", "phase");
                if (recover_update || is_update_phase (phase)) {
                    if (!recover_update || !is_update_phase (phase))
                        throw new IOError.WRONG_ETAG (_("The OptiScaler installation changed. Try again."));
                    yield read_settings ();
                    yield run_files (() => {
                        validate_directory (root, directory);
                        recover_update_files (receipt, path, directory, dll);
                    });
                    return;
                }
                var before = receipt.get_string ("install", "before");
                var after = receipt.get_string ("install", "after");
                var current = yield read_settings ();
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

        static string[] managed_files (string dll) {
            var names = new Gee.ArrayList<string>.wrap (files (dll));
            foreach (var name in NESTED_PAYLOAD) {
                if (!(name in PAYLOAD))
                    names.add (name);
            }
            return names.to_array ();
        }

        static bool managed_directory (string name) {
            return name in DIRECTORIES || name in NESTED_DIRECTORIES;
        }

        static bool settings_file (string name) {
            return name == "OptiScaler.ini" || name == "fakenvapi.ini";
        }

        static void validate_dll (string dll) throws Error {
            if (!(dll in DLLS))
                throw new IOError.INVALID_ARGUMENT (_("Choose a supported OptiScaler DLL name."));
        }

        static void check_collision (string directory, string name, bool allow_exact_directory = false,
            bool allow_exact_regular = false) throws Error {
            var entries = Dir.open (directory);
            string? entry;
            while ((entry = entries.read_name ()) != null) {
                if (entry.ascii_down () != name.ascii_down ())
                    continue;
                if (allow_exact_directory && entry == name && Posix.realpath (Path.build_filename (directory, name))
                    == Path.build_filename (directory, name) && FileUtils.test (Path.build_filename (directory, name), FileTest.IS_DIR))
                    continue;
                if (allow_exact_regular && entry == name && regular (Path.build_filename (directory, name)))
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
                    check_collision (parent, Path.get_basename (name), false, settings_file (name));
                var source = Path.build_filename (payload, name == dll + ".dll" ? "OptiScaler.dll" : name);
                var hash = digest (source);
                // A previous removal may have kept a user-edited INI. Leave it outside this receipt's ownership.
                if (!settings_file (name) || !regular (destination))
                    receipt.set_string ("files", name, hash);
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
                if (!receipt.has_key ("files", name))
                    continue;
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
                if (!receipt.has_key ("files", name))
                    continue;
                var destination = Path.build_filename (directory, name);
                validate_directory (directory, Path.get_dirname (destination));
                check_collision (Path.get_dirname (destination), Path.get_basename (destination));
                File.new_for_path (Path.build_filename (stage, name)).move (File.new_for_path (destination),
                    FileCopyFlags.NOFOLLOW_SYMLINKS | FileCopyFlags.NO_FALLBACK_FOR_MOVE);
            }
            save_phase (receipt, receipt_path, "deployed");
            clean_stage (stage, dll);
        }

        public static void stage_update (KeyFile receipt, string receipt_path, string directory,
            string payload, string dll) throws Error {
            validate_dll (dll);
            check_collision (directory, UPDATE_STAGE);
            var nested = exists (Path.build_filename (payload, "OptiScaler"));
            var next_directories = nested ? NESTED_DIRECTORIES : DIRECTORIES;
            var next_files = new Gee.HashMap<string, string> ();
            foreach (var name in nested ? NESTED_PAYLOAD : PAYLOAD)
                next_files[name] = name;
            next_files[dll + ".dll"] = "OptiScaler.dll";

            var created = new Gee.ArrayList<string> ();
            var keep = new Gee.ArrayList<string> ();
            foreach (var name in next_directories) {
                var path = Path.build_filename (directory, name);
                var parent = Path.get_dirname (path);
                if (exists (parent))
                    check_collision (parent, Path.get_basename (path), true);
                if (!exists (path))
                    created.add (name);
            }

            foreach (var name in managed_files (dll)) {
                var path = Path.build_filename (directory, name);
                var parent = Path.get_dirname (path);
                var owned = receipt.has_key ("files", name);
                var installing = next_files.has_key (name);
                if (!owned && !installing)
                    continue;
                if (exists (parent)) {
                    validate_directory (directory, parent);
                    check_collision (parent, Path.get_basename (path), false, owned || settings_file (name));
                }
                if (installing) {
                    var source = Path.build_filename (payload, next_files[name]);
                    validate_directory (payload, Path.get_dirname (source));
                    receipt.set_string ("update-new", name, digest (source));
                }
                if (!exists (path))
                    continue;
                var previous = owned ? receipt.get_string ("files", name) : null;
                var actual = digest (path);
                if ((installing && settings_file (name)) ||
                    (name == "fakenvapi.ini" && actual != previous)) {
                    if (installing) {
                        receipt.remove_key ("update-new", name);
                        if (previous != null)
                            keep.add (name);
                    }
                } else if (previous != null && actual == previous) {
                    receipt.set_string ("update-old", name, previous);
                } else {
                    throw new IOError.BUSY (_("An OptiScaler file was modified. Move it aside before updating. %s").printf (path));
                }
            }
            receipt.set_string_list ("update", "created", created.to_array ());
            receipt.set_string_list ("update", "published-directories", {});
            receipt.set_string_list ("update", "keep", keep.to_array ());
            save_phase (receipt, receipt_path, "update-preparing");

            var stage = Path.build_filename (directory, UPDATE_STAGE);
            if (DirUtils.create (stage, 0700) != 0)
                throw new IOError.FAILED (_("Could not create the OptiScaler staging directory."));
            foreach (var side in new string[] { "new", "old" }) {
                var tree = Path.build_filename (stage, side);
                foreach (var subdirectory in new string[] { "Licenses", "D3D12_Optiscaler", "OptiScaler/D3D12_OptiScaler" }) {
                    if (DirUtils.create_with_parents (Path.build_filename (tree, subdirectory), 0700) != 0)
                        throw new IOError.FAILED (_("Could not prepare the OptiScaler files."));
                }
            }
            foreach (var name in managed_files (dll)) {
                if (receipt.has_key ("update-new", name))
                    File.new_for_path (Path.build_filename (payload, next_files[name])).copy (
                        File.new_for_path (Path.build_filename (stage, "new", name)), FileCopyFlags.NOFOLLOW_SYMLINKS);
            }
        }

        public static void promote_update (KeyFile receipt, string receipt_path, string directory,
            string dll, string release) throws Error {
            validate_dll (dll);
            var stage = Path.build_filename (directory, UPDATE_STAGE);
            var created = receipt.get_string_list ("update", "created");
            var keep = receipt.get_string_list ("update", "keep");
            validate_directory (directory, stage);
            // The receipt describes all planned moves before the first file leaves the game directory.
            save_phase (receipt, receipt_path, "updating");
            foreach (var name in managed_files (dll)) {
                if (!receipt.has_key ("update-old", name))
                    continue;
                var path = Path.build_filename (directory, name);
                validate_directory (directory, Path.get_dirname (path));
                if (digest (path) != receipt.get_string ("update-old", name))
                    throw new IOError.BUSY (_("The OptiScaler installation changed. Try again."));
                move_update_file (path, Path.build_filename (stage, "old", name), stage);
            }
            var published_directories = new Gee.ArrayList<string> ();
            foreach (var name in created) {
                if (!managed_directory (name))
                    throw new IOError.INVALID_DATA (_("The OptiScaler installation record is invalid."));
                var path = Path.build_filename (directory, name);
                var parent = Path.get_dirname (path);
                validate_directory (directory, parent);
                check_collision (parent, Path.get_basename (path));
                if (DirUtils.create (path, 0755) != 0)
                    throw new IOError.FAILED (_("Could not create an OptiScaler destination directory."));
                published_directories.add (name);
                receipt.set_string_list ("update", "published-directories", published_directories.to_array ());
                save_phase (receipt, receipt_path, "updating");
            }
            foreach (var name in managed_files (dll)) {
                if (!receipt.has_key ("update-new", name))
                    continue;
                var staged = Path.build_filename (stage, "new", name);
                validate_directory (stage, Path.get_dirname (staged));
                if (digest (staged) != receipt.get_string ("update-new", name))
                    throw new IOError.INVALID_DATA (_("The OptiScaler download failed integrity verification."));
                move_update_file (staged, Path.build_filename (directory, name), directory);
            }
            foreach (var name in managed_files (dll)) {
                if (receipt.has_key ("update-new", name))
                    receipt.set_string ("files", name, receipt.get_string ("update-new", name));
                else if (!(name in keep) && receipt.has_key ("files", name))
                    receipt.remove_key ("files", name);
            }
            var owned_directories = new Gee.ArrayList<string>.wrap (receipt.get_string_list ("install", "created"));
            foreach (var name in created) {
                if (!owned_directories.contains (name))
                    owned_directories.add (name);
            }
            receipt.set_string_list ("install", "created", owned_directories.to_array ());
            receipt.set_string ("install", "release", release);
            save_phase (receipt, receipt_path, "update-committed");
            recover_update_files (receipt, receipt_path, directory, dll);
        }

        static void move_update_file (string source, string destination, string root) throws Error {
            var parent = Path.get_dirname (destination);
            validate_directory (root, parent);
            check_collision (parent, Path.get_basename (destination));
            File.new_for_path (source).move (File.new_for_path (destination),
                FileCopyFlags.NOFOLLOW_SYMLINKS | FileCopyFlags.NO_FALLBACK_FOR_MOVE);
        }

        public static void recover_update_files (KeyFile receipt, string receipt_path, string directory, string dll) throws Error {
            validate_dll (dll);
            var stage = Path.build_filename (directory, UPDATE_STAGE);
            if (exists (stage))
                validate_directory (directory, stage);
            if (receipt.get_string ("install", "phase") == "updating") {
                validate_directory (stage, Path.build_filename (stage, "new"));
                validate_directory (stage, Path.build_filename (stage, "old"));
                foreach (var name in managed_files (dll)) {
                    var changed = receipt.has_key ("update-new", name);
                    var had_original = receipt.has_key ("update-old", name);
                    if (!changed && !had_original)
                        continue;
                    var path = Path.build_filename (directory, name);
                    var staged = Path.build_filename (stage, "new", name);
                    var backup = Path.build_filename (stage, "old", name);
                    if (changed)
                        validate_directory (stage, Path.get_dirname (staged));
                    if (had_original) {
                        validate_directory (stage, Path.get_dirname (backup));
                        if (!exists (backup)) {
                            if (!exists (path))
                                throw new IOError.INVALID_DATA (_("The OptiScaler update backup could not be verified."));
                            continue;
                        }
                    }
                    // A missing staged copy plus a matching destination identifies a promoted file.
                    // Move it back into staging so another recovery pass can distinguish it from the old file.
                    if (changed && !exists (staged) && exists (path)) {
                        validate_directory (directory, Path.get_dirname (path));
                        if (regular (path) && digest (path) == receipt.get_string ("update-new", name))
                            move_update_file (path, staged, stage);
                    }
                    if (had_original) {
                        if (digest (backup) != receipt.get_string ("update-old", name))
                            throw new IOError.INVALID_DATA (_("The OptiScaler update backup could not be verified."));
                        move_update_file (backup, path, directory);
                    }
                }
                var created = receipt.get_string_list ("update", "published-directories");
                for (var i = created.length - 1; i >= 0; i--) {
                    if (managed_directory (created[i])) {
                        var path = Path.build_filename (directory, created[i]);
                        if (Posix.realpath (path) == path)
                            DirUtils.remove (path);
                    }
                }
                // Once rollback is complete, an interrupted staging cleanup can be repeated independently.
                save_phase (receipt, receipt_path, "update-preparing");
            }
            clean_stage (Path.build_filename (stage, "new"), dll, true);
            clean_stage (Path.build_filename (stage, "old"), dll, true);
            if (exists (stage) && DirUtils.remove (stage) != 0)
                throw new IOError.FAILED (_("The OptiScaler staging directory could not be cleared."));
            foreach (var group in new string[] { "update", "update-new", "update-old" }) {
                if (receipt.has_group (group))
                    receipt.remove_group (group);
            }
            save_phase (receipt, receipt_path, "installed");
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
                foreach (var name in managed_files (dll)) {
                    if (!receipt.has_key ("files", name))
                        continue;
                    var destination = Path.build_filename (directory, name);
                    if (!exists (destination) || (phase == "publishing" && exists (Path.build_filename (stage, name))))
                        continue;
                    validate_directory (directory, Path.get_dirname (destination));
                    if (regular (destination) && digest (destination) == receipt.get_string ("files", name))
                        File.new_for_path (destination).delete ();
                }
                var created = receipt.get_string_list ("install", "created");
                for (var i = created.length - 1; i >= 0; i--) {
                    if (managed_directory (created[i])) {
                        var path = Path.build_filename (directory, created[i]);
                        if (Posix.realpath (path) == path)
                            DirUtils.remove (path);
                    }
                }
            } else if (phase != "preparing" && phase != "cleaning") {
                throw new IOError.INVALID_DATA (_("The OptiScaler installation record is invalid."));
            }
            save_phase (receipt, receipt_path, "cleaning");
            clean_stage (stage, dll);
        }

        static void clean_stage (string stage, string dll, bool update = false) throws Error {
            if (!exists (stage))
                return;
            if (Posix.realpath (stage) != stage || !FileUtils.test (stage, FileTest.IS_DIR))
                throw new IOError.INVALID_DATA (_("The OptiScaler staging directory is invalid."));
            foreach (var name in update ? managed_files (dll) : files (dll)) {
                var path = Path.build_filename (stage, name);
                if (!exists (path))
                    continue;
                validate_directory (stage, Path.get_dirname (path));
                File.new_for_path (path).delete ();
            }
            foreach (var name in DIRECTORIES)
                DirUtils.remove (Path.build_filename (stage, name));
            if (update) {
                var nested = Path.build_filename (stage, "OptiScaler", "D3D12_OptiScaler");
                if (Posix.realpath (nested) == nested)
                    DirUtils.remove (nested);
                DirUtils.remove (Path.build_filename (stage, "OptiScaler"));
            }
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
