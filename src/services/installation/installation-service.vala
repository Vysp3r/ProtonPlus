namespace ProtonPlus.Services {
    public class AvailableToolUpdate : Object {
        public string installed_version { get; private set; }
        public string install_location { get; private set; }
        public Models.Release release { get; private set; }
        public string variant_id { get; private set; }

        internal AvailableToolUpdate (string installed_version, InstallJob job) {
            this.installed_version = installed_version;
            install_location = job.install_location;
            release = job.release;
            variant_id = job.selected_variant_identity ();
        }
    }

    public class ToolUpdateOutcome : Object {
        public Models.Tool tool { get; private set; }
        public string path { get; private set; }
        public ReturnCode code { get; private set; }
        public string? error { get; private set; }
        public bool updated { get { return code == ReturnCode.RUNNER_UPDATED; } }
        public bool skipped { get {
            return code == ReturnCode.NOTHING_TO_UPDATE || code == ReturnCode.INCOMPATIBLE_VARIANT ||
                code == ReturnCode.SYMLINKED_TOOL_DIRECTORY;
        } }

        internal ToolUpdateOutcome (Models.Tool tool, string path, ReturnCode code, string? error = null) {
            this.tool = tool;
            this.path = path;
            this.code = code;
            this.error = error;
        }
    }

    public class ToolUpdateBatch : Object {
        public Gee.List<ToolUpdateOutcome> outcomes { get; private set; }
        public bool canceled { get; private set; }
        internal ToolUpdateBatch (Gee.List<ToolUpdateOutcome> outcomes, bool canceled) {
            this.outcomes = outcomes.read_only_view;
            this.canceled = canceled;
        }

        public string summary () {
            var updated = 0;
            var skipped = 0;
            var failed = 0;
            string? first_problem = null;
            foreach (var outcome in outcomes) {
                if (outcome.updated)
                    updated++;
                else if (outcome.skipped)
                    skipped++;
                else
                    failed++;
                if (!outcome.updated && outcome.code != ReturnCode.NOTHING_TO_UPDATE && first_problem == null)
                    first_problem = "%s — %s".printf (outcome.tool.title, outcome.error ?? get_return_code_message (outcome.code));
            }
            return format_summary (updated, skipped, failed, canceled, first_problem);
        }

        public static string format_summary (int updated, int skipped, int failed, bool canceled, string? first_problem) {
            if (canceled) {
                return _("Update canceled after %s, %s and %s.").printf (
                    ngettext ("%d update", "%d updates", updated).printf (updated),
                    ngettext ("%d skip", "%d skips", skipped).printf (skipped),
                    ngettext ("%d failure", "%d failures", failed).printf (failed)
                );
            }
            var updated_text = ngettext ("%d updated", "%d updated", updated).printf (updated);
            var skipped_text = ngettext ("%d skipped", "%d skipped", skipped).printf (skipped);
            if (first_problem != null) {
                return _("%s, %s, %s. %s").printf (
                    updated_text,
                    skipped_text,
                    ngettext ("%d failed", "%d failed", failed).printf (failed),
                    first_problem
                );
            }
            return updated > 0 ? _("%s, %s.").printf (updated_text, skipped_text) : _("Nothing to update");
        }
    }

    public delegate void ToolUpdateStarted (Models.Tool tool);

    public class ToolUpdateRequest : Object {
        internal Cancellable? cancellable;
        internal ToolUpdateStarted? started;
        internal GamingUpdatePolicy? schedule_policy;

        public ToolUpdateRequest (Cancellable? cancellable = null, owned ToolUpdateStarted? started = null) {
            this.cancellable = cancellable;
            this.started = (owned) started;
        }
    }

    /// Application-level coordinator for install, update, and removal jobs.
    /// Workflow selection and observable lifecycle ownership stay here; the
    /// detailed filesystem transactions live in dedicated workflows.
    public class InstallationService : Object, InstallationOperationCoordinator {
        private static InstallationService? _instance = null;
        public static InstallationService instance {
            get {
                if (_instance == null)
                    _instance = new InstallationService ();
                return _instance;
            }
        }

        private StandardArchiveWorkflow standard_archive_workflow;
        private SteamTinkerLaunchWorkflow steam_tinker_launch_workflow;
        private TinkerGameWorkflow tinker_game_workflow = new TinkerGameWorkflow ();

        public void configure_tinker_game_workflow (TinkerGameWorkflow workflow) {
            tinker_game_workflow = workflow;
        }
        private Gee.HashMap<string, InstallJob> active_operations = new Gee.HashMap<string, InstallJob> ();
        private Gee.HashSet<InstallJob> update_operations = new Gee.HashSet<InstallJob> ();
        private CompatibilityProcessGuard compatibility_process_guard = new CompatibilityProcessGuard ();
        private SteamChangeRecorder? steam_change_recorder = null;

        public signal void steam_restart_recording_failed (InstallJob job, string message);

        private InstallationService () {
            standard_archive_workflow = new StandardArchiveWorkflow ();
            steam_tinker_launch_workflow = new SteamTinkerLaunchWorkflow ();
        }

        internal static string operation_target (string path) {
            var parent = Posix.realpath (Path.get_dirname (path));
            var leaf = Path.get_basename (path);
            if (parent != null && leaf != "." && leaf != "..")
                return Path.build_filename (parent, leaf);

            // A deferred launcher directory can be missing beneath a symlink.
            // Keep its in-memory key stable when the directory is created.
            var canonical = Filename.canonicalize (path, null);
            var ancestor = Path.get_dirname (canonical);
            var suffix = Path.get_basename (canonical);
            while (ancestor != "/") {
                parent = Posix.realpath (ancestor);
                if (parent != null)
                    return Path.build_filename (parent, suffix);
                suffix = Path.build_filename (Path.get_basename (ancestor), suffix);
                ancestor = Path.get_dirname (ancestor);
            }
            return Path.build_filename (ancestor, suffix);
        }

        [CCode (cname = "flock", cheader_filename = "sys/file.h")]
        private static extern int flock (int fd, int operation);

        private const int LOCK_SHARED = 1;
        private const int LOCK_EXCLUSIVE = 2;
        private const int LOCK_NONBLOCKING = 4;
        private Gee.HashMap<string, int> destination_locks = new Gee.HashMap<string, int> ();
        private Gee.HashMap<InstallJob, Gee.HashMap<string, int>> steam_tool_locks =
            new Gee.HashMap<InstallJob, Gee.HashMap<string, int>> ();

        // Lock the directory inode so launchers sharing the same physical
        // target also share the guard, even in separate ProtonPlus processes.
        internal static int lock_steam_tool_root (string root, bool exclusive) {
            var fd = Posix.open (root, Posix.O_RDONLY | Posix.O_DIRECTORY | Posix.O_CLOEXEC);
            if (fd < 0)
                return -1;
            if (flock (fd, (exclusive ? LOCK_EXCLUSIVE : LOCK_SHARED) | LOCK_NONBLOCKING) != 0
                || (!exclusive && FileUtils.test (Path.build_filename (root, SteamKeyRepair.JOURNAL),
                    FileTest.EXISTS | FileTest.IS_SYMLINK))) {
                Posix.close (fd);
                return -1;
            }
            return fd;
        }

        internal void run_steam_key_repair (string root, SteamKeyRepairOperation operation) throws Error {
            var physical_root = Posix.realpath (root) ?? root;
            foreach (var path in active_operations.keys) {
                if (path == physical_root || path.has_prefix (physical_root + "/"))
                    throw new IOError.BUSY (_ ("A compatibility tool operation is already in progress for this target."));
            }
            var fd = lock_steam_tool_root (root, true);
            if (fd < 0)
                throw new IOError.BUSY (_ ("The Steam tool directory could not be locked for repair."));
            try {
                operation ();
            } finally {
                Posix.close (fd);
            }
        }

        private bool guard_steam_root (InstallJob job, string root) {
            var physical_root = Models.Launcher.physical_tool_path (root);
            var locks = steam_tool_locks.get (job);
            if (locks != null && locks.has_key (physical_root))
                return true;
            if (!FileUtils.test (root, FileTest.IS_DIR))
                return true;
            var fd = lock_steam_tool_root (root, false);
            if (fd < 0)
                return false;
            if (locks == null) {
                locks = new Gee.HashMap<string, int> ();
                steam_tool_locks.set (job, locks);
            }
            locks.set (physical_root, fd);
            return true;
        }

        private ReturnCode reserve_target (InstallJob job, string path, bool allow_missing_parent = false) {
            var key = operation_target (path);
            var owner = active_operations.get (key);
            if (owner != null && owner != job)
                return ReturnCode.OPERATION_IN_PROGRESS;
            if (owner == null && Utils.DownloadManager.instance.has_active_installation_at (path))
                return ReturnCode.OPERATION_IN_PROGRESS;

            var parent = Path.get_dirname (key);
            var group = job.tool.group;
            var steam_owned = group.launcher.tool_target_family_id == Models.Launchers.Steam.FAMILY_ID;
            if ((steam_owned && !guard_steam_root (job, group.launcher.get_primary_managed_tool_directory (group))) ||
                ((steam_owned || group.launcher.shared_steam_target (parent) != null) &&
                 !guard_steam_root (job, parent)))
                return ReturnCode.OPERATION_IN_PROGRESS;

            if (!destination_locks.has_key (key)) {
                // Keep the lock beside the destination so renames, rollback and
                // removal cannot replace its inode. Never unlink lock files.
                var name = Checksum.compute_for_string (ChecksumType.SHA256, Path.get_basename (key));
                var lock_path = Path.build_filename (parent, ".protonplus-lock-" + name);
                var fd = Posix.open (lock_path, Posix.O_RDWR | Posix.O_CREAT | Posix.O_NOFOLLOW |
                    Posix.O_CLOEXEC | Posix.O_NONBLOCK, 0600);
                if (fd < 0) {
                    if (Posix.errno != Posix.ENOENT) {
                        job.error_message = group.launcher.get_install_target_error (Path.get_dirname (path)) ??
                            _("Could not lock the installation directory at %s.").printf (parent);
                        return ReturnCode.FILESYSTEM_ERROR;
                    }
                    if (!allow_missing_parent)
                        return ReturnCode.RUNNER_NOT_INSTALLED;
                } else {
                    Posix.Stat info;
                    if (Posix.fstat (fd, out info) != 0 || !Posix.S_ISREG (info.st_mode)) {
                        Posix.close (fd);
                        return ReturnCode.FILESYSTEM_ERROR;
                    }
                    if (flock (fd, LOCK_EXCLUSIVE | LOCK_NONBLOCKING) != 0) {
                        var code = Posix.errno == Posix.EWOULDBLOCK
                            ? ReturnCode.OPERATION_IN_PROGRESS : ReturnCode.FILESYSTEM_ERROR;
                        Posix.close (fd);
                        return code;
                    }
                    destination_locks.set (key, fd);
                }
            }
            active_operations.set (key, job);
            return ReturnCode.RUNNER_INSTALLED;
        }

        private Gee.Map<InstallJob, ToolStorageLease> collection_leases = new Gee.HashMap<InstallJob, ToolStorageLease> ();

        private async ReturnCode reserve_storage_operation (InstallJob job, ToolStorage storage) {
            if (active_operations.values.contains (job))
                return ReturnCode.OPERATION_IN_PROGRESS;
            var cancel_generation = job.cancel_generation;
            var path = job.install_location;
            ToolStorageLease? lease = null;
            Error? failure = null;
            SourceFunc resume = reserve_storage_operation.callback;
            new Thread<void> ("tool-storage-lock", () => {
                try {
                    var collection = storage.collection_for_path (job.tool.group, path);
                    bool exclusive = false;
                    foreach (var candidate in job.tool.group.storage_collections)
                        exclusive |= SharedToolPayload.supports (candidate);
                    lease = storage.lock (exclusive);
                    var error = collection == null ? null : storage.collection_error (collection);
                    if (error != null)
                        throw new IOError.NOT_MOUNTED (error);
                } catch (Error e) {
                    failure = e;
                }
                Idle.add ((owned) resume);
            });
            yield;
            // The worker can retain its closure after dispatching the idle callback.
            // End the lock at the operation boundary, independent of object lifetime.
            if (job.cancel_generation != cancel_generation || job.install_location != path) {
                lease?.release ();
                return ReturnCode.EXTRACTION_FAILED;
            }
            if (failure != null) {
                lease?.release ();
                return storage_failure (job, (!) failure);
            }
            if (active_operations.values.contains (job)) {
                lease?.release ();
                return ReturnCode.OPERATION_IN_PROGRESS;
            }
            collection_leases.set (job, (!) lease);
            return reserve_operation (job);
        }

        private ReturnCode reserve_operation (InstallJob job) {
            if (active_operations.values.contains (job))
                return ReturnCode.OPERATION_IN_PROGRESS;
            var code = reserve_target (job, job.install_location, true);
            if (code != ReturnCode.RUNNER_INSTALLED)
                release_operation (job);
            return code;
        }

        private void release_operation (InstallJob job) {
            Gee.HashMap<string, int>? steam_locks;
            if (steam_tool_locks.unset (job, out steam_locks))
                foreach (var fd in ((!) steam_locks).values)
                    Posix.close (fd);
            var keys = new Gee.ArrayList<string> ();
            foreach (var entry in active_operations.entries)
                if (entry.value == job)
                    keys.add (entry.key);
            foreach (var key in keys) {
                int fd;
                if (destination_locks.unset (key, out fd))
                    Posix.close (fd);
                active_operations.unset (key);
            }
            ToolStorageLease? lease;
            if (collection_leases.unset (job, out lease))
                ((!) lease).release ();
        }

        internal ReturnCode reserve_update_target (InstallJob job) {
            return reserve_target (job, job.install_location);
        }

        public async ReturnCode install (InstallJob job, bool replace_existing) {
            var storage = job.tool.group.storage;
            var reservation = storage == null ? reserve_operation (job) : yield reserve_storage_operation (job, storage);
            if (reservation != ReturnCode.RUNNER_INSTALLED)
                return reservation;
            job.begin_operation ();
            try {
                var code = yield start_install (job, replace_existing);
                complete_download (job, code, replace_existing ? DownloadOperation.REPLACEMENT : DownloadOperation.INSTALL);
                if (code == ReturnCode.RUNNER_INSTALLED) {
                    yield record_storage_build (job, false);
                    record_successful_change (job, job.steam_tinker_launch_context != null
                        ? Models.SteamChangeKind.STEAMTINKERLAUNCH_CHANGED
                        : replace_existing ? Models.SteamChangeKind.COMPATIBILITY_TOOL_UPDATED_OR_REPLACED
                        : Models.SteamChangeKind.COMPATIBILITY_TOOL_INSTALLED);
                }
                return code;
            } finally {
                job.finish_operation ();
                release_operation (job);
            }
        }

        /* The singleton is configured by the process composition root.  Test
         * callers can replace either dependency and then reset it explicitly. */
        public void configure_steam_change_recorder (SteamChangeRecorder? recorder) {
            steam_change_recorder = recorder;
        }

        public void configure_compatibility_process_guard (CompatibilityProcessGuard? guard) {
            compatibility_process_guard = guard ?? new CompatibilityProcessGuard ();
        }

        public void reset_lifecycle_configuration () {
            steam_change_recorder = null;
            tinker_game_workflow = new TinkerGameWorkflow ();
            compatibility_process_guard = new CompatibilityProcessGuard ();
        }

        public static void reset_lifecycle_configuration_for_tests () {
            if (_instance != null)
                ((!) _instance).reset_lifecycle_configuration ();
        }

        internal static bool has_lutris_removal_scope (InstallJob job) {
            var group = job.tool.group;
            var launcher = group.launcher;
            if (group.id == "dxvk" || group.id == "vkd3d" || !(job.tool is Models.Tools.ProviderTool))
                return false;
            return launcher is Models.Launchers.Lutris || launcher.lutris_libraries.length > 0;
        }

        public async LutrisRemovalReview inspect_lutris_removal (InstallJob job) {
            var group = job.tool.group;
            var launcher = group.launcher;
            var own_lutris = launcher as Models.Launchers.Lutris;
            var libraries = launcher.lutris_libraries;
            if (libraries.length == 0 && own_lutris != null)
                libraries = { own_lutris.configuration };
            var destination = job.install_location;
            var report = new LutrisRemovalReview (destination);
            if (!has_lutris_removal_scope (job))
                return report;

            SourceFunc resume = inspect_lutris_removal.callback;
            new Thread<void> ("lutris-runner-usage", () => {
                report.path = Models.Launcher.physical_tool_path (destination);
                if (own_lutris != null || launcher.tool_target_family_id == Models.Launchers.Steam.FAMILY_ID ||
                    launcher.shares_tool_root (Path.get_dirname (report.path))) {
                    foreach (var library in libraries) {
                        try {
                            library.collect_runner_usage (report);
                        } catch (Error error) {
                            report.failure = error.message;
                            break;
                        }
                    }
                }
                Idle.add ((owned) resume);
            });
            yield;
            return report;
        }

        internal async ReturnCode validate_install_destination (InstallJob job) {
            var storage = job.tool.group.storage;
            if (storage != null) {
                Error? failure = null;
                SourceFunc resume = validate_install_destination.callback;
                new Thread<void> ("tool-storage-status", () => {
                    try {
                        var collection = storage.collection_for_path (job.tool.group, job.install_location);
                        var unavailable = collection == null ? null : storage.collection_error (collection);
                        if (unavailable != null)
                            throw new IOError.NOT_MOUNTED (unavailable);
                    } catch (Error e) {
                        failure = e;
                    }
                    Idle.add ((owned) resume);
                });
                yield;
                if (failure != null)
                    return storage_failure (job, (!) failure);
            }
            var lutris = job.tool.group.launcher as Models.Launchers.Lutris;
            if (lutris != null) {
                var failure = yield lutris.validate_tool_destination (job.tool.group);
                if (failure != null) {
                    job.error_message = failure;
                    return ReturnCode.FILESYSTEM_ERROR;
                }
            }
            return (yield preserves_target_ownership (job)) ? ReturnCode.RUNNER_INSTALLED : ReturnCode.RUNNER_ALREADY_INSTALLED;
        }

        internal static async bool preserves_target_ownership (InstallJob job, string? location = null) {
            var group = job.tool.group;
            var launcher = group.launcher;
            var lutris = launcher as Models.Launchers.Lutris;
            if (lutris == null && launcher.shared_tool_roots.is_empty)
                return true;
            var path = location ?? job.install_location;
            bool allowed = true;
            SourceFunc resume = preserves_target_ownership.callback;
            new Thread<void> ("tool-ownership", () => {
                var root = Models.Launcher.physical_tool_path (Path.get_dirname (path));
                Posix.Stat info = {};
                if ((lutris != null || launcher.shares_tool_root (root)) &&
                    Posix.lstat (path, out info) == 0 && Posix.S_ISDIR (info.st_mode)) {
                    var owner = Utils.Metadata.load (path).launcher_id;
                    allowed = lutris != null ? lutris.owns_tool_storage_entry (group, root, owner) :
                        owner == "" || owner == launcher.tool_target_id;
                }
                Idle.add ((owned) resume);
            });
            yield;
            return allowed;
        }

        private Gee.Map<InstallJob, LutrisRemovalReview> confirmed_removals =
            new Gee.HashMap<InstallJob, LutrisRemovalReview> ();

        internal async ReturnCode check_final_removal_dependencies (InstallJob job) {
            var review = yield inspect_lutris_removal (job);
            if (review.allows (confirmed_removals.get (job)))
                return ReturnCode.RUNNER_INSTALLED;
            job.error_message = review.error ??
                _("Choose a different runner for these Lutris games, then retry removal:\n%s").printf (review.affected_games ?? "");
            return review.failure != null ? ReturnCode.LIBRARY_INSPECTION_FAILED : ReturnCode.LUTRIS_RUNNER_REQUIRED;
        }

        public async ReturnCode remove (InstallJob job, bool notify_removal, LutrisRemovalReview? review = null) {
            var storage = job.tool.group.storage;
            var reservation = storage == null ? reserve_operation (job) : yield reserve_storage_operation (job, storage);
            if (reservation != ReturnCode.RUNNER_INSTALLED)
                return reservation;
            var key = operation_target (job.install_location);
            job.begin_operation ();
            if (review != null)
                confirmed_removals.set (job, review);
            job.state = InstallJob.State.BUSY_REMOVING;
            try {
                var workflow = select_workflow (job);
                var target = job.steam_tinker_launch_context != null
                    ? yield ensure_destination_reservation (job) : reserve_target (job, job.install_location);
                var has_target = target == ReturnCode.RUNNER_INSTALLED;
                if (!has_target && target != ReturnCode.RUNNER_NOT_INSTALLED)
                    return target;
                if (!has_target && job.mode == InstallJob.Mode.TINKER_GAME)
                    return ReturnCode.INVALID_CONFIGURATION;
                if (has_target && workflow is StandardArchiveWorkflow) {
                    var recovery = yield recover_archive_replacement (job);
                    if (recovery != ReturnCode.RUNNER_INSTALLED)
                        return recovery;
                }
                var had_durable_state = has_target && has_removable_state (job);
                var operation_context = process_operation_context (
                    job, CompatibilityProcessOperationKind.REMOVAL, had_durable_state
                );
                var inspection = yield compatibility_process_guard.inspect (operation_context);
                var guard_code = process_inspection_return_code (inspection, operation_context);
                if (guard_code != ReturnCode.RUNNER_INSTALLED) {
                    report_process_inspection_result (inspection);
                    return guard_code;
                }
                if (job.canceled)
                    return ReturnCode.EXTRACTION_FAILED;
                var code = has_target ? yield workflow.remove (job) : ReturnCode.RUNNER_REMOVED;
                job.tool.group.invalidate_installed_state ();
                if (code == ReturnCode.RUNNER_REMOVED) {
                    yield record_storage_build (job, true);
                    workflow.finalize_removal_success (job);
                    Utils.DownloadManager.instance.clear_failure (key);
                    if (notify_removal)
                        Utils.DownloadManager.instance.tool_removed (job);
                    if (had_durable_state)
                        record_successful_change (job, removal_change_kind (job));
                }
                return code;
            } finally {
                confirmed_removals.unset (job);
                job.finish_operation ();
                release_operation (job);
            }
        }

        public async ReturnCode update (InstallJob job) {
            var storage = job.tool.group.storage;
            var reservation = storage == null ? reserve_operation (job) : yield reserve_storage_operation (job, storage);
            if (reservation != ReturnCode.RUNNER_INSTALLED)
                return reservation;
            update_operations.add (job);
            job.begin_operation ();
            job.state = InstallJob.State.BUSY_UPDATING;
            try {
                var workflow = select_workflow (job);
                var code = ReturnCode.RUNNER_INSTALLED;
                if (workflow is StandardArchiveWorkflow)
                    code = yield recover_archive_replacement (job);
                if (code == ReturnCode.RUNNER_INSTALLED)
                    code = yield workflow.update (job, this);
                if (code == ReturnCode.RUNNER_UPDATED || code == ReturnCode.RUNNER_INSTALLED)
                    yield record_storage_build (job, false);
                complete_download (job, code, DownloadOperation.UPDATE);
                return code;
            } finally {
                job.finish_operation ();
                update_operations.remove (job);
                release_operation (job);
            }
        }

        // Bulk updates retain this service-level entry point while the
        // standard workflow owns legacy recovery and replacement mechanics.
        public async ReturnCode update_specific_runner (Models.Tools.ProviderTool runner) {
            yield runner.group.refresh_installed_state_async ();
            var updated = false;
            var inventory = runner.group.installed_tool_inventory;
            var skipped_linked_tool = inventory.has_linked_latest_installation (runner);
            bool restore_backup;
            var entries = get_provider_update_entries (runner, out restore_backup);
            var lookup_batch = new Models.ReleaseCatalog.LatestLookupBatch ();
            foreach (var entry in entries) {
                var directory = restore_backup ? latest_directory_for_backup (entry) : entry.path;
                var job = create_provider_update_job (runner, directory, inventory.get_latest_variant (entry, runner));
                job.release_lookup_batch = lookup_batch;
                var code = yield run_provider_update (runner, job, restore_backup);
                job.release_lookup_batch = null;
                if (restore_backup && code != ReturnCode.RUNNER_UPDATED && code != ReturnCode.NOTHING_TO_UPDATE)
                    return code;
                if (code == ReturnCode.RUNNER_UPDATED)
                    updated = true;
                else if (code == ReturnCode.SYMLINKED_TOOL_DIRECTORY)
                    skipped_linked_tool = true;
                else if (code != ReturnCode.NOTHING_TO_UPDATE && code != ReturnCode.INCOMPATIBLE_VARIANT)
                    return code;
            }
            if (skipped_linked_tool)
                return ReturnCode.SYMLINKED_TOOL_DIRECTORY;
            if (entries.size == 0)
                return runner.group.storage_error != null ? ReturnCode.STORAGE_UNAVAILABLE : ReturnCode.RUNNER_NOT_INSTALLED;
            return updated ? ReturnCode.RUNNER_UPDATED : ReturnCode.NOTHING_TO_UPDATE;
        }

        private Gee.List<Models.InstalledToolEntry> get_provider_update_entries (
            Models.Tools.ProviderTool runner, out bool restore_backup
        ) {
            var entries = new Gee.ArrayList<Models.InstalledToolEntry> ();
            Models.InstalledToolEntry? legacy_backup = null;
            foreach (var entry in runner.group.get_installed_tool_snapshot ()) {
                if (is_latest_installation (entry, runner))
                    entries.add (entry);
                else if (is_legacy_latest_backup (entry, runner))
                    legacy_backup = entry;
            }
            restore_backup = entries.size == 0 && legacy_backup != null;
            if (restore_backup)
                entries.add ((!) legacy_backup);
            return entries;
        }

        private string latest_directory_for_backup (Models.InstalledToolEntry entry) {
            return entry.path.substring (0, entry.path.length - " Backup".length);
        }

        private InstallJob create_provider_update_job (
            Models.Tools.ProviderTool runner, string directory, Models.Variant? installed_variant
        ) {
            var release = initial_update_release (runner);
            var job = new InstallJob (release, runner, InstallJob.Mode.LATEST, directory);
            // Legacy default slots keep compatible-release fallback. Only a
            // named nondefault slot adds a selection absent from old receipts.
            if (installed_variant != null && !installed_variant.is_default)
                job.set_selected_variant (installed_variant.name, null, installed_variant.id);
            return job;
        }

        private async ReturnCode run_provider_update (
            Models.Tools.ProviderTool runner, InstallJob job, bool restore_backup = false
        ) {
            var storage = job.tool.group.storage;
            var reservation = storage == null ? reserve_operation (job) : yield reserve_storage_operation (job, storage);
            if (reservation != ReturnCode.RUNNER_INSTALLED)
                return reservation;
            update_operations.add (job);
            job.begin_operation ();
            job.state = InstallJob.State.BUSY_UPDATING;
            try {
                if (job.companion_slot != null && !companion_slot_unchanged (job))
                    return ReturnCode.SLOT_CHANGED;
                var recovery = yield recover_archive_replacement (job);
                if (recovery != ReturnCode.RUNNER_INSTALLED)
                    return recovery;
                if (restore_backup && !FileUtils.test (job.install_location, FileTest.EXISTS)) {
                    var code = yield validate_install_destination (job);
                    if (code != ReturnCode.RUNNER_INSTALLED)
                        return code;
                    code = reserve_update_target (job);
                    if (code != ReturnCode.RUNNER_INSTALLED)
                        return code;
                    var backup = "%s Backup".printf (job.install_location);
                    code = reserve_target (job, backup);
                    if (code != ReturnCode.RUNNER_INSTALLED)
                        return code;
                    if (!yield preserves_target_ownership (job, backup))
                        return ReturnCode.UNSUPPORTED_OPERATION;
                    code = yield check_final_process_state (job, CompatibilityProcessOperationKind.UPDATE, true);
                    if (code != ReturnCode.RUNNER_INSTALLED)
                        return code;
                    if (job.canceled || job.release_lookup_cancellable?.is_cancelled () == true)
                        return ReturnCode.EXTRACTION_FAILED;
                    if (job.companion_slot != null && !companion_slot_unchanged (job))
                        return ReturnCode.SLOT_CHANGED;
                    code = yield standard_archive_workflow.restore_legacy_latest_backup (runner, job.install_location);
                    if (code != ReturnCode.RUNNER_INSTALLED) {
                        complete_download (job, code, DownloadOperation.PROVIDER_UPDATE);
                        return code;
                    }
                    runner.group.invalidate_installed_state ();
                }
                if (job.companion_slot != null) {
                    if (!job.companion_snapshot.matches (job.install_location))
                        return ReturnCode.SLOT_CHANGED;
                    job.companion_slot.recovery = false;
                    if (job.companion_release == null)
                        return ReturnCode.NOTHING_TO_UPDATE;
                    job.companion_slot = null;
                }
                var result = yield standard_archive_workflow.update_specific_runner (runner, this, job.install_location, job);
                if (result == ReturnCode.RUNNER_UPDATED || result == ReturnCode.RUNNER_INSTALLED)
                    yield record_storage_build (job, false);
                complete_download (job, result, DownloadOperation.PROVIDER_UPDATE);
                return result;
            } finally {
                job.finish_operation ();
                update_operations.remove (job);
                release_operation (job);
            }
        }

        /// Used only by update workflows after they have made their own
        /// version decision.  The shared install lifecycle remains identical
        /// to a user-initiated replacement.
        public async ReturnCode install_for_update (InstallJob job) {
            if (update_operations.contains (job)) {
                if (Utils.DownloadManager.instance.is_downloading (job))
                    return ReturnCode.OPERATION_IN_PROGRESS;
                return yield start_install (job, true);
            }
            // Standalone coordinator callers still need a complete reservation.
            var storage = job.tool.group.storage;
            var reservation = storage == null ? reserve_operation (job) : yield reserve_storage_operation (job, storage);
            if (reservation != ReturnCode.RUNNER_INSTALLED)
                return reservation;
            job.begin_operation ();
            try {
                var code = yield start_install (job, true);
                complete_download (job, code, DownloadOperation.REPLACEMENT);
                return code;
            } finally {
                job.finish_operation ();
                release_operation (job);
            }
        }

        private void complete_download (InstallJob job, ReturnCode code, DownloadOperation operation) {
            var manager = Utils.DownloadManager.instance;
            var key = operation_target (job.install_location);
            var success = code == ReturnCode.RUNNER_INSTALLED || code == ReturnCode.RUNNER_UPDATED;
            if (success || job.canceled || code == ReturnCode.NOTHING_TO_UPDATE || job.flatpak_storage_grant != null)
                manager.clear_failure (key);
            else if (code != ReturnCode.OPERATION_IN_PROGRESS)
                manager.retain_failure (new DownloadFailure (job, code, operation, key));

            // Lookup and preflight failures never registered an active row.
            if (!manager.active_downloads.contains (job))
                return;
            job.tool.group.invalidate_installed_state ();
            job.is_finished = true;
            job.install_success = success;
            if (success)
                select_workflow (job).finalize_install_success (job);
            manager.remove_download (job);
            if (code != ReturnCode.RUNNERS_IN_USE && code != ReturnCode.PROCESS_INSPECTION_FAILED)
                manager.add_to_history (job, success);
        }

        public async bool retry_download (DownloadFailure failure) {
            var manager = Utils.DownloadManager.instance;
            if (!manager.has_failure (failure) || failure.retrying ||
                active_operations.has_key (failure.target_key) || !failure.can_retry ())
                return false;

            failure.retrying = true;
            var job = failure.job;
            ReturnCode code;
            job.retry_target = job.install_location;
            try {
                switch (failure.operation) {
                case DownloadOperation.UPDATE:
                    code = yield update (job);
                    break;
                case DownloadOperation.PROVIDER_UPDATE:
                    code = yield run_provider_update ((Models.Tools.ProviderTool) job.tool, job);
                    break;
                default:
                    code = yield install (job, false);
                    break;
                }
            } finally {
                job.retry_target = null;
                failure.retrying = false;
            }
            if (failure.is_update) {
                if (code == ReturnCode.RUNNER_UPDATED)
                    manager.tool_updated (job, true);
                else if (code == ReturnCode.NOTHING_TO_UPDATE)
                    manager.tool_updated (job, false);
            }
            return code != ReturnCode.OPERATION_IN_PROGRESS;
        }

        public void record_completed_update (InstallJob job) {
            if (job.mode == InstallJob.Mode.LATEST && job.tool is Models.Tools.ProviderTool)
                job.tool.release_catalog?.record_installed_update (job.release);
            record_successful_change (job, job.steam_tinker_launch_context != null
                ? Models.SteamChangeKind.STEAMTINKERLAUNCH_CHANGED
                : Models.SteamChangeKind.COMPATIBILITY_TOOL_UPDATED_OR_REPLACED);
        }

        internal void refresh_job_state (InstallJob job) {
            select_workflow (job).refresh_state (job);
        }

        public async void refresh_steam_tinker_launch_release (InstallJob job) {
            var workflow = select_workflow (job) as SteamTinkerLaunchWorkflow;
            if (workflow != null)
                yield workflow.refresh_latest_release (job);
        }

        public bool detect_steam_tinker_launch_external_installations (InstallJob job) {
            var workflow = select_workflow (job) as SteamTinkerLaunchWorkflow;
            return workflow != null && workflow.detect_external_installations (job);
        }

        public async ReturnCode check_for_updates (List<Models.Launcher> launchers) {
            var scope = new Gee.ArrayList<Models.Launcher> ();
            foreach (var launcher in launchers)
                scope.add (launcher);
            var batch = yield update_batch (scope);
            var updated = false;
            var linked = false;
            foreach (var outcome in batch.outcomes) {
                if (!outcome.updated && !outcome.skipped)
                    return outcome.code;
                updated |= outcome.updated;
                linked |= outcome.code == ReturnCode.SYMLINKED_TOOL_DIRECTORY;
            }
            return linked ? ReturnCode.SYMLINKED_TOOL_DIRECTORY :
                updated ? ReturnCode.RUNNERS_UPDATED : ReturnCode.NOTHING_TO_UPDATE;
        }

        private class BatchTarget : Object {
            public Models.Tool tool;
            public string path;
            public InstallJob? job;
            public bool restore_backup;

            public BatchTarget (Models.Tool tool, string path, InstallJob? job = null, bool restore_backup = false) {
                this.tool = tool;
                this.path = path;
                this.job = job;
                this.restore_backup = restore_backup;
            }
        }

        public async ToolUpdateBatch update_batch (Gee.Iterable<Models.Launcher> launchers, ToolUpdateRequest? request = null) {
            var cancellable = request?.cancellable;
            var outcomes = new Gee.ArrayList<ToolUpdateOutcome> ();
            var targets = new Gee.ArrayList<BatchTarget> ();
            foreach (var launcher in launchers) {
                foreach (var group in launcher.groups) {
                    if (cancellable?.is_cancelled () == true)
                        return new ToolUpdateBatch (outcomes, true);
                    yield group.refresh_installed_state_async ();
                    if (group.storage_error != null && group.tools.size > 0)
                        outcomes.add (new ToolUpdateOutcome (group.tools[0],
                            group.primary_collection?.root ?? launcher.directory, ReturnCode.STORAGE_UNAVAILABLE,
                            group.storage_error));
                    plan_update_targets (group, targets);
                }
            }

            var processed = new Gee.HashSet<string> ();
            var lookup_batch = new Models.ReleaseCatalog.LatestLookupBatch ();
            foreach (var target in targets) {
                if (cancellable?.is_cancelled () == true)
                    return new ToolUpdateBatch (outcomes, true);
                var physical = operation_target (target.path);
                if (!processed.add (physical))
                    continue;
                var launcher = target.tool.group.launcher;
                var shared_target = launcher.shared_steam_target (Path.get_dirname (physical));
                var scheduled_steam = request?.schedule_policy != null &&
                    (GamingUpdatePolicy.targets_native_steam (launcher) ||
                     shared_target?.installation_kind == Models.SteamInstallationKind.NATIVE);
                if (scheduled_steam) {
                    var guard = yield request.schedule_policy.timer_boundary ();
                    if (guard != ReturnCode.RUNNER_INSTALLED) {
                        outcomes.add (new ToolUpdateOutcome (target.tool, target.path, guard));
                        continue;
                    }
                }
                var job = target.job;
                if (job == null) {
                    outcomes.add (new ToolUpdateOutcome (target.tool, target.path, ReturnCode.SYMLINKED_TOOL_DIRECTORY));
                    continue;
                }
                if (request != null && request.started != null)
                    request.started (target.tool);
                if (cancellable?.is_cancelled () == true)
                    return new ToolUpdateBatch (outcomes, true);
                var cancel_source = new CancellableSource (cancellable);
                cancel_source.set_callback (() => {
                    job.canceled = true;
                    return Source.REMOVE;
                });
                cancel_source.attach (MainContext.ref_thread_default ());
                job.release_lookup_batch = lookup_batch;
                if (scheduled_steam) {
                    job.gaming_policy = request.schedule_policy;
                    job.timer_update = true;
                }
                ReturnCode code;
                var runner = target.tool as Models.Tools.ProviderTool;
                if (runner == null)
                    code = yield update (job);
                else
                    code = yield run_provider_update (runner, job, target.restore_backup);
                job.release_lookup_batch = null;
                cancel_source.destroy ();
                outcomes.add (new ToolUpdateOutcome (target.tool, job.install_location, code, job.error_message));
                if (job.canceled || cancellable?.is_cancelled () == true)
                    return new ToolUpdateBatch (outcomes, true);
            }
            return new ToolUpdateBatch (outcomes, false);
        }

        private void plan_update_targets (Models.Group group, Gee.List<BatchTarget> targets) {
            var inventory = group.installed_tool_inventory;
            foreach (var tool in get_update_candidates (group)) {
                var runner = tool as Models.Tools.ProviderTool;
                if (runner == null) {
                    var job = create_tinker_game_update_job (tool);
                    targets.add (new BatchTarget (tool, job.install_location, job));
                    continue;
                }
                foreach (var path in inventory.get_linked_latest_paths (runner))
                    targets.add (new BatchTarget (tool, path));
                bool restore_backup;
                foreach (var entry in get_provider_update_entries (runner, out restore_backup)) {
                    var path = restore_backup ? latest_directory_for_backup (entry) : entry.path;
                    var job = create_provider_update_job (runner, path, inventory.get_latest_variant (entry, runner));
                    targets.add (new BatchTarget (tool, path, job, restore_backup));
                }
            }
        }

        internal delegate void CompanionProgress (InstallJob? job);

        internal async Gee.List<CompanionToolSlot> companion_updates (Models.Launcher launcher, bool apply,
            GamingUpdatePolicy policy, Models.ReleaseCatalog.LatestLookupRequest request, CompanionProgress? progress = null) {
            // Keep cancellation in the request so Vala's GTask returns the
            // outcomes already collected when the batch is canceled.
            var cancellable = request.cancellable;
            var slots = new Gee.ArrayList<CompanionToolSlot> ();
            if (!GamingUpdatePolicy.targets_native_steam (launcher))
                return slots;

            foreach (var group in launcher.groups) {
                yield group.refresh_installed_state_async ();
                plan_companion_slots (group, slots);
            }

            var gate = apply ? yield policy.companion_boundary (true) : ReturnCode.RUNNER_INSTALLED;
            foreach (var slot in slots) {
                if (slot.code != ReturnCode.RUNNER_INSTALLED)
                    continue;
                if (cancellable?.is_cancelled () == true) {
                    slot.code = ReturnCode.RELEASE_LOOKUP_CANCELLED;
                    continue;
                }
                var job = create_provider_update_job (slot.tool, slot.path, null);
                job.set_selected_variant (null, null, slot.expected_variant);
                var lookup = yield slot.tool.release_catalog.fetch_latest_for_update (request);
                if (!lookup.succeeded) {
                    slot.code = lookup.code;
                } else if (lookup.has_release) {
                    slot.release = lookup.require_release ();
                    var has_variant = slot.release.variants.any_match ((variant) => variant.id == slot.expected_variant);
                    slot.code = has_variant && !slot.release.is_preview
                        ? standard_archive_workflow.check_provider_update (job, slot.release, slot.snapshot.location)
                        : ReturnCode.INCOMPATIBLE_VARIANT;
                    // An installed variant is a persisted choice. Never fall
                    // back to another variant for the companion.
                    if (slot.code == ReturnCode.UPDATE_AVAILABLE && job.selected_variant_identity () != slot.expected_variant)
                        slot.code = ReturnCode.INCOMPATIBLE_VARIANT;
                } else {
                    slot.code = ReturnCode.NOTHING_TO_UPDATE;
                }

                var apply_release = slot.code == ReturnCode.UPDATE_AVAILABLE;
                if (!apply || (!apply_release && !slot.recovery))
                    continue;
                var checked = slot.code;
                slot.code = gate != ReturnCode.RUNNER_INSTALLED ? gate :
                    yield apply_companion_slot (slot, job, policy, request, apply_release, progress);
                if (slot.code == ReturnCode.NOTHING_TO_UPDATE && !apply_release)
                    slot.code = checked;
            }
            return slots;
        }

        private static Models.Release initial_update_release (Models.Tool tool) {
            return new Models.Release (tool.title, "", "", new Models.Assets.Asset ("", ""), "");
        }

        private void plan_companion_slots (Models.Group group, Gee.List<CompanionToolSlot> slots) {
            var inventory = group.installed_tool_inventory;
            var paths = new Gee.HashSet<string> ();
            foreach (var tool in group.tools) {
                var runner = tool as Models.Tools.ProviderTool;
                if (runner == null || runner.definition.preview_only || runner.release_catalog == null)
                    continue;
                bool legacy_backup;
                foreach (var entry in get_provider_update_entries (runner, out legacy_backup)) {
                    var path = legacy_backup ? latest_directory_for_backup (entry) : entry.path;
                    if (inventory.get_provider_tool_for_entry (entry) == runner)
                        add_companion_slot (slots, paths, runner, entry, path, legacy_backup);
                }
            }

            // Transaction artifacts are excluded from ordinary inventory.
            // Recover a missing primary only from an owned, journaled backup.
            foreach (var root in inventory.get_collection_paths ()) {
                try {
                    var children = Dir.open (root);
                    string? name;
                    while ((name = children.read_name ()) != null) {
                        if (!name.has_prefix (StandardArchiveWorkflow.REPLACEMENT_PREFIX))
                            continue;
                        var receipt = Path.build_filename (root, name);
                        string journal;
                        try {
                            journal = Utils.Filesystem.read_regular_text (receipt);
                        } catch (Error e) {
                            continue;
                        }
                        var path = StandardArchiveWorkflow.journal_destination (receipt, journal);
                        if (path == null && journal == "prepared")
                            path = legacy_journal_destination (group, root, receipt);
                        if (path == null || paths.contains (path))
                            continue;
                        var backup = StandardArchiveWorkflow.replacement_backup (path);
                        if (CompanionSlotSnapshot.read (backup) == null)
                            continue;
                        var entry = Models.InstalledToolInventory.inspect_entry (backup, Path.get_basename (path));
                        var runner = inventory.get_provider_tool_for_entry (entry);
                        if (runner != null && !runner.definition.preview_only && runner.release_catalog != null &&
                            inventory.is_latest_installation (entry, runner))
                            add_companion_slot (slots, paths, runner, entry, path, false);
                    }
                } catch (FileError e) {
                    warning ("%s", e.message);
                }
            }
        }

        private static string? legacy_journal_destination (Models.Group group, string root, string receipt) {
            foreach (var tool in group.tools) {
                var runner = tool as Models.Tools.ProviderTool;
                if (runner == null)
                    continue;
                var titles = new Gee.ArrayList<string> ();
                titles.add (runner.title);
                titles.add_all_array (runner.definition.legacy_titles);
                foreach (var title in titles)
                    foreach (var variant in runner.variants) {
                        var path = Path.build_filename (root, runner.get_directory_name (title + " Latest", variant));
                        if (StandardArchiveWorkflow.replacement_receipt (path) == receipt)
                            return path;
                    }
            }
            return null;
        }

        private void add_companion_slot (Gee.List<CompanionToolSlot> slots, Gee.Set<string> paths,
            Models.Tools.ProviderTool runner, Models.InstalledToolEntry entry, string path, bool legacy_backup) {
            if (!paths.add (path))
                return;
            var slot = new CompanionToolSlot (runner, entry, path, legacy_backup);
            slots.add (slot);
            var inventory = runner.group.installed_tool_inventory;
            var receipt = StandardArchiveWorkflow.replacement_receipt (path);
            slot.journal_present = FileUtils.test (receipt, FileTest.EXISTS | FileTest.IS_SYMLINK);
            slot.recovery = legacy_backup || slot.journal_present;
            var inspection_path = entry.path;
            if (slot.journal_present) {
                try {
                    slot.journal = Utils.Filesystem.read_regular_text (receipt);
                } catch (Error e) {
                    slot.code = ReturnCode.FILESYSTEM_ERROR;
                    return;
                }
                var fields = slot.journal.split ("\n", 2);
                var state = fields[0];
                if ((state != "prepared" && state != "committed") ||
                    (slot.journal.contains ("\n") && StandardArchiveWorkflow.journal_destination (receipt, slot.journal) != path)) {
                    slot.code = ReturnCode.INVALID_DATA;
                    return;
                }
                var backup = StandardArchiveWorkflow.replacement_backup (path);
                if (FileUtils.test (backup, FileTest.EXISTS | FileTest.IS_SYMLINK)) {
                    var backup_entry = Models.InstalledToolInventory.inspect_entry (backup, Path.get_basename (path));
                    if (CompanionSlotSnapshot.read (backup) == null || inventory.get_provider_tool_for_entry (backup_entry) != runner ||
                        !inventory.is_latest_installation (backup_entry, runner)) {
                        slot.code = ReturnCode.UNSUPPORTED_OPERATION;
                        return;
                    }
                    if (state == "prepared") {
                        inspection_path = backup;
                        slot.entry = backup_entry;
                    }
                    var peer_path = state == "prepared" ? path : backup;
                    if (FileUtils.test (peer_path, FileTest.EXISTS | FileTest.IS_SYMLINK)) {
                        slot.recovery_peer = CompanionSlotSnapshot.read (peer_path);
                        var peer = Models.InstalledToolInventory.inspect_entry (peer_path, Path.get_basename (path));
                        if (slot.recovery_peer == null || inventory.get_provider_tool_for_entry (peer) != runner ||
                            !inventory.is_latest_installation (peer, runner) ||
                            inventory.get_latest_variant (peer, runner)?.id != inventory.get_latest_variant (slot.entry, runner)?.id) {
                            slot.code = ReturnCode.UNSUPPORTED_OPERATION;
                            return;
                        }
                    }
                }
            }

            slot.snapshot = CompanionSlotSnapshot.read (inspection_path);
            slot.expected_variant = inventory.get_latest_variant (slot.entry, runner)?.id;
            if (slot.expected_variant == null && slot.entry.variant_id != "")
                slot.expected_variant = slot.entry.variant_id;
            slot.variant_id = slot.expected_variant ?? "";
            // Read the entry again after capturing mutable filesystem state.
            var current = Models.InstalledToolInventory.inspect_entry (inspection_path, slot.entry.directory_name);
            if (slot.snapshot == null || inventory.get_provider_tool_for_entry (current) != runner ||
                !inventory.is_latest_installation (current, runner, legacy_backup) ||
                current.tag != slot.entry.tag || current.release_id != slot.entry.release_id ||
                current.variant_id != slot.entry.variant_id || !slot.snapshot.matches (inspection_path))
                slot.code = ReturnCode.SLOT_CHANGED;
            else
                slot.code = slot.expected_variant == null ? ReturnCode.INCOMPATIBLE_VARIANT : ReturnCode.RUNNER_INSTALLED;
        }

        private async ReturnCode apply_companion_slot (CompanionToolSlot slot, InstallJob job,
            GamingUpdatePolicy policy, Models.ReleaseCatalog.LatestLookupRequest request, bool apply_release,
            CompanionProgress? progress) {
            var cancellable = request.cancellable;
            if (cancellable?.is_cancelled () == true)
                return ReturnCode.RELEASE_LOOKUP_CANCELLED;
            var guard = yield policy.companion_boundary ();
            if (guard != ReturnCode.RUNNER_INSTALLED)
                return guard;

            job.gaming_policy = policy;
            job.companion_slot = slot;
            job.companion_snapshot = slot.snapshot;
            job.companion_release = apply_release ? slot.release : null;
            job.companion_variant = slot.variant_id;
            job.companion_asset_id = CompanionSlotSnapshot.asset_identity (job);
            job.release_lookup_cancellable = cancellable;
            var cancel_source = new CancellableSource (cancellable);
            cancel_source.set_callback (() => {
                job.canceled = true;
                return Source.REMOVE;
            });
            cancel_source.attach (MainContext.ref_thread_default ());
            ulong step_handler = 0;
            ulong progress_handler = 0;
            if (progress != null) {
                step_handler = job.notify["step"].connect (() => progress (job));
                progress_handler = job.progress_updated.connect (() => progress (job));
            }
            try {
                if (cancellable?.is_cancelled () == true)
                    return ReturnCode.RELEASE_LOOKUP_CANCELLED;
                var code = yield run_provider_update (slot.tool, job, slot.legacy_backup);
                slot.receipt_warning = job.steam_restart_warning;
                slot.error = job.error_message;
                slot.recovery = FileUtils.test (StandardArchiveWorkflow.replacement_receipt (slot.path),
                    FileTest.EXISTS | FileTest.IS_SYMLINK) || (slot.legacy_backup &&
                    FileUtils.test (slot.entry.path, FileTest.IS_DIR) && !FileUtils.test (slot.path, FileTest.IS_DIR));
                return (job.canceled || cancellable?.is_cancelled () == true) && code != ReturnCode.RUNNER_UPDATED
                    ? ReturnCode.RELEASE_LOOKUP_CANCELLED : code;
            } finally {
                if (step_handler != 0) {
                    job.disconnect (step_handler);
                    job.disconnect (progress_handler);
                    progress (null);
                }
                cancel_source.destroy ();
            }
        }

        // Shared by GUI and CLI bulk updates; inventory is refreshed by the caller.
        public Gee.List<Models.Tool> get_update_candidates (Models.Group group) {
            var candidates = new Gee.ArrayList<Models.Tool> ();
            var entries = group.get_installed_tool_snapshot ();
            foreach (var tool in group.tools) {
                if (tool is Models.Tools.TinkerGame && tool.is_installed ()) {
                    candidates.add (tool);
                    continue;
                }
                var runner = tool as Models.Tools.ProviderTool;
                if (runner == null)
                    continue;
                if (group.installed_tool_inventory.has_linked_latest_installation (runner)) {
                    candidates.add (runner);
                    continue;
                }
                foreach (var entry in entries) {
                    if (is_latest_installation (entry, runner) || is_legacy_latest_backup (entry, runner)) {
                        candidates.add (runner);
                        break;
                    }
                }
            }
            return candidates;
        }

        public async ReturnCode update_installed_tool (Models.Tool tool) {
            var runner = tool as Models.Tools.ProviderTool;
            if (runner != null)
                return yield update_specific_runner (runner);
            if (tool is Models.Tools.TinkerGame) {
                // The workflow discovers the latest release and verifies local ownership.
                return yield create_tinker_game_update_job (tool).update ();
            }
            return ReturnCode.UNSUPPORTED_OPERATION;
        }

        private InstallJob create_tinker_game_update_job (Models.Tool tool) {
            var release = new Models.Release (tool.title, "", "", new Models.Assets.Asset ("", ""),
                "", 0, "", "", Models.Release.Kind.TINKER_GAME);
            return new InstallJob (release, tool);
        }

        // The caller supplies a fresh inventory. This path only inspects
        // candidates and never reserves an operation or restores a backup.
        public async ReturnCode find_available_updates_for_request (Models.Tool tool,
            Models.ReleaseCatalog.LatestLookupRequest? request, out Gee.List<AvailableToolUpdate> updates) {
            var available = new Gee.ArrayList<AvailableToolUpdate> ();
            updates = available;
            if (tool is Models.Tools.TinkerGame) {
                var job = create_tinker_game_update_job (tool);
                job.release_lookup_cancellable = request?.cancellable;
                job.release_lookup_batch = request?.batch;
                var code = yield tinker_game_workflow.check_available_update (job, false);
                if (code == ReturnCode.UPDATE_AVAILABLE)
                    available.add (new AvailableToolUpdate (Utils.Metadata.load (job.install_location).tag, job));
                return code;
            }

            var runner = tool as Models.Tools.ProviderTool;
            if (runner == null)
                return ReturnCode.UNSUPPORTED_OPERATION;
            bool restore_backup;
            var entries = get_provider_update_entries (runner, out restore_backup);
            if (entries.is_empty)
                return ReturnCode.NOTHING_TO_UPDATE;
            var catalog = runner.release_catalog;
            if (catalog == null)
                return ReturnCode.INVALID_CONFIGURATION;
            var lookup = yield catalog.fetch_latest_for_update (request);
            if (!lookup.succeeded)
                return lookup.code;
            if (!lookup.has_release)
                return ReturnCode.NOTHING_TO_UPDATE;
            if (restore_backup) {
                var validation = StandardArchiveWorkflow.check_legacy_latest_backup (latest_directory_for_backup (entries[0]));
                if (validation != ReturnCode.RUNNER_INSTALLED)
                    return validation;
            }
            var release = lookup.require_release ();
            var inventory = runner.group.installed_tool_inventory;
            var failure = ReturnCode.NOTHING_TO_UPDATE;
            foreach (var entry in entries) {
                var job = create_provider_update_job (runner, entry.path, inventory.get_latest_variant (entry, runner));
                var code = standard_archive_workflow.check_provider_update (job, release);
                if (code == ReturnCode.UPDATE_AVAILABLE)
                    available.add (new AvailableToolUpdate (Utils.Metadata.load (entry.path).tag, job));
                else if (code != ReturnCode.NOTHING_TO_UPDATE && code != ReturnCode.INCOMPATIBLE_VARIANT &&
                    code != ReturnCode.SYMLINKED_TOOL_DIRECTORY && failure == ReturnCode.NOTHING_TO_UPDATE)
                    failure = code;
            }
            if (failure != ReturnCode.NOTHING_TO_UPDATE)
                return failure;
            return available.is_empty ? ReturnCode.NOTHING_TO_UPDATE : ReturnCode.UPDATE_AVAILABLE;
        }

        private bool is_latest_installation (
            Models.InstalledToolEntry entry,
            Models.Tools.ProviderTool runner
        ) {
            return runner.group.installed_tool_inventory.is_latest_installation (entry, runner);
        }

        private bool is_legacy_latest_backup (
            Models.InstalledToolEntry entry,
            Models.Tools.ProviderTool runner
        ) {
            return runner.group.installed_tool_inventory.is_latest_installation (entry, runner, true);
        }

        private static bool companion_slot_unchanged (InstallJob job) {
            var slot = job.companion_slot;
            var snapshot = slot.snapshot;
            if (!slot.matches_journal () || !snapshot.matches (snapshot.location))
                return false;
            if (slot.recovery_peer != null)
                return slot.recovery_peer.matches (slot.recovery_peer.location);
            return snapshot.location == slot.path ||
                !FileUtils.test (slot.path, FileTest.EXISTS | FileTest.IS_SYMLINK);
        }

        private async ReturnCode recover_archive_replacement (InstallJob job) {
            var path = job.install_location;
            var receipt = StandardArchiveWorkflow.replacement_receipt (path);
            Posix.Stat info;
            if (Posix.lstat (receipt, out info) != 0 && Posix.errno == Posix.ENOENT)
                return ReturnCode.RUNNER_INSTALLED;
            var reservation = reserve_target (job, path);
            if (reservation != ReturnCode.RUNNER_INSTALLED)
                return reservation;
            var validation = yield validate_install_destination (job);
            if (validation != ReturnCode.RUNNER_INSTALLED)
                return validation;
            var backup = StandardArchiveWorkflow.replacement_backup (path);
            if (!yield preserves_target_ownership (job, backup))
                return ReturnCode.UNSUPPORTED_OPERATION;
            var guard = yield check_final_process_state (job, CompatibilityProcessOperationKind.REPLACEMENT, true);
            if (guard != ReturnCode.RUNNER_INSTALLED)
                return guard;
            if (job.canceled || job.release_lookup_cancellable?.is_cancelled () == true)
                return ReturnCode.EXTRACTION_FAILED;
            if (job.companion_slot != null && !companion_slot_unchanged (job))
                return ReturnCode.SLOT_CHANGED;
            var result = yield standard_archive_workflow.recover_replacement (job);
            job.tool.group.invalidate_installed_state ();
            return result;
        }

        private async ReturnCode start_install (InstallJob job, bool replace_existing) {
            if (!update_operations.contains (job))
                job.state = InstallJob.State.BUSY_INSTALLING;
            job.step = InstallJob.Step.PREPARING;
            bool missing_explicit_selection;
            var compatibility = resolve_provider_install_variant (job, out missing_explicit_selection);
            if (compatibility != ReturnCode.RUNNER_INSTALLED)
                return compatibility;
            var reservation = reserve_target (job, job.install_location, true);
            if (reservation != ReturnCode.RUNNER_INSTALLED)
                return reservation;
            var workflow = select_workflow (job);
            var destination_code = yield validate_install_destination (job);
            if (destination_code != ReturnCode.RUNNER_INSTALLED)
                return destination_code;
            if (workflow is StandardArchiveWorkflow) {
                var recovery = yield recover_archive_replacement (job);
                if (recovery != ReturnCode.RUNNER_INSTALLED)
                    return recovery;
            }
            var validation = workflow.validate_install (job, replace_existing);
            if (validation != ReturnCode.RUNNER_INSTALLED)
                return validation;
            reservation = yield ensure_destination_reservation (job);
            if (reservation != ReturnCode.RUNNER_INSTALLED)
                return reservation;
            var code = yield execute_install (job, workflow, replace_existing);
            if (code == ReturnCode.RUNNER_INSTALLED && job.replacement_backup_path != null &&
                !update_operations.contains (job)) {
                var migrate_prefix = Globals.SETTINGS != null && Globals.SETTINGS.get_boolean ("migrate-default-prefix");
                code = yield standard_archive_workflow.finalize_replaced_runner (
                    job.install_location, (!) job.replacement_backup_path, migrate_prefix, job);
                if (code == ReturnCode.RUNNER_UPDATED)
                    return ReturnCode.RUNNER_INSTALLED;
            }
            return code;
        }

        private async ReturnCode ensure_destination_reservation (InstallJob job) {
            var path = job.install_location;
            var storage = job.tool.group.storage;
            if (storage != null && !FileUtils.test (Path.get_dirname (path), FileTest.IS_DIR)) {
                Error? failure = null;
                FlatpakStorageGrant? grant = null;
                SourceFunc resume = ensure_destination_reservation.callback;
                new Thread<void> ("tool-storage-initialize", () => {
                    try {
                        var collection = storage.collection_for_path (job.tool.group, path);
                        if (collection != null && collection.primary)
                            storage.ensure_collection_with_access (collection, (required) => grant = required);
                    } catch (Error e) {
                        failure = e;
                    }
                    Idle.add ((owned) resume);
                });
                yield;
                if (job.canceled || path != job.install_location)
                    return ReturnCode.EXTRACTION_FAILED;
                if (failure != null) {
                    job.flatpak_storage_grant = grant;
                    return storage_failure (job, (!) failure);
                }
            }
            var code = reserve_target (job, path);
            if (code == ReturnCode.RUNNER_NOT_INSTALLED) {
                if (!yield Utils.Filesystem.create_directory_async (Path.get_dirname (path)))
                    return ReturnCode.FILESYSTEM_ERROR;
                if (job.canceled || job.install_location != path)
                    return ReturnCode.EXTRACTION_FAILED;
                code = reserve_target (job, path);
                if (code == ReturnCode.RUNNER_NOT_INSTALLED)
                    return ReturnCode.FILESYSTEM_ERROR;
            }
            if (code != ReturnCode.RUNNER_INSTALLED)
                return code;

            // The destination parent may have been created after the
            // provisional reservation, including for an earlier variant path.
            var pending = new Gee.ArrayList<string> ();
            foreach (var entry in active_operations.entries)
                if (entry.value == job && !destination_locks.has_key (entry.key))
                    pending.add (entry.key);
            foreach (var key in pending) {
                code = reserve_target (job, key, true);
                if (code != ReturnCode.RUNNER_INSTALLED)
                    return code;
            }
            return ReturnCode.RUNNER_INSTALLED;
        }

        // Provider archives are the only jobs whose assets originate from a
        // release variant.  Resolve them once at this service boundary before
        // an operation, download, cache transaction, or filesystem change can
        // begin; SteamTinkerLaunch retains its independent workflow.
        internal ReturnCode resolve_provider_install_variant (
            InstallJob job,
            out bool missing_explicit_selection
        ) {
            missing_explicit_selection = false;
            if (!(job.tool is Models.Tools.ProviderTool) || job.steam_tinker_launch_context != null)
                return ReturnCode.RUNNER_INSTALLED;

            var resolution = Models.VariantSelector.resolve_installation_variant (
                job.release, job.selected_variant_id, job.selected_variant_name, Globals.CPU_CAPABILITIES
            );
            if (resolution.variant == null) {
                missing_explicit_selection = resolution.has_explicit_selection &&
                    resolution.matching_variant == null;
                return ReturnCode.INCOMPATIBLE_VARIANT;
            }

            var provider_tool = (Models.Tools.ProviderTool) job.tool;
            if (!configured_variant_is_compatible (
                    provider_tool, (!) resolution.variant, Globals.CPU_CAPABILITIES))
                return ReturnCode.INCOMPATIBLE_VARIANT;

            job.apply_selected_release_variant ((!) resolution.variant);
            return ReturnCode.RUNNER_INSTALLED;
        }

        private bool configured_variant_is_compatible (
            Models.Tools.ProviderTool tool,
            Models.Variant release_variant,
            Models.CpuCapabilities capabilities
        ) {
            Models.Variant? matching_name = null;
            foreach (var configured_variant in tool.variants) {
                if (configured_variant.id == release_variant.id)
                    return configured_variant.is_compatible_with (capabilities);
                if (matching_name == null && configured_variant.name == release_variant.name)
                    matching_name = configured_variant;
            }
            return matching_name == null || ((!) matching_name).is_compatible_with (capabilities);
        }

        private async ReturnCode execute_install (
            InstallJob job,
            InstallationWorkflow workflow,
            bool replace_existing
        ) {
            var operation_kind = updating_operation_kind (job, replace_existing);
            var operation_context = process_operation_context (
                job, operation_kind, mutates_existing_destination (job, workflow, replace_existing)
            );
            var inspection = yield compatibility_process_guard.inspect (operation_context);
            var guard_code = process_inspection_return_code (inspection, operation_context);
            if (guard_code != ReturnCode.RUNNER_INSTALLED) {
                report_process_inspection_result (inspection);
                return guard_code;
            }
            if (job.canceled)
                return ReturnCode.EXTRACTION_FAILED;
            Utils.DownloadManager.instance.add_download (job);

            var code = ReturnCode.FILESYSTEM_ERROR;
            Utils.CacheManager.Operation? cache_operation = null;
            try {
                cache_operation = yield Utils.CacheManager.begin_cache_operation (job.get_cancellable ());
                code = yield workflow.install (job, replace_existing);
            } catch (Error e) {
                job.error_message = e.message;
                if (e is IOError.CANCELLED)
                    code = ReturnCode.EXTRACTION_FAILED;
            } finally {
                if (cache_operation != null)
                    cache_operation.release ();
            }
            yield Utils.CacheManager.prune (Globals.CACHE_PATH, true);
            // Keep the active entry through the outer operation's finalization.
            return code;
        }

        internal async ReturnCode check_final_process_state (
            InstallJob job,
            CompatibilityProcessOperationKind operation_kind,
            bool mutates_existing_destination
        ) {
            /* This closes the long download/extract/stage window.  It cannot
             * provide kernel-level locking against a process starting in the
             * final instructions between this snapshot and the mutation. */
            var context = process_operation_context (
                job, operation_kind, mutates_existing_destination
            );
            var inspection = yield compatibility_process_guard.inspect (context);
            var code = process_inspection_return_code (inspection, context);
            if (code != ReturnCode.RUNNER_INSTALLED) {
                report_process_inspection_result (inspection);
                return code;
            }
            return yield check_gaming_boundary (job);
        }

        internal async ReturnCode check_gaming_boundary (InstallJob job) {
            if (job.gaming_policy == null)
                return ReturnCode.RUNNER_INSTALLED;
            if (job.timer_update)
                return yield job.gaming_policy.timer_boundary ();
            return yield job.gaming_policy.companion_boundary ();
        }

        private ReturnCode process_inspection_return_code (
            CompatibilityProcessInspectionResult inspection,
            CompatibilityProcessOperationContext context
        ) {
            switch (inspection.status) {
            case CompatibilityProcessInspectionStatus.ACTIVE:
                return ReturnCode.RUNNERS_IN_USE;
            case CompatibilityProcessInspectionStatus.UNKNOWN:
                return context.mutates_existing_destination
                    ? ReturnCode.PROCESS_INSPECTION_FAILED : ReturnCode.RUNNER_INSTALLED;
            default:
                return ReturnCode.RUNNER_INSTALLED;
            }
        }

        private bool mutates_existing_destination (
            InstallJob job,
            InstallationWorkflow workflow,
            bool replace_existing
        ) {
            if (workflow != standard_archive_workflow)
                return true;
            return replace_existing && (
                FileUtils.test (job.install_location, FileTest.EXISTS) ||
                FileUtils.test (job.install_location, FileTest.IS_SYMLINK)
            );
        }

        private CompatibilityProcessOperationKind updating_operation_kind (
            InstallJob job,
            bool replace_existing
        ) {
            if (job.state == InstallJob.State.BUSY_UPDATING)
                return CompatibilityProcessOperationKind.UPDATE;
            return replace_existing
                ? CompatibilityProcessOperationKind.REPLACEMENT
                : CompatibilityProcessOperationKind.INSTALL;
        }

        private CompatibilityProcessOperationContext process_operation_context (
            InstallJob job,
            CompatibilityProcessOperationKind operation_kind,
            bool mutates_existing_destination
        ) {
            var launcher = job.tool.group.launcher;
            return new CompatibilityProcessOperationContext (
                operation_kind,
                job.install_location,
                launcher.family_id,
                launcher.instance_id,
                launcher.tool_target_family_id,
                launcher.tool_target_id,
                mutates_existing_destination
            );
        }

        private void report_process_inspection_result (
            CompatibilityProcessInspectionResult inspection,
            bool continuing = false
        ) {
            if (inspection.status == CompatibilityProcessInspectionStatus.ACTIVE &&
                inspection.blocker != null) {
                var blocker = (!) inspection.blocker;
                debug (
                    "Compatibility process %d blocks this operation: %s",
                    blocker.pid, "%s (%s)".printf (
                        blocker.executable_path,
                        inspection.blocker_reason.to_string ()
                    )
                );
                return;
            }
            if (inspection.status == CompatibilityProcessInspectionStatus.UNKNOWN) {
                debug (
                    "%s process inspection failure: %s",
                    continuing ? "Ignoring for a new destination" : "Blocking on",
                    inspection.inspection_error ?? "unknown error"
                );
            }
        }

        private bool has_removable_state (InstallJob job) {
            if (job.steam_tinker_launch_context == null)
                return FileUtils.test (job.install_location, FileTest.EXISTS);
            var context = (!) job.steam_tinker_launch_context;
            return FileUtils.test (context.base_location, FileTest.EXISTS)
                || FileUtils.test (context.link_location, FileTest.EXISTS)
                || FileUtils.test (context.config_location, FileTest.EXISTS)
                || FileUtils.test (context.manual_remove_location, FileTest.EXISTS);
        }

        private Models.SteamChangeKind removal_change_kind (InstallJob job) {
            return job.steam_tinker_launch_context != null
                ? Models.SteamChangeKind.STEAMTINKERLAUNCH_CHANGED
                : Models.SteamChangeKind.COMPATIBILITY_TOOL_REMOVED;
        }

        private static ReturnCode storage_failure (InstallJob job, Error error) {
            job.error_message = error.message;
            if (error is IOError.NOT_MOUNTED)
                return ReturnCode.STORAGE_UNAVAILABLE;
            return (error is IOError.BUSY) ? ReturnCode.OPERATION_IN_PROGRESS : ReturnCode.FILESYSTEM_ERROR;
        }

        private async void record_storage_build (InstallJob job, bool removed) {
            var storage = job.tool.group.storage;
            if (storage == null)
                return;
            SourceFunc resume = record_storage_build.callback;
            new Thread<void> ("tool-storage-record", () => {
                try {
                    storage.record_build (job, job.verified_archive_digest, removed);
                } catch (Error e) {
                    warning ("Could not save the tool storage record: %s", e.message);
                }
                Idle.add ((owned) resume);
            });
            yield;
        }

        internal async void check_collection_processes (ToolCollection collection) throws Error {
            foreach (var group in collection.groups) {
                var launcher = group.launcher;
                var context = new CompatibilityProcessOperationContext (CompatibilityProcessOperationKind.REPLACEMENT,
                    collection.root, launcher.family_id, launcher.instance_id,
                    launcher.tool_target_family_id, launcher.tool_target_id, true);
                var inspection = yield compatibility_process_guard.inspect (context);
                var code = process_inspection_return_code (inspection, context);
                if (code != ReturnCode.RUNNER_INSTALLED)
                    throw new IOError.BUSY (get_return_code_message (code));
            }
        }

        internal bool record_collection_change (ToolCollection collection) throws Error {
            foreach (var group in collection.groups) {
                var target = group.launcher.get_steam_restart_target ();
                if (target == null)
                    continue;
                var kind = Models.SteamChangeKind.COMPATIBILITY_TOOL_UPDATED_OR_REPLACED;
                var receipt = new Models.SteamChangeReceipt (target, kind,
                    Models.SteamChangeReceipt.default_requirement_for_kind (kind),
                    collection.root, "", collection.title ());
                if (steam_change_recorder == null)
                    return false;
                if (steam_change_recorder.record (receipt) == SteamRestartRecordResult.PERSISTENCE_FAILED)
                    throw new IOError.FAILED (_("The collection moved, but the Steam restart reminder could not be saved."));
                return true;
            }
            return false;
        }

        private void record_successful_change (InstallJob job, Models.SteamChangeKind kind) {
            var recorder = steam_change_recorder;
            var launcher = job.tool.group.launcher;
            if (recorder == null)
                return;
            var target = launcher.get_steam_restart_target ();
            if (target == null && !launcher.shared_steam_targets.is_empty) {
                var root = Path.get_dirname (operation_target (job.install_location));
                target = launcher.shared_steam_target (root);
            }
            if (target == null || !job.mark_steam_change_recorded (kind))
                return;
            var resource_key = Filename.canonicalize (job.install_location, null);
            var receipt = new Models.SteamChangeReceipt (
                (!) target, kind, Models.SteamChangeReceipt.default_requirement_for_kind (kind),
                resource_key, job.tool.id, job.displayed_title
            );
            var result = recorder.record (receipt);
            job.has_steam_restart_record_result = true;
            job.steam_restart_record_result = result;
            if (result != SteamRestartRecordResult.PERSISTENCE_FAILED)
                return;
            job.steam_restart_warning = _ ("The compatibility tool changed, but the Steam restart reminder could not be saved.");
            steam_restart_recording_failed (job, (!) job.steam_restart_warning);
        }

        // This is the one workflow-selection point.  SteamTinkerLaunch is
        // identified by its composed context, never by provider or widget.
        private InstallationWorkflow select_workflow (InstallJob job) {
            if (job.mode == InstallJob.Mode.TINKER_GAME)
                return tinker_game_workflow;
            if (job.steam_tinker_launch_context != null)
                return steam_tinker_launch_workflow;
            return standard_archive_workflow;
        }
    }
}
