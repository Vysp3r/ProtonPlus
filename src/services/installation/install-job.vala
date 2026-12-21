namespace ProtonPlus.Services {
    /// A target-bound, observable installation lifecycle.  A Release remains
    /// reusable catalog data; workflows turn this target into an installed
    /// directory while the job exposes progress and completion to UI and CLI.
    public class InstallJob : Object {
        public enum Step {
            NOTHING,
            CHECKING_RELEASE,
            PREPARING,
            DOWNLOADING,
            EXTRACTING,
            MOVING,
            FINALIZING,
            REMOVING,
            VERIFYING_SHARED,
            LINKING,
        }

        public enum State {
            NOT_INSTALLED,
            UPDATE_AVAILABLE,
            UP_TO_DATE,
            BUSY_INSTALLING,
            BUSY_REMOVING,
            BUSY_UPDATING,
        }

        public enum Mode {
            VERSIONED,
            LATEST,
            STEAM_TINKER_LAUNCH,
            TINKER_GAME,
        }

        public Models.Release release { get; private set; }
        public Models.Tool tool { get; private set; }
        public Mode mode { get; private set; default = Mode.VERSIONED; }
        public Models.Assets.Asset selected_asset { get; private set; }
        public Models.Providers.ArchiveInstallRequirement archive_install_requirement { get; private set; default = Models.Providers.ArchiveInstallRequirement.STANDARD; }
        public string? selected_variant_name { get; private set; default = null; }
        public string? selected_variant_id { get; private set; default = null; }
        public string recovery_steam_key { get; set; default = ""; }
        internal string recovery_archive_digest = "";
        internal string verified_archive_digest = "";
        public string install_location { get; private set; default = ""; }
        private string? installation_location_override = null;
        internal string? retry_target { get; set; default = null; }
        internal bool require_cached_archive { get; set; default = false; }
        // A replacement backup is a short-lived handoff from the archive
        // transaction to its update finalization, never persisted job state.
        internal Models.ReleaseCatalog.LatestLookupBatch? release_lookup_batch;
        internal Cancellable? release_lookup_cancellable;

        internal GamingUpdatePolicy? gaming_policy;
        internal bool timer_update;
        internal CompanionSlotSnapshot? companion_snapshot;
        internal CompanionToolSlot? companion_slot;
        internal Models.Release? companion_release;
        internal string? companion_variant;
        internal string? companion_asset_id;

        internal string? replacement_backup_path { get; set; default = null; }
        public SteamTinkerLaunchContext? steam_tinker_launch_context { get; private set; default = null; }

        private Cancellable operation_cancellable = new Cancellable ();
        private bool _canceled = false;
        internal uint cancel_generation { get; private set; }
        public bool canceled {
            get { return _canceled; }
            set {
                if (value)
                    cancel_generation++;
                if (_canceled == value)
                    return;
                _canceled = value;
                if (_canceled)
                    operation_cancellable.cancel ();
                notify_property ("canceled");
            }
        }

        public string? progress { get; internal set; default = null; }
        internal int64? download_percentage { get; private set; }
        public Utils.Web.DownloadPhase download_phase { get; private set; default = Utils.Web.DownloadPhase.DOWNLOADING; }
        public int download_attempt { get; private set; default = 1; }
        public int retry_delay_seconds { get; private set; default = 0; }
        public string download_status {
            owned get {
                switch (download_phase) {
                case Utils.Web.DownloadPhase.WAITING_FOR_CONNECTION:
                    return _("Waiting for connection");
                case Utils.Web.DownloadPhase.WAITING:
                    return ngettext ("Waiting to retry in %d second (attempt %d)",
                                     "Waiting to retry in %d seconds (attempt %d)", retry_delay_seconds)
                        .printf (retry_delay_seconds, download_attempt);
                case Utils.Web.DownloadPhase.RECONNECTING:
                    return _("Reconnecting (attempt %d)").printf (download_attempt);
                default:
                    return _("Downloading");
                }
            }
        }
        public double speed_kbps { get; internal set; default = 0.0; }
        public double seconds_remaining { get; internal set; default = -1.0; }
        public bool is_percent { get; internal set; default = false; }
        public bool is_finished { get; internal set; default = false; }
        public bool install_success { get; internal set; default = false; }
        public string? error_message { get; internal set; default = null; }
        internal FlatpakStorageGrant? flatpak_storage_grant;
        public string? cleanup_warning { get; internal set; default = null; }
        /* Recording a restart reminder is advisory.  Keep its outcome on the
         * job so CLI and tests can report it without changing install success. */
        public bool has_steam_restart_record_result { get; internal set; default = false; }
        public SteamRestartRecordResult steam_restart_record_result { get; internal set; default = SteamRestartRecordResult.ALREADY_SATISFIED; }
        public string? steam_restart_warning { get; internal set; default = null; }
        private Models.SteamChangeKind? recorded_steam_change_kind = null;
        public State state { get; internal set; default = State.NOT_INSTALLED; }
        private Step _step = Step.NOTHING;
        internal Step last_step { get; private set; default = Step.NOTHING; }
        public Step step {
            get { return _step; }
            internal set {
                _step = value;
                if (value != Step.NOTHING)
                    last_step = value;
            }
        }
        public signal void progress_updated ();

        internal static string step_label (Step step, bool updating) {
            switch (step) {
            case Step.CHECKING_RELEASE:
                return _("Checking for a release");
            case Step.PREPARING:
                return updating ? _("Preparing update") : _("Preparing installation");
            case Step.DOWNLOADING:
                return _("Downloading");
            case Step.EXTRACTING:
                return _("Extracting");
            case Step.MOVING:
                return _("Moving");
            case Step.FINALIZING:
                return _("Finalizing the update");
            case Step.VERIFYING_SHARED:
                return _("Verifying shared files");
            case Step.LINKING:
                return _("Linking");
            case Step.REMOVING:
                return _("Removing");
            default:
                return "";
            }
        }

        internal void shared_step (Step current) {
            progress = null;
            download_percentage = null;
            is_percent = false;
            speed_kbps = 0;
            seconds_remaining = -1;
            step = current;
            progress_updated ();
            Utils.DownloadManager.instance.progress_updated (this);
        }

        public string operation_step_text () {
            if (canceled)
                return _("Cancelling");
            if (step == Step.DOWNLOADING)
                return download_status;
            var current = step;
            if (current == Step.NOTHING || current == Step.PREPARING)
                current = state == State.BUSY_REMOVING ? Step.REMOVING : Step.PREPARING;
            return step_label (current, state == State.BUSY_UPDATING);
        }

        public InstallJob (
            Models.Release release,
            Models.Tool tool,
            Mode mode = Mode.VERSIONED,
            string? installation_location_override = null,
            string? steam_tinker_launch_home_override = null
        ) {
            this.release = release;
            this.tool = tool;
            this.installation_location_override = installation_location_override;
            selected_asset = release.asset;
            var provider_tool = tool as Models.Tools.ProviderTool;
            if (provider_tool != null)
                archive_install_requirement = provider_tool.archive_requirement_for_release (release);
            var is_steam_tinker_launch = mode == Mode.STEAM_TINKER_LAUNCH ||
                release.kind == Models.Release.Kind.STEAM_TINKER_LAUNCH;
            this.mode = is_steam_tinker_launch ? Mode.STEAM_TINKER_LAUNCH : mode;

            if (release.kind == Models.Release.Kind.TINKER_GAME || mode == Mode.TINKER_GAME) {
                this.mode = Mode.TINKER_GAME;
                install_location = installation_location_override ?? Path.build_filename (
                    tool.group.launcher.get_primary_managed_tool_directory (tool.group), "TinkerGame");
            } else if (is_steam_tinker_launch) {
                steam_tinker_launch_context = new SteamTinkerLaunchContext (tool, steam_tinker_launch_home_override);
                install_location = steam_tinker_launch_context.base_location;
            } else {
                update_install_location (installation_location_override);
            }

            refresh_state ();
        }

        public string title {
            owned get {
                if (mode == Mode.LATEST)
                    return "%s Latest".printf (tool.title);
                return release.title;
            }
        }

        public string displayed_title {
            owned get {
                var context = steam_tinker_launch_context;
                if (context == null)
                    return title;
                if (context.local_date != "")
                    return "%s (%s)".printf (title, context.local_date);
                if (context.latest_date != "")
                    return "%s (%s)".printf (title, context.latest_date);
                return title;
            }
        }

        public string usage_name {
            owned get {
                if (mode == Mode.TINKER_GAME)
                    return "Proton-tg";
                if (steam_tinker_launch_context != null)
                    return "Proton-stl";
                return title;
            }
        }

        public string operation_id {
            owned get {
                // Managed Latest and SteamTinkerLaunch targets may replace
                // their remote Release while the job is active.  Their
                // identity must therefore describe the installation slot,
                // not the currently fetched upstream version, so a revisited
                // view can resolve the in-flight job reliably.
                var release_identity = mode == Mode.VERSIONED
                    ? (release.upstream_release_id != "" ? release.upstream_release_id : release.source_tag)
                    : mode == Mode.LATEST ? "latest" : mode == Mode.TINKER_GAME ? "tinkergame" : "steam-tinker-launch";
                var variant_id = selected_variant_identity ();
                return "%s/%s/%s/%s/%s".printf (
                    tool.group.launcher.tool_target_id,
                    tool.id,
                    mode_id (),
                    release_identity,
                    variant_id
                );
            }
        }

        private string mode_id () {
            switch (mode) {
            case Mode.TINKER_GAME:
                return "tinkergame";
            case Mode.LATEST:
                return "latest";
            case Mode.STEAM_TINKER_LAUNCH:
                return "steam-tinker-launch";
            default:
                return "versioned";
            }
        }

        public string get_usage_identifier () {
            if (steam_tinker_launch_context != null || mode == Mode.TINKER_GAME)
                return usage_name;

            var installed_identifier = tool.group.installed_tool_inventory
                .get_usage_identifier_for_path (install_location);
            if (installed_identifier != null && installed_identifier != "")
                return (!) installed_identifier;

            var provider_tool = tool as Models.Tools.ProviderTool;
            if (provider_tool != null) {
                var directory_name = effective_directory_name (provider_tool);
                if (directory_name != "")
                    return directory_name;
            }
            return usage_name;
        }

        public void set_selected_variant (
            string? variant_name,
            Models.Assets.Asset? asset = null,
            string? variant_id = null
        ) {
            freeze_notify ();
            selected_variant_name = variant_name;
            selected_variant_id = variant_id;
            if (asset != null)
                selected_asset = asset;
            update_install_location (null);
            refresh_state ();
            thaw_notify ();
        }

        public void set_release_for_update (Models.Release release) {
            var previous_variant_id = selected_variant_id;
            var previous_variant_name = selected_variant_name;
            this.release = release;
            selected_asset = release.asset;
            selected_variant_id = previous_variant_id;
            selected_variant_name = previous_variant_name;
            var selected = selected_variant ();
            if (selected != null && selected.download_url != null && selected.download_url != "")
                apply_selected_release_variant (selected);
            update_install_location (null);
            notify_property ("release");
            notify_property ("selected-asset");
            notify_property ("selected-variant-name");
            notify_property ("selected-variant-id");
        }

        public async ReturnCode install () {
            return yield InstallationService.instance.install (this, false);
        }

        public async ReturnCode install_replacement () {
            return yield InstallationService.instance.install (this, true);
        }

        public async ReturnCode update () {
            return yield InstallationService.instance.update (this);
        }

        public async ReturnCode remove (bool notify_removal = false) {
            return yield InstallationService.instance.remove (this, notify_removal);
        }

        internal async ReturnCode remove_with_lutris_review (LutrisRemovalReview? review) {
            return yield InstallationService.instance.remove (this, true, review);
        }

        // Small overridable I/O seams keep transaction characterization tests
        // local without making InstallJob own a filesystem transaction.
        public virtual async bool download_archive (string url, string path, out string? error_message) {
            // Snapshot before any yield so retries keep the same endpoint.
            string request_url;
            try {
                request_url = Utils.GitHubDownloadMirror.resolve (url, Globals.SETTINGS == null ? "" :
                    Globals.SETTINGS.get_string (Utils.GitHubDownloadMirror.SETTINGS_KEY));
            } catch (Error e) {
                error_message = e.message;
                return false;
            }
            return yield Utils.PartialDownloadCache.download (selected_asset, request_url, path, operation_cancellable, report_progress, report_recovery, out error_message);
        }

        public virtual async string? extract_archive (string workspace, string name, string extension, bool flat) {
            return yield Utils.Filesystem.extract (workspace, name, extension, operation_cancellable, flat);
        }

        public virtual async bool promote_staged_installation (string staged_install_path) {
            return yield Utils.Filesystem.move_directory_atomic (staged_install_path, install_location);
        }

        public virtual async bool delete_replacement_backup (string path) {
            return yield Utils.Filesystem.delete_directory (path);
        }

        internal Cancellable get_cancellable () {
            return operation_cancellable;
        }

        internal void begin_operation () {
            _canceled = false;
            operation_cancellable = new Cancellable ();
            replacement_backup_path = null;
            recorded_steam_change_kind = null;
            verified_archive_digest = "";
            is_finished = false;
            install_success = false;
            error_message = null;
            flatpak_storage_grant = null;
            cleanup_warning = null;
            step = Step.NOTHING;
            last_step = Step.NOTHING;
            progress = null;
            download_percentage = null;
            download_phase = Utils.Web.DownloadPhase.DOWNLOADING;
            download_attempt = 1;
            retry_delay_seconds = 0;
            speed_kbps = 0.0;
            seconds_remaining = -1.0;
            is_percent = false;
            notify_property ("canceled");
        }

        /* Archive/workflow layers can both observe a successful update.  One
         * job operation may yield only one receipt of each physical change
         * kind; the next operation resets this marker in begin_operation(). */
        internal bool mark_steam_change_recorded (Models.SteamChangeKind kind) {
            if (recorded_steam_change_kind == kind)
                return false;
            recorded_steam_change_kind = kind;
            return true;
        }

        // Keep the busy state until the service has finished cleanup and
        // removed the operation from the manager.  Only then may the row
        // inspect the filesystem again and return to its idle actions.
        internal void finish_operation () {
            if (state == State.BUSY_INSTALLING || state == State.BUSY_REMOVING || state == State.BUSY_UPDATING)
                state = State.NOT_INSTALLED;
            refresh_state ();
        }

        internal void report_recovery (Utils.Web.DownloadPhase phase, int attempt, int delay) {
            download_phase = phase;
            download_attempt = attempt;
            retry_delay_seconds = delay;
            speed_kbps = 0;
            seconds_remaining = -1;
            progress_updated ();
            Utils.DownloadManager.instance.progress_updated (this);
        }

        internal void report_progress (bool is_percent, int64 progress, double speed_kbps, double? remaining_seconds) {
            this.is_percent = is_percent;
            download_percentage = is_percent ? (int64?) progress : null;
            this.progress = is_percent ? "%s%%".printf (progress.to_string ()) : format_size (progress);
            this.speed_kbps = speed_kbps;
            this.seconds_remaining = remaining_seconds ?? -1.0;
            progress_updated ();
            Utils.DownloadManager.instance.progress_updated (this);
        }

        public void refresh_state () {
            if (state == State.BUSY_INSTALLING || state == State.BUSY_REMOVING || state == State.BUSY_UPDATING)
                return;
            InstallationService.instance.refresh_job_state (this);
        }

        internal void apply_selected_release_variant (Models.Variant variant) {
            selected_variant_id = variant.id;
            selected_variant_name = variant.name;
            var asset = variant.resolved_asset ();
            if (asset != null)
                selected_asset = asset;
            update_install_location (null);
            notify_property ("selected-asset");
            notify_property ("selected-variant-name");
            notify_property ("selected-variant-id");
        }

        internal string selected_variant_identity () {
            if (selected_variant_id != null && selected_variant_id != "")
                return (!) selected_variant_id;
            var selected = selected_variant ();
            if (selected != null)
                return selected.id;
            foreach (var variant in release.variants) {
                if (variant.is_default)
                    return variant.id;
            }
            return "";
        }

        internal string effective_directory_name_for_state () {
            var provider_tool = tool as Models.Tools.ProviderTool;
            return provider_tool != null ? effective_directory_name (provider_tool) : "";
        }

        internal Models.Variant? selected_variant () {
            if (selected_variant_id != null && selected_variant_id != "") {
                foreach (var variant in release.variants) {
                    if (variant.id == selected_variant_id)
                        return variant;
                }
            }
            if (selected_variant_name == null || selected_variant_name == "")
                return null;
            foreach (var variant in release.variants) {
                if (variant.name == selected_variant_name)
                    return variant;
            }
            return null;
        }

        private string effective_directory_name (Models.Tools.ProviderTool provider_tool) {
            return provider_tool.get_directory_name (title, selected_variant (), mode == Mode.VERSIONED && release.is_preview);
        }

        private void update_install_location (string? override_location) {
            if (steam_tinker_launch_context != null || mode == Mode.TINKER_GAME)
                return;
            if (retry_target != null) {
                install_location = (!) retry_target;
                return;
            }
            if (installation_location_override != null) {
                install_location = (!) installation_location_override;
                return;
            }
            if (override_location != null) {
                install_location = override_location;
                return;
            }
            var provider_tool = tool as Models.Tools.ProviderTool;
            if (provider_tool == null)
                return;
            if (mode == Mode.LATEST) {
                var inventory = tool.group.installed_tool_inventory;
                var installed = inventory.get_latest_installation (provider_tool, selected_variant ());
                if (installed != null) {
                    install_location = installed.path;
                    return;
                }
                var backup = inventory.get_latest_installation (provider_tool, selected_variant (), true);
                if (backup != null) {
                    install_location = backup.path.substring (0, backup.path.length - " Backup".length);
                    return;
                }
            }
            if (mode == Mode.VERSIONED && tool.group.launcher is Models.Launchers.Lutris) {
                var installed = tool.group.installed_tool_inventory.find_versioned_installation (
                    provider_tool, release, selected_variant ());
                if (installed != null) {
                    install_location = installed.path;
                    return;
                }
            }
            install_location = Path.build_filename (
                tool.group.launcher.get_primary_managed_tool_directory (tool.group),
                effective_directory_name (provider_tool)
            );
        }
    }
}
