namespace AppTests.CliTest {
    using GLib;
    using ProtonPlus;
    using ProtonPlus.Models;
    using ProtonPlus.Models.Providers;
    using ProtonPlus.Models.Tools;
    using ProtonPlus.Providers.Sources;
    using ProtonPlus.Services;

    private enum FixtureJobBehavior { NORMAL, CANCEL_DOWNLOAD, FAIL_PROMOTION }

    private class FetchProbe : Object {
        public int active;
        public int peak;

        public async void wait (uint delay_ms) {
            active++;
            peak = int.max (peak, active);
            Timeout.add (delay_ms, wait.callback);
            yield;
            active--;
        }
    }

    private class StaticReleaseSource : Object, ReleaseSource {
        private Release release;
        public ReturnCode? failure { get; set; }
        public int requests { get; private set; default = 0; }
        public FetchProbe? probe;
        public uint delay_ms = 1;

        public StaticReleaseSource (Release release, ReturnCode? failure = null) {
            this.release = release;
            this.failure = failure;
        }

        public async ReleasePageResult fetch_page (
            ProviderDefinition definition, int requested_page, int limit, Cancellable? cancellable = null
        ) {
            requests++;
            if (probe != null)
                yield probe.wait (delay_ms);
            if (failure != null)
                return ReleasePageResult.failure ((!) failure);
            var releases = new Gee.LinkedList<Release> ();
            releases.add (release);
            return ReleasePageResult.success (new ReleasePage (releases, requested_page + 1, false));
        }
    }

    private class FixtureSteamLauncher : Launcher {
        private SteamRestartTarget target;

        public FixtureSteamLauncher (string root) {
            base ("Steam fixture", InstallationTypes.SYSTEM, "", { root }, "fixture-steam",
                null, root, "steam", "steam-system");
            target = SteamRestartTarget.for_native (root, "Steam", "steam.desktop");
        }

        public override SteamRestartTarget? get_steam_restart_target () {
            return target;
        }
    }

    // Lutris uses the same physical /runners/wine directory for Proton and
    // Wine, while DXVK and VKD3D live under /runtime/.
    // Keep all paths inside the temporary fixture, never the user's Lutris.
    private class FixtureLutrisLauncher : Launcher {
        public FixtureLutrisLauncher (string root) {
            base ("Lutris", InstallationTypes.SYSTEM, "", { root }, "lutris",
                null, root, "lutris", "lutris-system");
        }
    }

    private class RecordingSteamChange : Object, SteamChangeRecorder {
        public SteamRestartRecordResult next_result = SteamRestartRecordResult.ADDED;
        public Gee.List<SteamChangeReceipt> receipts = new Gee.ArrayList<SteamChangeReceipt> ();
        public SteamRestartStateStore? state_store;

        public SteamRestartRecordResult record (SteamChangeReceipt receipt) {
            receipts.add (receipt);
            if (state_store != null && next_result != SteamRestartRecordResult.PERSISTENCE_FAILED) {
                var records = state_store.load ().records;
                records.add (new SteamRestartPendingRecord (receipt, receipt.changed_at, receipt.changed_at, 1, null));
                assert (state_store.save (records));
            }
            return next_result;
        }
    }

    private class EmptyCompatibilityProcessQuery : Object, CompatibilityProcessQueryBackend {
        public async CompatibilityProcessInspectionResult inspect_processes () {
            return CompatibilityProcessInspectionResult.clear ();
        }
    }

    private class TargetCompatibilityProcessQuery : Object, CompatibilityProcessQueryBackend {
        private string target;

        public TargetCompatibilityProcessQuery (string target) {
            this.target = target;
        }

        public async CompatibilityProcessInspectionResult inspect_processes () {
            var executable = Path.build_filename (target, "files", "bin", "wine-preloader");
            var argv = new Gee.ArrayList<string> ();
            argv.add (executable);
            argv.add ("/games/game.EXE");
            var records = new Gee.ArrayList<CompatibilityProcessRecord> ();
            records.add (new CompatibilityProcessRecord (5150, executable, argv));
            return CompatibilityProcessInspectionResult.clear (records);
        }
    }

    private class FixtureJob : InstallJob {
        private FixtureJobBehavior behavior;

        public FixtureJob (
            Release release,
            ProviderTool tool,
            Mode mode,
            string? installation_location,
            FixtureJobBehavior behavior
        ) {
            base (release, tool, mode, installation_location);
            this.behavior = behavior;
        }

        public override async bool download_archive (string url, string path, out string? error_message) {
            if (behavior != FixtureJobBehavior.CANCEL_DOWNLOAD)
                return yield base.download_archive (url, path, out error_message);
            Utils.Filesystem.create_file (path, "partial fixture download");
            canceled = true;
            error_message = "Download canceled";
            return false;
        }

        public override async bool promote_staged_installation (string staged_install_path) {
            if (behavior == FixtureJobBehavior.FAIL_PROMOTION)
                return false;
            return yield base.promote_staged_installation (staged_install_path);
        }
    }

    private class FixtureHandler : ProtonPlus.CLI.Handler {
        private FixtureJobBehavior behavior;
        public InstallJob? last_job { get; private set; default = null; }
        public string[] selections = {};
        private int selection_index = 0;

        public FixtureHandler (Gee.LinkedList<Launcher> launchers,
            FixtureJobBehavior behavior = FixtureJobBehavior.NORMAL,
            ProtonPlus.CLI.CliOutputSink? output_sink = null) {
            base (launchers, output_sink ?? new ProtonPlus.CLI.RecordingCliOutputSink ());
            this.behavior = behavior;
        }

        protected override string? read_selection_input () {
            return selection_index < selections.length ? selections[selection_index++] : null;
        }

        protected override InstallJob create_install_job (
            Release release,
            ProviderTool provider_tool,
            InstallJob.Mode mode,
            string? installation_location
        ) {
            var job = new FixtureJob (release, provider_tool, mode, installation_location, behavior);
            last_job = job;
            return job;
        }
    }

    public void register_tests () {
        Test.add_func ("/cli/exit-codes", test_exit_codes);
        Test.add_func ("/cli/help-options-and-query-usage", test_help_options_and_query_usage);
        Test.add_func ("/cli/rejects-malformed-tool-commands", test_rejects_malformed_tool_commands);
        Test.add_func ("/cli/rejects-malformed-release-selection", test_rejects_malformed_release_selection);
        Test.add_func ("/cli/invalid-arguments-prevent-mutations", test_invalid_arguments_prevent_mutations);
        Test.add_func ("/cli/niche-provider-requires-opt-in", test_niche_provider_requires_opt_in);
        Test.add_func ("/cli/sarek-release-build-selection", test_sarek_release_build_selection);
        Test.add_func ("/cli/install-cached-release-while-offline", test_install_cached_release_while_offline);
        Test.add_func ("/cli/list-managed-releases", test_list_managed_releases);
        Test.add_func ("/cli/list-lutris-runners", test_list_lutris_runners);
        Test.add_func ("/cli/list-legacy-and-partial-identities", test_list_legacy_and_partial_identities);
        Test.add_func ("/cli/list-preserves-legacy-receipt", test_list_preserves_legacy_receipt);
        Test.add_func ("/cli/list-invalid-records", test_list_invalid_records);
        Test.add_func ("/cli/list-json", test_list_json);
        Test.add_func ("/cli/search-json", test_search_json);
        Test.add_func ("/cli/outdated-json", test_outdated_json);
        Test.add_func ("/cli/sync-and-cleanup", test_sync_and_cleanup);
        Test.add_func ("/cli/concurrent-release-checks", test_concurrent_release_checks);
        Test.add_func ("/cli/uninstall-inventory-path", test_uninstall_uses_inventory_path);
        Test.add_func ("/cli/bulk-update-reports-failure-and-continues", test_bulk_update_reports_failure_and_continues);
        Test.add_func ("/cli/bulk-update-restores-backup-only-installation", test_bulk_update_restores_backup_only_installation);
        Test.add_func ("/cli/bulk-update-retains-backup-beside-primary", test_bulk_update_retains_backup_beside_primary);
        Test.add_func ("/cli/steam-lifecycle-receipts", test_steam_lifecycle_receipts);
        Test.add_func ("/cli/companion/contract-and-eligibility", test_companion_check);
        Test.add_func ("/cli/companion/partial-apply-and-restart-receipts", test_companion_partial_apply);
        Test.add_func ("/cli/companion/receipt-warning", test_companion_receipt_warning);
        Test.add_func ("/cli/companion/read-restart-status", test_companion_restart_status);
        Test.add_func ("/cli/companion/preserve-variant-and-manifest-key", test_companion_preserves_identity);
        Test.add_func ("/cli/companion/deferred-game-states", test_companion_deferred);
        Test.add_func ("/cli/companion/manual-apply", test_companion_manual_apply);
        Test.add_func ("/cli/companion/final-gate-and-cancellation", test_companion_final_gate);
        Test.add_func ("/cli/companion/guarded-legacy-recovery", () => test_companion_recovery (true));
        Test.add_func ("/cli/companion/guarded-renamed-recovery", () => test_companion_recovery (false));
        Test.add_func ("/cli/companion/guarded-manual-recovery", () => test_companion_recovery (false, true));
        Test.add_func ("/cli/companion/timer-handoff", test_companion_timer_handoff);
        Test.add_func ("/cli/companion-shortcut/staged-create-and-launch-id", test_companion_shortcut);
        Test.add_func ("/cli/companion-shortcut/ambiguous-profile-and-shortcut", test_companion_shortcut_conflicts);
        Test.add_func ("/cli/companion-shortcut/preserves-existing-identity", test_companion_shortcut_preserves_existing_identity);
        Test.add_func ("/cli/companion-shortcut/native-target", test_companion_native_shortcut);
        Test.add_func ("/cli/companion-shortcut/late-id-collision", test_companion_shortcut_late_collision);
        Test.add_func ("/cli/uninstall-uses-target-aware-process-policy", test_uninstall_uses_target_aware_process_policy);
    }

    private int run_cli (string[] args, ProtonPlus.CLI.Handler? supplied_handler = null,
        ProtonPlus.CLI.CliOutputSink? output_sink = null) {
        var loop = new MainLoop ();
        var handler = supplied_handler ?? new ProtonPlus.CLI.Handler (null,
            output_sink ?? new ProtonPlus.CLI.RecordingCliOutputSink ());
        var exit_code = -1;

        handler.run.begin (args, (obj, result) => {
            exit_code = handler.run.end (result);
            loop.quit ();
        });
        loop.run ();

        return exit_code;
    }

    private string temporary_directory () {
        try {
            return DirUtils.make_tmp ("protonplus-cli-test-XXXXXX");
        } catch (FileError e) {
            critical ("Could not create test directory: %s", e.message);
            assert_not_reached ();
        }
    }

    private bool delete_directory (string path) {
        var loop = new MainLoop ();
        var deleted = false;
        Utils.Filesystem.delete_directory.begin (path, (obj, result) => {
            deleted = Utils.Filesystem.delete_directory.end (result);
            loop.quit ();
        });
        loop.run ();
        return deleted;
    }

    private Release release (string title, string tag, string url,
        VariantCompatibility? compatibility = null) {
        var value = new Release (title, "", "", new Models.Assets.Asset ("runner.zip", url),
            "", 0, "fixture-" + tag, tag);
        value.variants.add (new Models.Variant ("default", "Default", "", true, url, compatibility));
        return value;
    }

    private ProviderTool add_runner (
        Launcher launcher,
        Group group,
        string provider_id,
        string title,
        Release value,
        VariantCompatibility? compatibility = null,
        Category category = Category.PROTON,
        ReturnCode? failure = null,
        StaticReleaseSource? source = null,
        bool preview_only = false
    ) {
        var definition = new ProviderDefinition (new ProviderConfig () {
            category = category,
            source_type = SourceType.GITHUB,
            provider_id = provider_id,
            title = title,
            description = "",
            endpoint = "https://fixtures.invalid/releases",
            repository_url = "https://fixtures.invalid/source",
            sort_priority = 1,
            preview_only = preview_only,
            variants = { new VariantDefinition ("default", "Default", "$release_name", true, compatibility) },
            install_layouts = { InstallLayout.template ("default", "$release_name") }
        });
        var runner = new ProviderTool.with_catalog (
            definition, source ?? new StaticReleaseSource (value, failure), group,
            InstallLayout.template ("default", "$release_name")
        );
        group.tools.add (runner);
        return runner;
    }

    private FixtureSteamLauncher setup_launcher (
        string root,
        string provider_id,
        string title,
        Release value,
        out ProviderTool runner
    ) {
        assert (Utils.Filesystem.create_directory (root));
        assert (Utils.Filesystem.create_directory (Path.build_filename (root, "compatibilitytools.d")));
        var launcher = new FixtureSteamLauncher (root);
        var group = new Group ("Fixture", "", "/compatibilitytools.d", launcher, "fixture");
        group.tools = new Gee.LinkedList<Tool> ();
        launcher.groups = { group };
        runner = add_runner (launcher, group, provider_id, title, value);
        return launcher;
    }

    private Gee.LinkedList<Launcher> launcher_list (Launcher launcher) {
        var launchers = new Gee.LinkedList<Launcher> ();
        launchers.add (launcher);
        return launchers;
    }

    private void cache_archive (string cache, ProviderTool runner, Release release,
        string fixture = "runner.zip.base64") {
        var path = ArchiveWorkflowSupport.get_cache_archive_path (
            cache, runner.provider_id, release, release.asset.download_url, ".zip");
        assert (Utils.Filesystem.create_directory (Path.get_dirname (path)));
        try {
            FileUtils.set_data (path, Base64.decode (Utils.Filesystem.get_file_content (
                Path.build_filename ("fixtures", "archives", fixture)
            ).strip ()));
        } catch (FileError e) {
            critical ("Could not seed cached archive: %s", e.message);
            assert_not_reached ();
        }
    }

    private void seed_latest_installation (ProviderTool runner, string tag) {
        seed_latest_state (runner, "%s Latest".printf (runner.title), tag);
    }

    private string seed_latest_state (ProviderTool runner, string directory_name, string tag) {
        var directory = Path.build_filename (
            runner.group.launcher.directory, runner.group.directory, directory_name
        );
        assert (Utils.Filesystem.create_directory (directory));
        var metadata = new Utils.Metadata ();
        metadata.tag = tag;
        metadata.provider_id = runner.provider_id;
        metadata.tool_id = runner.id;
        metadata.launcher_id = runner.group.launcher.tool_target_id;
        assert (metadata.save (directory));
        return directory;
    }

    private string seed_managed_installation (
        ProviderTool runner,
        string directory_name,
        string internal_title,
        string display_title
    ) {
        var directory = Path.build_filename (
            runner.group.launcher.directory, runner.group.directory, directory_name
        );
        assert (Utils.Filesystem.create_directory (directory));

        var metadata = new Utils.Metadata ();
        metadata.provider_id = runner.provider_id;
        metadata.tool_id = runner.id;
        metadata.launcher_id = runner.group.launcher.tool_target_id;
        metadata.release_id = "fixture-%s".printf (directory_name);
        assert (metadata.save (directory));

        try {
            FileUtils.set_contents (
                Path.build_filename (directory, "compatibilitytool.vdf"),
                "\"compat_tools\"\n{\n\t\"%s\"\n\t{\n\t\t\"display_name\" \"%s\"\n\t}\n}\n".printf (
                    internal_title, display_title
                )
            );
        } catch (FileError e) {
            critical ("Could not seed compatibility tool manifest: %s", e.message);
            assert_not_reached ();
        }

        return directory;
    }

    private void configure_fixture_services (RecordingSteamChange recorder, string root) {
        InstallationService.instance.configure_steam_change_recorder (recorder);
        InstallationService.instance.configure_compatibility_process_guard (
            new CompatibilityProcessGuard (new EmptyCompatibilityProcessQuery ())
        );
        var sessions = new SteamSessionService ();
        var manager = new SteamRestartManager (sessions,
            new SteamRestartStateStore (Path.build_filename (root, "restart-state.json")));
        SteamConfigurationService.configure (new SteamConfigurationService (sessions, manager));
    }

    private void assert_single_receipt (
        RecordingSteamChange recorder,
        SteamChangeKind kind,
        FixtureSteamLauncher launcher,
        string install_location
    ) {
        assert (recorder.receipts.size == 1);
        var receipt = recorder.receipts.get (0);
        assert (receipt.kind == kind);
        var target = launcher.get_steam_restart_target ();
        assert (target != null);
        assert (receipt.target.id == ((!) target).id);
        assert (receipt.resource_key == Filename.canonicalize (install_location, null));
    }

    private void test_niche_provider_requires_opt_in () {
        var root = temporary_directory ();
        try {
            var launcher = new Launcher ("Fixture", Launcher.InstallationTypes.SYSTEM, "", { root }, "fixture");
            var group = new Group ("Proton", "", "/proton", launcher, "proton");
            var registry = new ProviderRegistry ();
            var runner = ProviderCatalog.create_tool (registry.get_by_id ("proton-anime"), group);
            group.tools = new Gee.LinkedList<Tool> ();
            group.tools.add (runner);
            group.tools.add (ProviderCatalog.create_tool (registry.get_by_id ("proton-ge"), group));
            launcher.groups = { group };

            var output = new ProtonPlus.CLI.RecordingCliOutputSink ();
            var handler = new FixtureHandler (launcher_list (launcher), FixtureJobBehavior.NORMAL, output);
            assert (run_cli ({ "protonplus", "install", launcher.instance_id, runner.provider_id, "latest" }, handler) == 1);
            assert (output.stderr_text.contains ("Enable niche tools in Preferences"));
            assert (handler.last_job == null);
            assert (run_cli ({ "protonplus", "install", launcher.instance_id, "missing" }, handler) == 1);
            assert (output.stdout_text.contains ("Proton-GE"));
            assert (!output.stdout_text.contains ("Proton-Anime"));
        } finally {
            assert (delete_directory (root));
        }
    }

    private void test_sarek_release_build_selection () {
        var root = temporary_directory ();
        var previous_cache = Globals.CACHE_PATH;
        Globals.CACHE_PATH = Path.build_filename (root, "cache");
        try {
            assert (Utils.Filesystem.create_directory (Globals.CACHE_PATH));
            var definition = new ProviderRegistry ().get_by_id ("dxvk-sarek");
            var releases = new GitHubReleaseSource ().parse_response (definition,
                Utils.Filesystem.get_file_content ("fixtures/providers/github/sarek.json"), 1, 25).require_page ().releases;
            var launcher = new Launcher ("Fixture", Launcher.InstallationTypes.SYSTEM, "", { root }, "fixture");
            var group = new Group ("DXVK", "", "/dxvk", launcher, "dxvk");
            var runner = new ProviderTool.with_catalog (definition, new StaticReleaseSource (releases[4]),
                group, definition.get_install_layout ("default"));
            group.tools = new Gee.LinkedList<Tool> ();
            group.tools.add (runner);
            launcher.groups = { group };
            assert (Utils.Filesystem.create_directory (Path.build_filename (root, "dxvk")));
            InstallationService.instance.configure_compatibility_process_guard (
                new CompatibilityProcessGuard (new EmptyCompatibilityProcessQuery ()));
            var output = new ProtonPlus.CLI.RecordingCliOutputSink ();
            var handler = new FixtureHandler (launcher_list (launcher), FixtureJobBehavior.CANCEL_DOWNLOAD, output);
            handler.selections = { "1", "2" };
            assert (run_cli ({ "protonplus", "install", launcher.instance_id, runner.provider_id }, handler) == 1);
            assert (handler.last_job.selected_variant_id == "non-async");
            assert (handler.last_job.selected_asset.download_url == releases[4].variants[1].download_url);
            assert (output.stdout_text.contains ("Standard") && output.stdout_text.contains ("Async"));
            assert (!FileUtils.test (handler.last_job.install_location, FileTest.EXISTS));
        } finally {
            Globals.CACHE_PATH = previous_cache;
            assert (delete_directory (root));
        }
    }

    private void test_install_cached_release_while_offline () {
        var root = temporary_directory ();
        var previous_cache = Globals.CACHE_PATH;
        Globals.CACHE_PATH = Path.build_filename (root, "cache");
        try {
            var releases = new Gee.LinkedList<Release> ();
            foreach (var tag in new string[] { "v2", "v1" }) {
                var asset = Models.Assets.Asset.from_download_url ("https://fixtures.invalid/" + tag + ".zip");
                var version = new Release (tag, "", "", asset, "", 0, "fixture-" + tag, tag);
                version.variants.add (new Models.Variant ("default", "Default", "$release_name",
                    true, asset.download_url, null, asset));
                releases.add (version);
            }
            var uncached = releases[0];
            var cached = releases[1];
            var launcher = new Launcher ("Fixture", Launcher.InstallationTypes.SYSTEM, "", { root }, "fixture");
            var group = new Group ("Proton", "", "/compatibilitytools.d", launcher, "proton");
            group.tools = new Gee.LinkedList<Tool> ();
            launcher.groups = { group };
            assert (Utils.Filesystem.create_directory (Path.build_filename (root, "compatibilitytools.d")));
            var source = new StaticReleaseSource (uncached, ReturnCode.CONNECTION_ISSUE);
            var runner = add_runner (launcher, group, "offline", "Offline fixture", cached, null, Category.PROTON, null, source);
            cache_archive (Globals.CACHE_PATH, runner, cached);
            var cache = new ReleaseCatalogCache (runner.id, runner.title);
            var loop = new MainLoop ();
            cache.save.begin (new ReleaseCatalogSnapshot (releases, 1, false,
                new DateTime.now_utc ().add_days (-1).format_iso8601 ()), (obj, result) => {
                assert (cache.save.end (result));
                loop.quit ();
            });
            loop.run ();

            configure_fixture_services (new RecordingSteamChange (), root);
            var output = new ProtonPlus.CLI.RecordingCliOutputSink ();
            var handler = new FixtureHandler (launcher_list (launcher), FixtureJobBehavior.CANCEL_DOWNLOAD, output);
            handler.selections = { "1" };
            var code = run_cli ({ "protonplus", "install", launcher.instance_id, runner.provider_id }, handler);
            if (code != 0)
                Test.message ("%s%s", output.stdout_text, output.stderr_text);
            assert (code == 0);
            assert (handler.last_job.release.source_tag == "v1");
            assert (FileUtils.test (handler.last_job.install_location, FileTest.IS_DIR));
            assert (!output.stdout_text.contains (uncached.title));
            assert (output.stdout_text.contains ("Showing releases with cached archives"));
            assert (source.requests == 1);

            var latest = new FixtureHandler (launcher_list (launcher));
            assert (run_cli ({ "protonplus", "install", launcher.instance_id, runner.provider_id, "latest" }, latest) != 0);
            assert (latest.last_job == null && source.requests == 2);
        } finally {
            InstallationService.reset_lifecycle_configuration_for_tests ();
            Globals.CACHE_PATH = previous_cache;
            assert (delete_directory (root));
        }
    }

    private void test_exit_codes () {
        var default_handler = new ProtonPlus.CLI.Handler ();
        assert (default_handler.output_sink is ProtonPlus.CLI.TerminalCliOutputSink);

        var usage_output = new ProtonPlus.CLI.RecordingCliOutputSink ();
        assert (run_cli ({ "protonplus" }, null, usage_output) == 1);
        assert (usage_output.stdout_text.contains ("Usage:"));
        assert (usage_output.stderr_text == "");

        var version_output = new ProtonPlus.CLI.RecordingCliOutputSink ();
        assert (run_cli ({ "protonplus", "version" }, null, version_output) == 0);
        assert (version_output.stdout_text.contains ("ProtonPlus %s".printf (Config.APP_VERSION)));
        assert (version_output.stderr_text == "");

        var help_output = new ProtonPlus.CLI.RecordingCliOutputSink ();
        assert (run_cli ({ "protonplus", "help" }, null, help_output) == 0);
        assert (help_output.stdout_text.contains ("Usage:"));
        assert (!help_output.stdout_text.contains ("ProtonPlus %s".printf (Config.APP_VERSION)));
        assert (help_output.stderr_text == "");

        var unknown_output = new ProtonPlus.CLI.RecordingCliOutputSink ();
        assert (run_cli ({ "protonplus", "unknown" }, null, unknown_output) == 1);
        assert (unknown_output.stderr_text.contains ("Unknown command 'unknown'"));
        assert (unknown_output.stdout_text.contains ("Usage:"));
    }

    private void test_help_options_and_query_usage () {
        foreach (var flag in new string[] { "--help", "-h" }) {
            var output = new CLI.RecordingCliOutputSink ();
            assert (run_cli ({ "protonplus", flag }, null, output) == 0);
            assert (output.stdout_text.contains ("Usage:"));
            assert (!output.stdout_text.contains ("\033"));
            assert (output.stderr_text == "");

            var command_output = new CLI.RecordingCliOutputSink ();
            var args = new string[] { "protonplus", "install", flag };
            assert (!CLI.changes_installed_tools (args));
            assert (run_cli (args, null, command_output) == 0);
            assert (command_output.stdout_text == "Usage: protonplus install <launcher_id> <runner_id> [latest]\n");
            assert (command_output.stderr_text == "");
        }
        foreach (var flag in new string[] { "--version", "-V" }) {
            var output = new CLI.RecordingCliOutputSink ();
            assert (run_cli ({ "protonplus", flag }, null, output) == 0);
            assert (output.stdout_text == "ProtonPlus %s\n".printf (Config.APP_VERSION));
            assert (output.stderr_text == "");
        }
        foreach (var command in new string[] { "list", "search", "outdated", "sync" }) {
            var output = new CLI.RecordingCliOutputSink ();
            assert (run_cli ({ "protonplus", command, "--bogus" }, null, output) == 1);
            assert (output.stderr_text.has_prefix ("Usage: protonplus " + command));
            assert (output.stdout_text == "");
        }
    }

    private void test_invalid_arguments_prevent_mutations () {
        var root = temporary_directory ();
        try {
            ProviderTool runner;
            var launcher = setup_launcher (root, "fixture-runner", "Fixture Runner",
                release ("v2", "v2", "https://fixtures.invalid/runner.zip"), out runner);
            var installed = seed_latest_state (runner, runner.title + " Latest", "v1");
            assert_rejected_mutation (launcher, { "protonplus", "install" });
            assert_rejected_mutation (launcher, { "protonplus", "install", launcher.instance_id, runner.provider_id, "latset" });
            assert_rejected_mutation (launcher, { "protonplus", "uninstall", launcher.instance_id, "all", "--dry-run" });
            assert_rejected_mutation (launcher, { "protonplus", "update", "all", "--dry-run" });
            assert_rejected_mutation (launcher, { "protonplus", "update", launcher.instance_id, runner.provider_id, "extra" });
            assert (CLI.changes_installed_tools ({ "protonplus", "update", "all" }));
            assert (CLI.changes_installed_tools ({ "protonplus", "uninstall", launcher.instance_id, runner.provider_id, "all" }));
            assert (CLI.changes_installed_tools ({ "protonplus", "install", launcher.instance_id, runner.provider_id, "latest" }));
            assert (Utils.Metadata.load (installed).tag == "v1");
        } finally {
            assert (delete_directory (root));
        }
    }

    private void assert_rejected_mutation (Launcher launcher, string[] args) {
        assert (!CLI.changes_installed_tools (args));
        var output = new CLI.RecordingCliOutputSink ();
        var handler = new FixtureHandler (launcher_list (launcher), FixtureJobBehavior.NORMAL, output);
        assert (run_cli (args, handler) == 1);
        assert (output.stderr_text.contains ("Usage:"));
        assert (output.stdout_text == "");
    }

    // Identity assertions ignore padding; alignment is checked separately below.
    private string compact_columns (string text) {
        try {
            return new Regex (" {2,}").replace (text.replace ("\033[1m", "").replace ("\033[0m", ""), -1, 0, "  ");
        } catch (RegexError error) {
            assert_not_reached ();
        }
    }

    private void test_list_managed_releases () {
        var root = temporary_directory ();
        try {
            ProviderTool runner;
            var launcher = setup_launcher (
                root, "ge-proton", "GE-Proton",
                release ("GE-Proton9-27", "GE-Proton9-27",
                    "https://fixtures.invalid/ge-proton.zip"),
                out runner
            );
            var latest_path = seed_latest_state (runner, "GE-Proton Latest", "GE-Proton9-27");

            var versioned_path = seed_managed_installation (
                runner, "GE-Proton9-26", "GE-Proton9-26", "Proton-GE 9-26"
            );
            var metadata = Utils.Metadata.load (versioned_path);
            metadata.tag = "GE-Proton9-26";
            assert (metadata.save (versioned_path));

            // A valid identity remains useful when the release tag is unknown.
            assert (Utils.Filesystem.create_directory (Path.build_filename (
                root, "compatibilitytools.d", "unmanaged-runner"
            )));
            var untagged_path = seed_managed_installation (
                runner, "missing-release-tag", "missing-release-tag", "No release tag"
            );

            var output = new ProtonPlus.CLI.RecordingCliOutputSink ();
            assert (run_cli ({ "protonplus", "list", launcher.instance_id },
                new FixtureHandler (launcher_list (launcher),
                    FixtureJobBehavior.NORMAL, output)) == 0);

            var listing = compact_columns (output.stdout_text);
            assert (listing.contains (
                "  ge-proton  GE-Proton9-27  GE-Proton Latest\n"
            ));
            assert (!listing.contains ("unmanaged-runner"));
            assert (listing.contains ("  ge-proton  GE-Proton9-26  Proton-GE 9-26\n"));
            assert (listing.contains ("  ge-proton  —  No release tag\n"));
            assert (listing.has_prefix ("Fixture:\n"));
            assert (!listing.contains ("No runners installed"));

            // The same directory becomes unmanaged if its receipt is removed.
            assert (FileUtils.remove (Path.build_filename (latest_path, ".protonplus")) == 0);
            assert (FileUtils.remove (Path.build_filename (versioned_path, ".protonplus")) == 0);
            assert (FileUtils.remove (Path.build_filename (untagged_path, ".protonplus")) == 0);
            var empty_output = new ProtonPlus.CLI.RecordingCliOutputSink ();
            assert (run_cli ({ "protonplus", "list", launcher.instance_id },
                new FixtureHandler (launcher_list (launcher),
                    FixtureJobBehavior.NORMAL, empty_output)) == 0);
            assert (empty_output.stdout_text.contains ("No runners installed"));
            assert (!empty_output.stdout_text.contains ("\nFixture:\n"));
        } finally {
            assert (delete_directory (root));
        }
    }

    private void test_list_lutris_runners () {
        var root = temporary_directory ();
        try {
            // Mirror Lutris's real group layout, including the shared Proton/Wine root.
            assert (Utils.Filesystem.create_directory (Path.build_filename (root, "runners", "wine")));
            assert (Utils.Filesystem.create_directory (Path.build_filename (root, "runtime", "dxvk")));
            assert (Utils.Filesystem.create_directory (Path.build_filename (root, "runtime", "vkd3d")));

            var launcher = new FixtureLutrisLauncher (root);
            assert (launcher.instance_id == "lutris-system");
            var proton = new Group ("Proton", "", "/runners/wine", launcher, "proton");
            var wine = new Group ("Wine", "", "/runners/wine", launcher, "wine");
            var dxvk = new Group ("DXVK", "", "/runtime/dxvk", launcher, "dxvk");
            var vkd3d = new Group ("VKD3D", "", "/runtime/vkd3d", launcher, "vkd3d");
            proton.tools = new Gee.LinkedList<Tool> ();
            wine.tools = new Gee.LinkedList<Tool> ();
            dxvk.tools = new Gee.LinkedList<Tool> ();
            vkd3d.tools = new Gee.LinkedList<Tool> ();
            launcher.groups = { proton, wine, dxvk, vkd3d };

            var ge_proton = add_runner (launcher, proton, "ge-proton", "GE-Proton",
                release ("GE-Proton9-27", "GE-Proton9-27", "https://fixtures.invalid/proton.zip"));
            var wine_ge = add_runner (launcher, wine, "wine-ge", "Wine-GE",
                release ("v8", "v8", "https://fixtures.invalid/wine.zip"), null, Category.WINE);
            var doitsujin = add_runner (launcher, dxvk, "dxvk-doitsujin", "DXVK (doitsujin)",
                release ("v3.1.1", "v3.1.1", "https://fixtures.invalid/dxvk.zip"), null, Category.DXVK);
            var vkd3d_proton = add_runner (launcher, vkd3d, "vkd3d-proton", "VKD3D-Proton",
                release ("v2.14", "v2.14", "https://fixtures.invalid/vkd3d.zip"), null, Category.VKD3D);

            seed_latest_state (ge_proton, "GE-Proton Latest", "GE-Proton9-27");
            seed_latest_state (wine_ge, "Wine-GE Latest", "v8");
            var provider_only = seed_latest_state (wine_ge, "wine-provider-only", "v7");
            var metadata = Utils.Metadata.load (provider_only);
            metadata.tool_id = "";
            metadata.launcher_id = "";
            assert (metadata.save (provider_only));
            var legacy_path = seed_latest_state (wine_ge, "wine-legacy", "v6");
            metadata = new Utils.Metadata ();
            metadata.runner_endpoint = wine_ge.endpoint;
            metadata.runner_title = wine_ge.title;
            metadata.tag = "v6";
            assert (metadata.save (legacy_path));
            seed_latest_state (doitsujin, "dxvk-3.1", "v3.1.0");
            seed_latest_state (doitsujin, "DXVK (doitsujin) Latest", "v3.1.1");
            seed_latest_state (vkd3d_proton, "vkd3d-proton-2.14", "v2.14");

            // Real Lutris contains these bare directories without .protonplus records.
            assert (Utils.Filesystem.create_directory (Path.build_filename (root, "runners", "wine", "unmanaged-wine")));
            assert (Utils.Filesystem.create_directory (Path.build_filename (root, "runtime", "dxvk", "unmanaged-dxvk")));

            var output = new ProtonPlus.CLI.RecordingCliOutputSink ();
            assert (run_cli ({ "protonplus", "list", "lutris-system" },
                new FixtureHandler (launcher_list (launcher),
                    FixtureJobBehavior.NORMAL, output)) == 0);

            var listing = compact_columns (output.stdout_text);
            var version_column = -1;
            var name_column = -1;
            foreach (var line in output.stdout_text.replace ("\033[1m", "").replace ("\033[0m", "").split ("\n")) {
                if (line.has_prefix ("  Runner ID")) {
                    if (version_column < 0) {
                        version_column = line.index_of ("Version");
                        name_column = line.index_of ("Name");
                    }
                    assert (line.index_of ("Version") == version_column);
                    assert (line.index_of ("Name") == name_column);
                } else if (line.has_prefix ("  ")) {
                    assert (line[version_column] != ' ');
                    assert (line[name_column] != ' ');
                    assert (line[version_column - 1] == ' ');
                    assert (line[name_column - 1] == ' ');
                }
            }
            assert (version_column > 2);
            assert (listing.has_prefix ("Proton:\n"));
            assert (listing.contains ("  ge-proton  GE-Proton9-27  GE-Proton Latest\n"));
            assert (listing.contains ("  wine-ge  v8  Wine-GE Latest\n"));
            assert (listing.contains ("  dxvk-doitsujin  v3.1.0  dxvk-3.1\n"));
            assert (listing.contains ("  dxvk-doitsujin  v3.1.1  DXVK (doitsujin) Latest\n"));
            assert (!listing.contains ("unmanaged-wine"));
            assert (!listing.contains ("unmanaged-dxvk"));
            assert (listing.contains ("\nVKD3D:\n  Runner ID  Version  Name\n  vkd3d-proton  v2.14  vkd3d-proton-2.14\n"));
            assert (listing.split ("  ge-proton  ").length == 2);
            assert (listing.contains ("  wine-ge  v7  wine-provider-only\n"));
            assert (listing.contains ("  wine-ge  v6  wine-legacy\n"));
            assert (listing.split ("  wine-ge  ").length == 4);
            assert (listing.split ("  dxvk-doitsujin  ").length == 3);

            // The two shared directories must not miscategorize or duplicate releases.
            var before_wine = listing.split ("\nWine:\n");
            assert (before_wine.length == 2);
            assert (before_wine[0].has_prefix ("Proton:\n"));
            assert (!before_wine[0].contains ("  wine-ge  "));
            assert (!before_wine[1].contains ("  ge-proton  "));
            var before_dxvk = before_wine[1].split ("\nDXVK:\n");
            assert (before_dxvk.length == 2);
            assert (!before_dxvk[0].contains ("  dxvk-doitsujin  "));
            assert (!before_dxvk[1].contains ("  ge-proton  "));
            assert (!before_dxvk[1].contains ("  wine-ge  "));
        } finally {
            assert (delete_directory (root));
        }
    }

    private void test_list_legacy_and_partial_identities () {
        var root = temporary_directory ();
        InstallationService.reset_lifecycle_configuration_for_tests ();
        try {
            ProviderTool runner;
            var launcher = setup_launcher (root, "fixture-legacy", "Fixture Legacy",
                release ("v3", "v3", "https://fixtures.invalid/legacy.zip"), out runner);
            // A stable installation causes the installed-state projection to
            // stop at its first match. Listing must still resolve every release.
            seed_latest_state (runner, "Fixture Legacy Latest", "v3");
            foreach (var tag in new string[] { "v1", "v2" }) {
                var path = seed_latest_state (runner, "legacy-" + tag, tag);
                var metadata = new Utils.Metadata ();
                metadata.runner_endpoint = runner.endpoint;
                metadata.runner_title = runner.title;
                metadata.tag = tag;
                assert (metadata.save (path));
            }
            var provider_only = seed_latest_state (runner, "provider-only", "v0");
            var metadata = Utils.Metadata.load (provider_only);
            metadata.tool_id = "";
            metadata.launcher_id = "";
            assert (metadata.save (provider_only));
            var tool_only = seed_latest_state (runner, "tool-only", "v0.1");
            metadata = Utils.Metadata.load (tool_only);
            metadata.provider_id = "";
            assert (metadata.save (tool_only));

            var output = new ProtonPlus.CLI.RecordingCliOutputSink ();
            assert (run_cli ({ "protonplus", "list", launcher.instance_id },
                new FixtureHandler (launcher_list (launcher), FixtureJobBehavior.NORMAL, output)) == 0);
            var listing = compact_columns (output.stdout_text);
            assert (listing.contains ("  fixture-legacy  v1  legacy-v1\n"));
            assert (listing.contains ("  fixture-legacy  v2  legacy-v2\n"));
            assert (listing.contains ("  fixture-legacy  v0  provider-only\n"));
            assert (listing.contains ("  fixture-legacy  v0.1  tool-only\n"));
            assert (listing.split ("  fixture-legacy  ").length == 6);
            assert (ProtonPlus.CLI.Handler.matches_runner_id (runner, "fixture-legacy"));

            // The listed ID reaches the same inventory entries for removal,
            // including legacy releases that have not been migrated to IDs.
            configure_fixture_services (new RecordingSteamChange (), root);
            var uninstall_output = new ProtonPlus.CLI.RecordingCliOutputSink ();
            assert (run_cli ({ "protonplus", "uninstall", launcher.instance_id, "fixture-legacy", "all" },
                new FixtureHandler (launcher_list (launcher), FixtureJobBehavior.NORMAL, uninstall_output)) == 0);
            assert (uninstall_output.stdout_text.split ("Successfully uninstalled").length == 6);
            assert (uninstall_output.stderr_text == "");
            assert (!FileUtils.test (provider_only, FileTest.EXISTS));
            assert (!FileUtils.test (tool_only, FileTest.EXISTS));
        } finally {
            InstallationService.reset_lifecycle_configuration_for_tests ();
            SteamConfigurationService.reset_configuration ();
            assert (delete_directory (root));
        }
    }

    private void test_list_preserves_legacy_receipt () {
        var root = temporary_directory ();
        try {
            ProviderTool runner;
            var launcher = setup_launcher (root, "fixture-legacy", "Fixture Legacy",
                release ("v1", "v1", "https://fixtures.invalid/legacy.zip"), out runner);
            var path = seed_latest_state (runner, "Fixture Legacy Latest", "v1");
            var legacy = new Utils.Metadata ();
            legacy.runner_endpoint = runner.endpoint;
            legacy.runner_title = runner.title;
            legacy.tag = "v1";
            assert (legacy.save (path));
            var receipt = Path.build_filename (path, ".protonplus");
            var original = Utils.Filesystem.get_file_content (receipt);

            var output = new ProtonPlus.CLI.RecordingCliOutputSink ();
            assert (run_cli ({ "protonplus", "list", launcher.instance_id },
                new FixtureHandler (launcher_list (launcher), FixtureJobBehavior.NORMAL, output)) == 0);
            assert (compact_columns (output.stdout_text).contains ("  fixture-legacy  v1  Fixture Legacy Latest\n"));
            assert (Utils.Filesystem.get_file_content (receipt) == original);
        } finally {
            assert (delete_directory (root));
        }
    }

    private void test_list_invalid_records () {
        var root = temporary_directory ();
        try {
            ProviderTool runner;
            var launcher = setup_launcher (root, "fixture-valid", "Fixture Valid",
                release ("v1", "v1", "https://fixtures.invalid/valid.zip"), out runner);
            // These all passed a tool-ID prefix check, despite conflicting or
            // unknown identities. None may fall back to directory/title matching.
            foreach (var name in new string[] { "foreign-launcher", "conflicting-provider", "unknown-tool" }) {
                var path = seed_latest_state (runner, name, "v1");
                var metadata = Utils.Metadata.load (path);
                if (name == "foreign-launcher")
                    metadata.launcher_id = "other-system";
                else if (name == "conflicting-provider")
                    metadata.provider_id = "other-provider";
                else
                    metadata.tool_id += "-unknown";
                assert (metadata.save (path));
            }
            seed_latest_state (runner, "LegacyRuntime", "v1");
            var invalid = seed_latest_state (runner, "invalid-json", "v1");
            Utils.Filesystem.modify_file (Path.build_filename (invalid, ".protonplus"), "{broken");
            var invalid_type = seed_latest_state (runner, "invalid-field-type", "v1");
            Utils.Filesystem.modify_file (Path.build_filename (invalid_type, ".protonplus"),
                "{\"provider_id\":42,\"runner_title\":\"Fixture Valid\",\"tag\":null}");
            // Endpoint-only receipts can be ambiguous between real providers.
            add_runner (launcher, runner.group, "fixture-other", "Fixture Other",
                release ("v1", "v1", "https://fixtures.invalid/other.zip"));
            var ambiguous = seed_latest_state (runner, "ambiguous-legacy", "v1");
            var legacy = new Utils.Metadata ();
            legacy.runner_endpoint = runner.endpoint;
            assert (legacy.save (ambiguous));
            var linked = Path.build_filename (root, "compatibilitytools.d", "linked-release");
            var external = Path.build_filename (root, "external-release");
            assert (Utils.Filesystem.create_directory (external));
            var external_metadata = new Utils.Metadata ();
            external_metadata.provider_id = runner.provider_id;
            external_metadata.tool_id = runner.id;
            external_metadata.launcher_id = launcher.tool_target_id;
            external_metadata.tag = "v1";
            assert (external_metadata.save (external));
            assert (Posix.symlink (external, linked) == 0);
            var linked_receipt = Path.build_filename (root, "compatibilitytools.d", "linked-receipt");
            assert (Utils.Filesystem.create_directory (linked_receipt));
            assert (Posix.symlink (Path.build_filename (external, ".protonplus"),
                Path.build_filename (linked_receipt, ".protonplus")) == 0);

            Test.expect_message (null, LogLevelFlags.LEVEL_WARNING, "*unexpected*");
            var output = new ProtonPlus.CLI.RecordingCliOutputSink ();
            assert (run_cli ({ "protonplus", "list", launcher.instance_id },
                new FixtureHandler (launcher_list (launcher), FixtureJobBehavior.NORMAL, output)) == 0);
            Test.assert_expected_messages ();
            assert (output.stdout_text.contains ("No runners installed"));
            assert (!output.stdout_text.contains ("\nFixture:\n"));
            assert (output.stderr_text == "");
        } finally {
            assert (delete_directory (root));
        }
    }

    private Json.Array read_json_array (string text, string member = "packages") {
        try {
            var parser = new Json.Parser ();
            parser.load_from_data (text, -1);
            var root = parser.get_root ().get_object ();
            assert (root.get_int_member ("schema_version") == 1);
            return root.get_array_member (member);
        } catch (Error error) {
            Test.message ("Invalid package JSON: %s", error.message);
            assert_not_reached ();
        }
    }

    private void test_list_json () {
        var root = temporary_directory ();
        try {
            ProviderTool runner;
            var launcher = setup_launcher (root, "fixture-list", "Fixture List",
                release ("v2", "v2", "https://fixtures.invalid/runner.zip"), out runner);
            seed_latest_state (runner, "Fixture List Latest", "v1");
            seed_latest_state (runner, "fixture-unknown-tag", "");

            var launcher_output = new CLI.RecordingCliOutputSink ();
            var launchers = launcher_list (launcher);
            assert (run_cli ({ "protonplus", "list", "--json" },
                new FixtureHandler (launchers, FixtureJobBehavior.NORMAL, launcher_output)) == 0);
            var launcher_rows = read_json_array (launcher_output.stdout_text, "launchers");
            assert (launcher_rows.get_length () == 1);
            var launcher_row = launcher_rows.get_object_element (0);
            assert (launcher_row.get_string_member ("launcher_id") == launcher.instance_id);
            assert (launcher_row.get_string_member ("tool_target_id") == launcher.tool_target_id);
            assert (launcher_output.stderr_text == "");

            var tool_output = new CLI.RecordingCliOutputSink ();
            assert (run_cli ({ "protonplus", "list", launcher.instance_id, "--json" },
                new FixtureHandler (launchers, FixtureJobBehavior.NORMAL, tool_output)) == 0);
            var packages = read_json_array (tool_output.stdout_text);
            assert (packages.get_length () == 2);
            var saw_known = false;
            var saw_unknown = false;
            for (var i = 0; i < packages.get_length (); i++) {
                var package = packages.get_object_element (i);
                assert (package.get_string_member ("id") == launcher.instance_id + "/fixture-list");
                assert (package.get_string_member ("category") == runner.group.id);
                var version = package.get_member ("installed_version");
                if (version.is_null ())
                    saw_unknown = true;
                else
                    saw_known = version.get_string () == "v1";
            }
            assert (saw_known && saw_unknown);
            assert (tool_output.stderr_text == "");

            var error_output = new CLI.RecordingCliOutputSink ();
            assert (run_cli ({ "protonplus", "list", "--json", "missing" },
                new FixtureHandler (launchers, FixtureJobBehavior.NORMAL, error_output)) == 1);
            assert (error_output.stdout_text == "");
            assert (error_output.stderr_text.contains ("Launcher 'missing' not found"));
        } finally {
            assert (delete_directory (root));
        }
    }

    private void test_search_json () {
        var root = temporary_directory ();
        try {
            ProviderTool runner;
            var latest = release ("v2", "v2", "https://fixtures.invalid/runner.zip");
            var launcher = setup_launcher (root, "fixture-search", "Fixture Runner", latest, out runner);
            runner.description = "A game-specific build";
            add_runner (launcher, runner.group, "unrelated", "Unrelated", latest);
            var output = new ProtonPlus.CLI.RecordingCliOutputSink ();
            var handler = new FixtureHandler (launcher_list (launcher), FixtureJobBehavior.NORMAL, output);
            assert (run_cli ({ "protonplus", "search", "--json", "RUNNER specific" }, handler) == 0);
            var packages = read_json_array (output.stdout_text);
            assert (packages.get_length () == 1);
            var package = packages.get_object_element (0);
            assert (package.get_string_member ("id") == launcher.instance_id + "/fixture-search");
            assert (package.get_string_member ("tool_target_id") == launcher.tool_target_id);
            assert (package.get_string_member ("description") == runner.description);
            assert (output.stderr_text == "");
        } finally {
            assert (delete_directory (root));
        }
    }

    private void test_outdated_json () {
        var root = temporary_directory ();
        var previous_cache = Globals.CACHE_PATH;
        Globals.CACHE_PATH = Path.build_filename (root, "cache");
        try {
            ProviderTool runner;
            var latest = release ("Release two", "v2", "https://fixtures.invalid/runner.zip");
            var launcher = setup_launcher (root, "fixture-rolling", "Fixture Rolling", latest, out runner);
            var backup = seed_latest_state (runner, runner.title + " Latest Backup", "v1");
            var receipt = Path.build_filename (backup, ".protonplus");
            var original = Utils.Filesystem.get_file_content (receipt);
            var pinned = add_runner (launcher, runner.group, "fixture-pinned", "Fixture Pinned", latest);
            seed_latest_state (pinned, "pinned-v1", "v1");
            var current = add_runner (launcher, runner.group, "fixture-current", "Fixture Current", latest);
            var current_path = seed_latest_state (current, current.title + " Latest", "");
            Utils.Filesystem.create_file (Path.build_filename (current_path, "version"), "revision v2\n");
            Utils.Filesystem.create_file (Path.build_filename (current_path, "proton"), "CURRENT_PREFIX_VERSION=\"v2\"\n");
            var offline = add_runner (launcher, runner.group, "fixture-offline", "Fixture Offline",
                latest, null, Category.PROTON, ReturnCode.CONNECTION_ISSUE);
            seed_latest_installation (offline, "v1");

            var output = new ProtonPlus.CLI.RecordingCliOutputSink ();
            var handler = new FixtureHandler (launcher_list (launcher), FixtureJobBehavior.NORMAL, output);
            assert (run_cli ({ "protonplus", "outdated", launcher.instance_id, "--json" }, handler) == 1);
            var packages = read_json_array (output.stdout_text);
            assert (packages.get_length () == 1);
            var package = packages.get_object_element (0);
            assert (package.get_string_member ("runner_id") == runner.provider_id);
            assert (package.get_string_member ("installed_version") == "v1");
            assert (package.get_string_member ("latest_version") == "v2");
            assert (package.get_string_member ("variant_id") == "default");
            assert (output.stderr_text.contains (offline.provider_id));
            assert (Utils.Metadata.load (current_path).tag == "");
            assert (Utils.Filesystem.get_file_content (receipt) == original);
            assert (!FileUtils.test (backup.substring (0, backup.length - " Backup".length), FileTest.EXISTS));
            assert (!FileUtils.test (Globals.CACHE_PATH, FileTest.EXISTS));
        } finally {
            Globals.CACHE_PATH = previous_cache;
            assert (delete_directory (root));
        }
    }

    private void test_sync_and_cleanup () {
        var root = temporary_directory ();
        var previous_cache = Globals.CACHE_PATH;
        Globals.CACHE_PATH = Path.build_filename (root, "cache");
        try {
            ProviderTool runner;
            var latest = release ("Release two", "v2", "https://fixtures.invalid/runner.zip");
            var launcher = setup_launcher (root, "fixture-sync", "Fixture Sync", latest, out runner);
            var installed = seed_latest_state (runner, runner.title + " Latest", "v1");
            var receipt = Path.build_filename (installed, ".protonplus");
            var original = Utils.Filesystem.get_file_content (receipt);
            var output = new ProtonPlus.CLI.RecordingCliOutputSink ();
            var launchers = launcher_list (launcher);
            var second_launcher = new FixtureLutrisLauncher (Path.build_filename (root, "lutris"));
            var second_group = new Group ("Fixture", "", "/runners/wine", second_launcher, "fixture");
            var second_source = new StaticReleaseSource (latest);
            var second_tool = new ProviderTool.with_catalog (runner.definition, second_source, second_group,
                InstallLayout.template ("default", "$release_name"));
            second_group.tools = new Gee.LinkedList<Tool> ();
            second_group.tools.add (second_tool);
            second_launcher.groups = { second_group };
            launchers.add (second_launcher);
            var handler = new FixtureHandler (launchers, FixtureJobBehavior.NORMAL, output);

            assert (run_cli ({ "protonplus", "cleanup" }, handler) == 0);
            assert (!FileUtils.test (Globals.CACHE_PATH, FileTest.EXISTS));
            assert (run_cli ({ "protonplus", "sync", launcher.instance_id }, handler) == 0);
            var snapshot = Path.build_filename (Globals.CACHE_PATH, runner.id.replace ("/", "_") + ".json");
            assert (Utils.Filesystem.get_file_content (snapshot).contains ("Release two"));
            var second_snapshot = Path.build_filename (Globals.CACHE_PATH, second_tool.id.replace ("/", "_") + ".json");
            assert (!FileUtils.test (second_snapshot, FileTest.EXISTS));
            assert (run_cli ({ "protonplus", "sync" }, handler) == 0);
            assert (Utils.Filesystem.get_file_content (second_snapshot).contains ("Release two"));
            assert (second_source.requests == 0);
            assert (output.stderr_text == "");
            var cached = Utils.Filesystem.get_file_content (second_snapshot);
            second_source.failure = ReturnCode.CONNECTION_ISSUE;
            assert (run_cli ({ "protonplus", "sync", second_launcher.instance_id }, handler) == 1);
            assert (second_source.requests == 1);
            assert (output.stderr_text.contains (get_return_code_message (ReturnCode.CONNECTION_ISSUE)));
            assert (Utils.Filesystem.get_file_content (second_snapshot) == cached);
            assert (Posix.symlink (installed, Path.build_filename (Globals.CACHE_PATH, "linked-fixture")) == 0);
            assert (run_cli ({ "protonplus", "cleanup" }, handler) == 0);
            assert (!FileUtils.test (snapshot, FileTest.EXISTS));
            assert (!FileUtils.test (second_snapshot, FileTest.EXISTS));
            assert (Utils.Filesystem.get_file_content (receipt) == original);
        } finally {
            Globals.CACHE_PATH = previous_cache;
            assert (delete_directory (root));
        }
    }

    private void test_concurrent_release_checks () {
        var root = temporary_directory ();
        var previous_cache = Globals.CACHE_PATH;
        Globals.CACHE_PATH = Path.build_filename (root, "cache");
        try {
            var launcher = new FixtureSteamLauncher (root);
            var group = new Group ("Fixture", "", "/compatibilitytools.d", launcher, "fixture");
            group.tools = new Gee.LinkedList<Tool> ();
            launcher.groups = { group };
            var latest = release ("v2", "v2", "https://fixtures.invalid/runner.zip");
            var probe = new FetchProbe ();
            var shared_source = new StaticReleaseSource (latest);
            shared_source.delay_ms = 40;
            ProviderTool? shared_tool = null;
            for (var i = 0; i < 6; i++) {
                var source = i == 0 ? shared_source : new StaticReleaseSource (latest);
                source.probe = probe;
                if (i == 2)
                    source.failure = ReturnCode.CONNECTION_ISSUE;
                var runner = add_runner (launcher, group, "fixture-feed-%d".printf (i), "Feed %d".printf (i),
                    latest, null, Category.PROTON, null, source);
                seed_latest_installation (runner, "v1");
                if (i == 0)
                    shared_tool = runner;
            }
            assert (shared_tool != null);

            var other = new FixtureLutrisLauncher (Path.build_filename (root, "lutris"));
            var other_group = new Group ("Fixture", "", "/runners/wine", other, "fixture");
            var other_tool = new ProviderTool.with_catalog (shared_tool.definition, shared_source, other_group,
                InstallLayout.template ("default", "$release_name"));
            other_group.tools = new Gee.LinkedList<Tool> ();
            other_group.tools.add (other_tool);
            other.groups = { other_group };
            seed_latest_installation (other_tool, "v1");

            var launchers = launcher_list (launcher);
            launchers.add (other);
            var outdated = new CLI.RecordingCliOutputSink ();
            assert (run_cli ({ "protonplus", "outdated", "--json" },
                new FixtureHandler (launchers, FixtureJobBehavior.NORMAL, outdated)) == 1);
            assert (probe.active == 0 && probe.peak == 4);
            assert (shared_source.requests == 1);
            assert (outdated.stderr_text.contains ("fixture-feed-2"));
            var packages = read_json_array (outdated.stdout_text);
            var expected = new string[] { "0", "1", "3", "4", "5", "0" };
            assert (packages.get_length () == expected.length);
            for (var i = 0; i < expected.length; i++)
                assert (packages.get_object_element (i).get_string_member ("runner_id") == "fixture-feed-" + expected[i]);
            assert (packages.get_object_element (expected.length - 1).get_string_member ("launcher_id") == other.instance_id);
            assert (!FileUtils.test (Globals.CACHE_PATH, FileTest.EXISTS));

            probe.peak = 0;
            var sync = new CLI.RecordingCliOutputSink ();
            assert (run_cli ({ "protonplus", "sync" },
                new FixtureHandler (launchers, FixtureJobBehavior.NORMAL, sync)) == 1);
            assert (probe.active == 0 && probe.peak == 4);
            assert (shared_source.requests == 2);
            assert (sync.stderr_text.contains ("fixture-feed-2"));
            var other_snapshot = Path.build_filename (Globals.CACHE_PATH, other_tool.id.replace ("/", "_") + ".json");
            assert (Utils.Filesystem.get_file_content (other_snapshot).contains ("v2"));
        } finally {
            Globals.CACHE_PATH = previous_cache;
            assert (delete_directory (root));
        }
    }

    private void test_rejects_malformed_tool_commands () {
        var root = temporary_directory ();
        try {
            ProviderTool runner;
            var latest = release ("v1", "v1", "https://fixtures.invalid/runner.zip");
            var launcher = setup_launcher (root, "fixture-command", "Fixture Command", latest, out runner);
            var installed = seed_latest_state (runner, runner.title + " Latest", "v1");
            var launcher_id = launcher.instance_id;
            var provider_id = runner.provider_id;
            string[] commands = {
                "install %s %s newest".printf (launcher_id, provider_id),
                "install %s %s latest extra".printf (launcher_id, provider_id),
                "uninstall %s all %s".printf (launcher_id, provider_id),
                "uninstall %s %s al".printf (launcher_id, provider_id),
                "uninstall %s %s all extra".printf (launcher_id, provider_id),
                "update all %s".printf (provider_id),
                "update %s %s extra".printf (launcher_id, provider_id)
            };
            configure_fixture_services (new RecordingSteamChange (), root);
            foreach (var command in commands) {
                var output = new ProtonPlus.CLI.RecordingCliOutputSink ();
                var handler = new FixtureHandler (launcher_list (launcher), FixtureJobBehavior.CANCEL_DOWNLOAD, output);
                assert (run_cli (("protonplus " + command).split (" "), handler) == 1);
                assert (output.stdout_text == "" && output.stderr_text.contains ("Usage:"));
                assert (handler.last_job == null);
                assert (FileUtils.test (installed, FileTest.IS_DIR));
            }
        } finally {
            InstallationService.reset_lifecycle_configuration_for_tests ();
            SteamConfigurationService.reset_configuration ();
            assert (delete_directory (root));
        }
    }

    private void test_rejects_malformed_release_selection () {
        var root = temporary_directory ();
        try {
            ProviderTool runner;
            var latest = release ("v1", "v1", "https://fixtures.invalid/runner.zip");
            var launcher = setup_launcher (root, "fixture-release", "Fixture Release", latest, out runner);
            var installed = seed_latest_state (runner, runner.title + " Latest", "v1");
            configure_fixture_services (new RecordingSteamChange (), root);
            string[] args = { "protonplus", "uninstall", launcher.instance_id, runner.provider_id };
            foreach (var selection in new string[] { "1wrong", "1 2", "4294967297", "0", "-2147483648" }) {
                var output = new ProtonPlus.CLI.RecordingCliOutputSink ();
                var handler = new FixtureHandler (launcher_list (launcher), FixtureJobBehavior.NORMAL, output);
                handler.selections = { selection };
                assert (run_cli (args, handler) == 1);
                assert (output.stderr_text != "");
                assert (handler.last_job == null);
                assert (FileUtils.test (installed, FileTest.IS_DIR));
            }

            var handler = new FixtureHandler (launcher_list (launcher));
            handler.selections = { " 01 " };
            assert (run_cli (args, handler) == 0);
            assert (!FileUtils.test (installed, FileTest.EXISTS));
        } finally {
            InstallationService.reset_lifecycle_configuration_for_tests ();
            SteamConfigurationService.reset_configuration ();
            assert (delete_directory (root));
        }
    }

    private void test_uninstall_uses_inventory_path () {
        var root = temporary_directory ();
        InstallationService.reset_lifecycle_configuration_for_tests ();
        SteamConfigurationService.reset_configuration ();

        try {
            ProviderTool runner;
            var launcher = setup_launcher (
                root, "ge-proton", "GE-Proton",
                release ("GE-Proton9-27", "GE-Proton9-27", "https://fixtures.invalid/ge-proton.zip"),
                out runner
            );
            var real_layout = seed_managed_installation (
                runner, "GE-Proton9-27", "GE-Proton9-27", "Proton-GE 9-27"
            );
            var hostile_layout = seed_managed_installation (
                runner, "managed-hostile-slot", "hostile-internal",
                "GE-Proton/../outside-target"
            );
            var outside_target = Path.build_filename (
                launcher.directory, "compatibilitytools.d", "outside-target"
            );
            assert (Utils.Filesystem.create_directory (outside_target));

            var recorder = new RecordingSteamChange ();
            configure_fixture_services (recorder, root);
            var output = new ProtonPlus.CLI.RecordingCliOutputSink ();
            var handler = new FixtureHandler (launcher_list (launcher), FixtureJobBehavior.NORMAL, output);

            assert (run_cli ({ "protonplus", "uninstall", launcher.instance_id,
                runner.provider_id, "all" }, handler) == 0);
            assert (!FileUtils.test (real_layout, FileTest.EXISTS));
            assert (!FileUtils.test (hostile_layout, FileTest.EXISTS));
            assert (FileUtils.test (outside_target, FileTest.IS_DIR));
            assert (output.stdout_text.contains ("Successfully uninstalled Proton-GE 9-27"));
            assert (output.stdout_text.contains (
                "Successfully uninstalled GE-Proton/../outside-target"
            ));
            assert (output.stderr_text == "");
            assert (recorder.receipts.size == 2);
        } finally {
            InstallationService.reset_lifecycle_configuration_for_tests ();
            SteamConfigurationService.reset_configuration ();
            assert (delete_directory (root));
        }
    }

    private void test_uninstall_uses_target_aware_process_policy () {
        var root = temporary_directory ();
        InstallationService.reset_lifecycle_configuration_for_tests ();
        SteamConfigurationService.reset_configuration ();

        try {
            ProviderTool runner;
            var launcher = setup_launcher (
                root, "fixture-guarded", "Fixture Guarded",
                release ("v1", "v1", "https://fixtures.invalid/guarded.zip"),
                out runner
            );
            var installation = seed_managed_installation (
                runner, "Fixture Guarded Latest", "Fixture-Guarded", "Fixture Guarded Latest"
            );
            InstallationService.instance.configure_compatibility_process_guard (
                new CompatibilityProcessGuard (new TargetCompatibilityProcessQuery (installation))
            );
            var output = new ProtonPlus.CLI.RecordingCliOutputSink ();
            var handler = new FixtureHandler (
                launcher_list (launcher), FixtureJobBehavior.NORMAL, output
            );

            assert (run_cli ({ "protonplus", "uninstall", launcher.instance_id,
                runner.provider_id, "all" }, handler) == 1);
            assert (FileUtils.test (installation, FileTest.IS_DIR));
            assert (output.stderr_text.contains (get_return_code_message (ReturnCode.RUNNERS_IN_USE)));
        } finally {
            InstallationService.reset_lifecycle_configuration_for_tests ();
            SteamConfigurationService.reset_configuration ();
            assert (delete_directory (root));
        }
    }

    private void test_bulk_update_reports_failure_and_continues () {
        var root = temporary_directory ();
        var previous_cache = Globals.CACHE_PATH;
        Globals.CACHE_PATH = Path.build_filename (root, "cache");
        try {
            assert (Utils.Filesystem.create_directory (root));
            assert (Utils.Filesystem.create_directory (Path.build_filename (root, "compatibilitytools.d")));
            var launcher = new FixtureSteamLauncher (root);
            var group = new Group ("Fixture", "", "/compatibilitytools.d", launcher, "fixture");
            group.tools = new Gee.LinkedList<Tool> ();
            launcher.groups = { group };
            var next_release = release ("v2", "v2", "https://fixtures.invalid/continue.zip");
            var blocked = add_runner (launcher, group, "fixture-blocked", "Blocked Runner", next_release,
                null, Category.PROTON, ReturnCode.INVALID_DATA);
            var eligible = add_runner (launcher, group, "fixture-eligible", "Eligible Runner", next_release);
            seed_latest_installation (blocked, "v1");
            var live = seed_latest_state (eligible, "Eligible Runner Latest", "v1");
            cache_archive (Globals.CACHE_PATH, eligible, next_release);
            configure_fixture_services (new RecordingSteamChange (), root);

            var output = new ProtonPlus.CLI.RecordingCliOutputSink ();
            var handler = new FixtureHandler (launcher_list (launcher), FixtureJobBehavior.NORMAL, output);
            assert (run_cli ({ "protonplus", "update", "all" }, handler) == 1);
            assert (output.stderr_text.contains ("Error: Failed to update Blocked Runner"));
            assert (output.stdout_text.contains ("Successfully updated Eligible Runner"));
            assert (output.stdout_text.contains ("Updating Eligible Runner...\n"));
            assert (!output.stdout_text.contains ("\033") && !output.stdout_text.contains ("\r"));
            assert (!output.stderr_text.contains ("\033"));
            assert (Utils.Metadata.load (live).tag == "v2");
        } finally {
            InstallationService.reset_lifecycle_configuration_for_tests ();
            SteamConfigurationService.reset_configuration ();
            Globals.CACHE_PATH = previous_cache;
            assert (delete_directory (root));
        }
    }

    private void test_bulk_update_restores_backup_only_installation () {
        var root = temporary_directory ();
        InstallationService.reset_lifecycle_configuration_for_tests ();

        try {
            ProviderTool runner;
            var launcher = setup_launcher (
                root, "fixture-backup-only", "Fixture Backup Only",
                release ("v2", "v2", "https://fixtures.invalid/backup-only.zip"), out runner
            );
            var backup = seed_latest_state (
                runner, "%s Latest Backup".printf (runner.title), "v2"
            );
            Utils.Filesystem.create_file (
                Path.build_filename (backup, "recovery-marker"), "backup-only"
            );
            var primary = Path.build_filename (
                launcher.directory, "compatibilitytools.d", "%s Latest".printf (runner.title)
            );

            var output = new ProtonPlus.CLI.RecordingCliOutputSink ();
            var handler = new FixtureHandler (launcher_list (launcher), FixtureJobBehavior.NORMAL, output);
            assert (run_cli ({ "protonplus", "update", "all" }, handler) == 0);
            assert (FileUtils.test (primary, FileTest.IS_DIR));
            assert (!FileUtils.test (backup, FileTest.EXISTS));
            assert (Utils.Filesystem.get_file_content (
                Path.build_filename (primary, "recovery-marker")
            ) == "backup-only");
            assert (output.stdout_text.contains ("Already up to date: Fixture Backup Only"));
            assert (output.stderr_text == "");
        } finally {
            InstallationService.reset_lifecycle_configuration_for_tests ();
            assert (delete_directory (root));
        }
    }

    private void test_bulk_update_retains_backup_beside_primary () {
        var root = temporary_directory ();
        InstallationService.reset_lifecycle_configuration_for_tests ();

        try {
            ProviderTool runner;
            var launcher = setup_launcher (
                root, "fixture-primary-backup", "Fixture Primary Backup",
                release ("v2", "v2", "https://fixtures.invalid/primary-backup.zip"), out runner
            );
            var primary = seed_latest_state (
                runner, "%s Latest".printf (runner.title), "v2"
            );
            var backup = seed_latest_state (
                runner, "%s Latest Backup".printf (runner.title), "v1"
            );
            Utils.Filesystem.create_file (
                Path.build_filename (backup, "recovery-marker"), "primary-plus-backup"
            );

            var output = new ProtonPlus.CLI.RecordingCliOutputSink ();
            var handler = new FixtureHandler (launcher_list (launcher), FixtureJobBehavior.NORMAL, output);
            assert (run_cli ({ "protonplus", "update", "all" }, handler) == 0);
            assert (FileUtils.test (primary, FileTest.IS_DIR));
            assert (FileUtils.test (backup, FileTest.IS_DIR));
            assert (Utils.Filesystem.get_file_content (
                Path.build_filename (backup, "recovery-marker")
            ) == "primary-plus-backup");
            assert (output.stdout_text.contains ("Already up to date: Fixture Primary Backup"));
            assert (output.stderr_text == "");
        } finally {
            InstallationService.reset_lifecycle_configuration_for_tests ();
            assert (delete_directory (root));
        }
    }

    private class ShortcutSessionFixture : Object, SteamSessionBackend {
        public uint pid = 101;
        public bool available = true;
        public string steam_root;
        public SourceFunc? next_query;

        public string? get_boot_id () { return "shortcut-fixture"; }
        public int64 get_monotonic_time_usec () { return 60 * TimeSpan.SECOND; }
        public int64 get_clock_ticks_per_second () { return 100; }
        public NativeProcessQuery query_native_processes () {
            if (!available)
                return new NativeProcessQuery (false, null, "Host process probe unavailable.");
            var processes = new Gee.ArrayList<SteamProcessRecord> ();
            if (pid != 0)
                processes.add (new SteamProcessRecord ((int) pid, Path.build_filename (steam_root, "steam"),
                    steam_root, pid));
            var callback = (owned) next_query;
            if (callback != null)
                callback ();
            return new NativeProcessQuery (true, processes);
        }
        public FlatpakProcessQuery query_flatpak_processes () { return new FlatpakProcessQuery (true); }
        public SteamDesktopEntry? find_desktop_entry (string? id) { return null; }
        public bool is_steamos_gaming_mode () { return true; }
    }

    private class CompanionShortcutMutator : Object, SteamShortcutMutator {
        public const uint APPID = 0xc0a15074U;
        public uint installs;

        public static void save (Utils.VDF.Shortcuts shortcuts, string executable, string name = "ProtonPlus",
            uint appid = APPID, string? launch_options = null) {
            Utils.VDF.Shortcut shortcut = {};
            shortcut.AppName = name;
            shortcut.AppID = (int32) appid;
            shortcut.DevkitGameID = "";
            shortcut.Exe = executable;
            shortcut.FlatpakAppID = "";
            shortcut.LaunchOptions = launch_options ??
                "LC_ALL='en_US.UTF-8' %command% \"run\" \"--branch=stable\" \"--arch=x86_64\" \"--command=protonplus\" \"com.vysp3r.ProtonPlus\"";
            shortcut.ShortcutPath = "";
            shortcut.StartDir = "./";
            shortcut.Icon = "";
            shortcuts.append_shortcut (shortcut);
            try { shortcuts.save (); }
            catch (Error error) { assert_not_reached (); }
        }

        public bool install (Utils.VDF.Shortcuts shortcuts) {
            installs++;
            save (shortcuts, "\"/usr/bin/flatpak\"");
            return true;
        }

        public bool remove (Utils.VDF.Shortcuts shortcuts) {
            assert_not_reached ();
        }
    }

    private class CompanionShortcutFixture : Object {
        public string root = temporary_directory ();
        public string path;
        public string loginusers;
        public ShortcutSessionFixture session = new ShortcutSessionFixture ();
        public CompanionShortcutMutator mutator = new CompanionShortcutMutator ();
        public SteamRestartStateStore state;
        public SteamRestartManager manager;
        public SteamRestartTarget target;
        public SteamConfigurationService configuration;
        public Launchers.Steam steam;

        public CompanionShortcutFixture () {
            steam = new Launchers.Steam (Launcher.InstallationTypes.SYSTEM);
            steam.directory = root;
            target = steam.get_steam_restart_target ();
            session.steam_root = root;
            var sessions = new SteamSessionService (session);
            state = new SteamRestartStateStore (Path.build_filename (root, "restart-state.json"));
            manager = new SteamRestartManager (sessions, state);
            configuration = new SteamConfigurationService (sessions, manager, mutator);
            var config = Path.build_filename (root, "config");
            assert (Utils.Filesystem.create_directory (config));
            loginusers = Path.build_filename (config, "loginusers.vdf");
            foreach (var id in new string[] { "1", "2" }) {
                assert (Utils.Filesystem.create_directory (Path.build_filename (root, "userdata", id, "config")));
            }
            path = Path.build_filename (root, "userdata", "2", "config", "shortcuts.vdf");
            select_profiles (false);
        }

        public void select_profiles (bool ambiguous) {
            assert (Utils.Filesystem.modify_file (loginusers,
                "\"users\" { \"76561197960265729\" { \"PersonaName\" \"Other\" \"MostRecent\" \"%s\" } ".printf (ambiguous ? "1" : "0") +
                "\"76561197960265730\" { \"PersonaName\" \"Active\" \"MostRecent\" \"1\" } }"));
        }

        public Json.Object command (string action, int expected_exit = 0, bool flatpak = true) {
            var output = new ProtonPlus.CLI.RecordingCliOutputSink ();
            var handler = new ProtonPlus.CLI.Handler (launcher_list (steam), output);
            handler.configure_companion_shortcut_fixture (configuration, flatpak);
            assert (run_cli ({ "protonplus", "companion-shortcut", action, "--json" }, handler) == expected_exit);
            var parser = new Json.Parser ();
            try { parser.load_from_data (output.stdout_text); }
            catch (Error error) { assert_not_reached (); }
            var result = parser.get_root ().get_object ();
            assert (result.get_int_member ("schema_version") == 1);
            assert (result.get_string_member ("action") == action);
            return result;
        }

        ~CompanionShortcutFixture () {
            assert (delete_directory (root));
        }
    }

    private void test_companion_shortcut () {
        var fixture = new CompanionShortcutFixture ();
        assert (Utils.Filesystem.modify_file (fixture.loginusers,
            "\"users\" { \"76561197960265730\" { \"PersonaName\" \"Active\" } }"));
        assert (fixture.command ("status").get_string_member ("status") == "missing");
        var created = fixture.command ("create");
        assert (created.get_string_member ("status") == "restart_required");
        assert (created.get_member ("shortcut_app_id").is_null ());
        assert (fixture.command ("create").get_string_member ("status") == "restart_required");
        assert (!FileUtils.test (fixture.path, FileTest.EXISTS));
        assert (fixture.state.load ().records.size == 1);
        assert (fixture.mutator.installs == 0);

        var competing_lock = Posix.open (fixture.state.path + ".lock", Posix.O_RDWR | Posix.O_CLOEXEC);
        assert (competing_lock >= 0 && lock_file (competing_lock, LOCK_EXCLUSIVE | LOCK_NONBLOCKING) == 0);
        Timeout.add (20, () => {
            Posix.close (competing_lock);
            return Source.REMOVE;
        });
        fixture.session.available = false;
        fixture.session.pid = 0;
        Timeout.add (400, () => {
            assert (!FileUtils.test (fixture.path, FileTest.EXISTS));
            assert (fixture.state.load ().records.size == 1);
            fixture.session.available = true;
            return Source.REMOVE;
        });
        Timeout.add (10, () => {
            if (!FileUtils.test (fixture.path, FileTest.IS_REGULAR))
                return Source.CONTINUE;
            // While Steam is stopped, the receipt stays until a new generation sees the saved shortcut.
            assert (fixture.state.load ().records.size == 1);
            fixture.session.pid = 100;
            Timeout.add (350, () => {
                // The surviving Runtime wrapper predates the recorded client.
                assert (fixture.state.load ().records.size == 1);
                fixture.session.pid = 102;
                return Source.REMOVE;
            });
            return Source.REMOVE;
        });
        var ready = fixture.command ("watch");
        assert (ready.get_string_member ("status") == "ready");
        assert (ready.get_int_member ("shortcut_app_id") == CompanionShortcutMutator.APPID);
        assert (fixture.mutator.installs == 1);
        assert (fixture.state.load ().records.size == 0);
        assert (fixture.command ("status").get_string_member ("status") == "ready");
        assert (!FileUtils.test (Path.build_filename (fixture.root, "userdata", "1", "config", "shortcuts.vdf"),
            FileTest.EXISTS));
    }

    private void test_companion_shortcut_conflicts () {
        var fixture = new CompanionShortcutFixture ();
        fixture.select_profiles (true);
        assert (fixture.command ("create", 1).get_string_member ("reason") == "profile_unavailable");
        assert (fixture.state.load ().records.size == 0);
        fixture.select_profiles (false);
        CompanionShortcutMutator.save (Utils.VDF.Shortcuts.empty (fixture.path), "/usr/bin/false");
        assert (fixture.command ("status", 1).get_string_member ("reason") == "shortcut_conflict");
        assert (fixture.command ("create", 1).get_string_member ("reason") == "shortcut_conflict");
        assert (fixture.mutator.installs == 0);
        assert (fixture.state.load ().records.size == 0);
    }

    private void test_companion_shortcut_preserves_existing_identity () {
        var fixture = new CompanionShortcutFixture ();
        const uint EXISTING_APPID = 3272647746U;
        CompanionShortcutMutator.save (Utils.VDF.Shortcuts.empty (fixture.path), "/usr/bin/flatpak", "ProtonPlus",
            EXISTING_APPID);
        try {
            var file = File.new_for_path (fixture.path);
            var revision = file.query_info ("etag::value", FileQueryInfoFlags.NONE).get_etag ();
            var ready = fixture.command ("create");
            assert (ready.get_string_member ("status") == "ready");
            assert (ready.get_int_member ("shortcut_app_id") == EXISTING_APPID);
            assert (file.query_info ("etag::value", FileQueryInfoFlags.NONE).get_etag () == revision);
            assert (fixture.mutator.installs == 0);

            CompanionShortcutMutator.save (Utils.VDF.Shortcuts.load (fixture.path), "/usr/bin/false", "Other",
                EXISTING_APPID);
            assert (fixture.command ("create", 1).get_string_member ("reason") == "shortcut_conflict");
        } catch (Error error) {
            Test.fail_printf ("%s", error.message);
        }
    }

    private void test_companion_native_shortcut () {
        var fixture = new CompanionShortcutFixture ();
        var executable = Path.build_filename (fixture.root, "protonplus");
        assert (Utils.Filesystem.modify_file (executable, "#!/bin/sh\nexit 0\n"));
        assert (FileUtils.chmod (executable, 0755) == 0);
        var path = Environment.get_variable ("PATH");
        Environment.set_variable ("PATH", fixture.root + ":" + (path ?? ""), true);
        try {
            CompanionShortcutMutator.save (Utils.VDF.Shortcuts.empty (fixture.path), executable,
                "ProtonPlus", CompanionShortcutMutator.APPID, "LC_ALL='en_US.UTF-8' %command%");
            var native = fixture.command ("status", 0, false);
            assert (native.get_int_member ("shortcut_app_id") == CompanionShortcutMutator.APPID);
            assert (native.get_string_member ("status") == "ready");
            assert (fixture.command ("status", 1).get_string_member ("reason") == "shortcut_conflict");
        } finally {
            if (path == null)
                Environment.unset_variable ("PATH");
            else
                Environment.set_variable ("PATH", (!) path, true);
        }
    }

    private void test_companion_shortcut_late_collision () {
        var fixture = new CompanionShortcutFixture ();
        assert (fixture.command ("create").get_string_member ("status") == "restart_required");
        fixture.session.pid = 0;
        fixture.session.next_query = () => {
            CompanionShortcutMutator.save (Utils.VDF.Shortcuts.empty (fixture.path), "/usr/bin/false", "Unrelated shortcut");
            return Source.REMOVE;
        };
        assert (fixture.command ("watch", 1).get_string_member ("reason") == "shortcut_conflict");
        assert (fixture.mutator.installs == 0);
        assert (fixture.state.load ().records.size == 1);
        try {
            var shortcuts = Utils.VDF.Shortcuts.load (fixture.path);
            assert (shortcuts.get_shortcut_by_appid ((uint) CompanionShortcutMutator.APPID).AppName == "Unrelated shortcut");
        } catch (Error error) {
            assert_not_reached ();
        }
    }

    private class FixtureGamingUpdatePolicy : GamingUpdatePolicy {
        public GamingUpdateSessionMode mode = GamingUpdateSessionMode.GAMING;
        public string session_id = "fixture-gaming";
        public uint calls;
        private string directory;

        public FixtureGamingUpdatePolicy (string directory) {
            base (directory);
            this.directory = directory;
            assert (Utils.Filesystem.create_directory (directory));
        }

        public override async GamingUpdateSession session () {
            calls++;
            return new GamingUpdateSession (mode, session_id);
        }

        public void enable () {
            assert (Utils.Filesystem.modify_file (Path.build_filename (directory, "automatic-v1"), "1\n"));
        }

        public void disable () {
            assert (FileUtils.unlink (Path.build_filename (directory, "automatic-v1")) == 0);
        }

        public void disconnect_observer (bool manual = false) {
            var filename = manual ? "manual-observation-v1" : "observation-v1";
            assert (FileUtils.unlink (Path.build_filename (directory, filename)) == 0);
        }

        public void observe (string state, int age_ms = 0, string? observed_session = null,
            string epoch = "fixture-plugin", bool manual = false) {
            var stamp = get_real_time () / 1000 - age_ms;
            var contents = ("%s\n%s\n%" + int64.FORMAT + "\n%s\n").printf (
                observed_session ?? session_id, epoch, stamp, state);
            var filename = manual ? "manual-observation-v1" : "observation-v1";
            assert (Utils.Filesystem.modify_file (Path.build_filename (directory, filename), contents));
        }
    }

    private string slot_artifact (string path, string prefix) {
        var key = Checksum.compute_for_string (ChecksumType.SHA256, Path.get_basename (path));
        return Path.build_filename (Path.get_dirname (path), prefix + key);
    }

    private string replacement_journal (string path) {
        return slot_artifact (path, ".protonplus-replacement-");
    }

    private delegate void CompanionBoundaryAction ();

    private class FinalStageQuery : Object, CompatibilityProcessQueryBackend {
        public bool exercised;
        private string path;
        private CompanionBoundaryAction action;

        public FinalStageQuery (string path, owned CompanionBoundaryAction action) {
            this.path = path;
            this.action = (owned) action;
        }

        public async CompatibilityProcessInspectionResult inspect_processes () {
            bool staged = FileUtils.test (replacement_journal (path), FileTest.IS_REGULAR);
            if (staged && !exercised) {
                exercised = true;
                action ();
                Idle.add (inspect_processes.callback);
                yield;
            }
            return CompatibilityProcessInspectionResult.clear ();
        }
    }

    private class CompanionFixture : Object {
        public string root;
        public FixtureSteamLauncher launcher;
        public ProviderTool runner;
        public Release latest;
        public Gee.LinkedList<Launcher> launchers;
        public FixtureGamingUpdatePolicy policy;
        public SteamRestartStateStore store;
        public RecordingSteamChange recorder;
        private string previous_cache;
        private CpuCapabilities previous_capabilities;

        public CompanionFixture () {
            root = temporary_directory ();
            previous_cache = Globals.CACHE_PATH;
            previous_capabilities = Globals.CPU_CAPABILITIES;
            Globals.CACHE_PATH = Path.build_filename (root, "cache");
            Globals.CPU_CAPABILITIES = new CpuCapabilities (CpuArchitecture.X86_64, X86_64Level.V2);
            InstallationService.reset_lifecycle_configuration_for_tests ();
            SteamConfigurationService.reset_configuration ();

            latest = release ("v2", "v2", "https://fixtures.invalid/companion.zip");
            launcher = setup_launcher (root, "fixture-companion", "Fixture Companion", latest, out runner);
            launchers = launcher_list (launcher);
            policy = new FixtureGamingUpdatePolicy (Path.build_filename (root, "decky"));
            store = new SteamRestartStateStore (Path.build_filename (root, "restart-state.json"));
            recorder = new RecordingSteamChange ();
            recorder.state_store = store;
            configure_fixture_services (recorder, root);
        }

        public void close () {
            InstallationService.reset_lifecycle_configuration_for_tests ();
            SteamConfigurationService.reset_configuration ();
            Globals.CACHE_PATH = previous_cache;
            Globals.CPU_CAPABILITIES = previous_capabilities;
            assert (delete_directory (root));
        }

        public ProviderTool add (string id, string title, StaticReleaseSource? source = null,
            bool preview_only = false) {
            return add_runner (launcher, runner.group, id, title, latest, null, Category.PROTON,
                null, source, preview_only);
        }

        public FixtureHandler handler (CLI.RecordingCliOutputSink output, Cancellable? cancellable = null) {
            var handler = new FixtureHandler (launchers, FixtureJobBehavior.NORMAL, output);
            handler.configure_companion_fixture (policy, store, cancellable);
            return handler;
        }

        public Json.Object run (string operation, out int status, out CLI.RecordingCliOutputSink output,
            Cancellable? cancellable = null, bool progress = false) {
            output = new CLI.RecordingCliOutputSink ();
            string[] arguments = { "protonplus", "companion-updates", operation, "--json" };
            if (progress)
                arguments += "--progress";
            status = run_cli (arguments, handler (output, cancellable));
            try {
                var body = Json.from_string (output.stdout_text);
                assert (body != null && body.get_node_type () == Json.NodeType.OBJECT);
                return body.get_object ();
            } catch (Error e) {
                error ("Invalid companion JSON: %s\nstdout: %s\nstderr: %s", e.message, output.stdout_text, output.stderr_text);
            }
        }

        public Json.Object check () {
            int status;
            CLI.RecordingCliOutputSink output;
            var body = run ("check", out status, out output);
            assert (status == 0);
            return body;
        }

        public Json.Object apply () {
            int status;
            CLI.RecordingCliOutputSink output;
            return run ("apply", out status, out output);
        }

        public string seed_update (ProviderTool? tool = null, string tag = "v1", string? name = null) {
            var selected = tool ?? runner;
            var directory = seed_managed_installation (selected, name ?? (selected.title + " Latest"),
                "historical-steam-key", "Fixture Installed");
            var receipt = Utils.Metadata.load (directory);
            receipt.tag = tag;
            receipt.release_id = "fixture-" + tag;
            receipt.variant_id = "default";
            receipt.install_mode = "latest";
            assert (receipt.save (directory));
            return directory;
        }

        public void cache_update (ProviderTool? tool = null) {
            cache_archive (Globals.CACHE_PATH, tool ?? runner, latest, "wrapped-manifest-runner.zip.base64");
        }
    }

    private Json.Object companion_result (Json.Object body, ProviderTool tool) {
        var slots = body.get_array_member ("results");
        for (var i = 0; i < slots.get_length (); i++) {
            var slot = slots.get_object_element (i);
            if (slot.get_string_member ("tool_id") == tool.id)
                return slot;
        }
        error ("Missing companion result for %s", tool.id);
    }

    private void assert_slot_status (Json.Object row, string expected) {
        assert_cmpstr (row.get_string_member ("status"), CompareOperator.EQ, expected);
    }

    private void test_companion_check () {
        var fixture = new CompanionFixture ();
        try {
            int status;
            CLI.RecordingCliOutputSink output;
            var capabilities = fixture.run ("capabilities", out status, out output);
            assert (status == 0 && output.stderr_text == "");
            assert (capabilities.get_int_member ("schema_version") == 1);
            assert (capabilities.get_string_member ("launcher_id") == "steam-system");
            assert (capabilities.get_boolean_member ("supported"));
            assert (capabilities.get_boolean_member ("automatic_apply"));
            assert (capabilities.get_boolean_member ("manual_apply"));

            var active = fixture.seed_update ();
            var legacy = fixture.add ("fixture-legacy-companion", "Fixture Legacy Companion");
            var legacy_path = seed_managed_installation (legacy, legacy.title + " Latest", "legacy-steam-key", "Legacy");
            var legacy_receipt = new Utils.Metadata ();
            legacy_receipt.runner_title = legacy.title;
            legacy_receipt.runner_endpoint = legacy.endpoint;
            legacy_receipt.tag = "v2";
            assert (legacy_receipt.save (legacy_path));
            var raw_legacy_metadata = Utils.Filesystem.get_file_content (Path.build_filename (legacy_path, ".protonplus"));

            var fixed_source = new StaticReleaseSource (fixture.latest);
            var fixed_tool = fixture.add ("fixture-fixed", "Fixture Fixed", fixed_source);
            var fixed_path = fixture.seed_update (fixed_tool, "v1", "Fixture Fixed v1");
            var fixed_receipt = Utils.Metadata.load (fixed_path);
            fixed_receipt.install_mode = "versioned";
            assert (fixed_receipt.save (fixed_path));
            var preview_source = new StaticReleaseSource (fixture.latest);
            var preview = fixture.add ("fixture-preview", "Fixture Preview", preview_source, true);
            fixture.seed_update (preview);
            var external_source = new StaticReleaseSource (fixture.latest);
            var external = fixture.add ("fixture-external", "Fixture External", external_source);
            var external_path = seed_managed_installation (external, external.title + " Latest", "external-key", "External");
            assert (FileUtils.unlink (Path.build_filename (external_path, ".protonplus")) == 0);
            assert (Utils.Filesystem.create_directory (Path.build_filename (fixture.root, "compatibilitytools.d", "Proton Experimental")));

            var other = new FixtureLutrisLauncher (Path.build_filename (fixture.root, "lutris"));
            var other_group = new Group ("Lutris fixture", "", "/runners/wine", other, "fixture");
            other_group.tools = new Gee.LinkedList<Tool> ();
            other.groups = { other_group };
            var other_source = new StaticReleaseSource (fixture.latest);
            var other_tool = add_runner (other, other_group, "fixture-other", "Fixture Other", fixture.latest,
                null, Category.WINE, null, other_source);
            fixture.seed_update (other_tool);
            fixture.launchers.add (other);

            fixture.policy.enable ();
            fixture.policy.observe ("playing");
            var body = fixture.check ();
            assert (body.get_int_member ("schema_version") == 1);
            assert (body.get_string_member ("launcher_id") == "steam-system");
            assert (body.get_array_member ("results").get_length () == 2);
            var row = companion_result (body, fixture.runner);
            assert_slot_status (row, "available");
            assert (row.get_string_member ("slot") == Path.get_basename (active));
            assert (row.get_string_member ("installed_version") == "v1");
            assert (row.get_string_member ("available_version") == "v2");
            assert (row.get_string_member ("variant_id") == "default");
            assert (!row.get_boolean_member ("recovery_pending"));
            assert (row.get_null_member ("restart_receipt_warning"));
            assert_slot_status (companion_result (body, legacy), "up_to_date");
            assert (fixture.policy.calls == 0);
            assert (body.get_int_member ("updated_count") == 0);
            assert (!body.get_boolean_member ("restart_pending"));
            assert (fixed_source.requests == 0 && preview_source.requests == 0 &&
                external_source.requests == 0 && other_source.requests == 0);
            assert (Utils.Filesystem.get_file_content (Path.build_filename (legacy_path, ".protonplus")) == raw_legacy_metadata);
            assert (!FileUtils.test (fixture.store.path, FileTest.EXISTS));
            assert (!FileUtils.test (Globals.CACHE_PATH, FileTest.EXISTS));
        } finally {
            fixture.close ();
        }
    }

    private const int LOCK_EXCLUSIVE = 2;
    private const int LOCK_NONBLOCKING = 4;

    [CCode (cname = "flock", cheader_filename = "sys/file.h")]
    private static extern int lock_file (int fd, int operation);

    private void test_companion_partial_apply () {
        var fixture = new CompanionFixture ();
        var busy_lock = -1;
        try {
            var good_path = fixture.seed_update ();
            fixture.cache_update ();
            var failed = fixture.add ("fixture-lookup-failure", "Fixture Lookup Failure",
                new StaticReleaseSource (fixture.latest, ReturnCode.CONNECTION_ISSUE));
            var failed_path = fixture.seed_update (failed);
            var current = fixture.add ("fixture-current", "Fixture Current");
            fixture.seed_update (current, "v2");
            var busy = fixture.add ("fixture-busy", "Fixture Busy");
            var busy_path = fixture.seed_update (busy);
            fixture.cache_update (busy);
            var lock_name = ".protonplus-lock-" + Checksum.compute_for_string (ChecksumType.SHA256, Path.get_basename (busy_path));
            busy_lock = Posix.open (Path.build_filename (Path.get_dirname (busy_path), lock_name),
                Posix.O_CREAT | Posix.O_RDWR, 0600);
            assert (busy_lock >= 0 && lock_file (busy_lock, LOCK_EXCLUSIVE | LOCK_NONBLOCKING) == 0);
            fixture.policy.enable ();
            fixture.policy.observe ("idle");

            int status;
            CLI.RecordingCliOutputSink output;
            var body = fixture.run ("apply", out status, out output, null, true);
            assert (status == 1);
            assert (body.get_string_member ("status") == "partial");
            assert (body.get_int_member ("updated_count") == 1);
            assert_slot_status (companion_result (body, fixture.runner), "updated");
            assert_slot_status (companion_result (body, failed), "failed");
            assert_slot_status (companion_result (body, current), "up_to_date");
            assert_slot_status (companion_result (body, busy), "busy");
            assert (output.stderr_text != "");
            assert (output.stderr_text.contains ("protonplus-progress-v1 {\"phase\":\"installing\","));
            assert (!output.stderr_text.contains ("\"percent\":100"));
            assert (!output.stdout_text.contains ("protonplus-progress"));
            assert (body.get_boolean_member ("restart_pending"));
            assert (Utils.Metadata.load (good_path).tag == "v2");
            assert (Utils.Metadata.load (failed_path).tag == "v1");
            assert (Utils.Metadata.load (busy_path).tag == "v1");
            assert_single_receipt (fixture.recorder, SteamChangeKind.COMPATIBILITY_TOOL_UPDATED_OR_REPLACED,
                fixture.launcher, good_path);
            assert (fixture.store.load ().records.size == 1);
            var follow_up = fixture.run ("check", out status, out output);
            assert (follow_up.get_boolean_member ("restart_pending"));
        } finally {
            if (busy_lock >= 0)
                Posix.close (busy_lock);
            fixture.close ();
        }
    }

    private void test_companion_receipt_warning () {
        var fixture = new CompanionFixture ();
        try {
            var installed = fixture.seed_update ();
            fixture.cache_update ();
            fixture.policy.enable ();
            fixture.policy.observe ("idle");
            fixture.recorder.next_result = SteamRestartRecordResult.PERSISTENCE_FAILED;

            int status;
            CLI.RecordingCliOutputSink output;
            var body = fixture.run ("apply", out status, out output);
            var slot = companion_result (body, fixture.runner);
            assert (status == 0);
            assert_slot_status (slot, "updated");
            assert (body.get_int_member ("updated_count") == 1);
            assert (!slot.get_null_member ("restart_receipt_warning"));
            assert (slot.get_string_member ("restart_receipt_warning") != "");
            assert (body.get_null_member ("restart_pending"));
            assert (output.stderr_text != "");
            assert (Utils.Metadata.load (installed).tag == "v2");
            assert (fixture.store.load ().records.is_empty);
            assert (fixture.recorder.receipts.size == 1);
        } finally {
            fixture.close ();
        }
    }

    private void test_companion_restart_status () {
        var fixture = new CompanionFixture ();
        try {
            var source = new StaticReleaseSource (fixture.latest);
            var tool = fixture.add ("fixture-restart-status", "Fixture Restart Status", source);
            fixture.seed_update (tool);
            int status;
            CLI.RecordingCliOutputSink output;
            var body = fixture.run ("restart-status", out status, out output);
            assert (status == 0);
            assert (body.get_string_member ("action") == "restart-status");
            assert (!body.get_null_member ("restart_pending"));
            assert (!body.get_boolean_member ("restart_pending"));
            assert (body.get_array_member ("results").get_length () == 0);
            assert (source.requests == 0);
            assert (!FileUtils.test (fixture.store.path, FileTest.EXISTS));

            fixture.cache_update (tool);
            fixture.policy.enable ();
            fixture.policy.observe ("idle");
            fixture.apply ();
            assert (fixture.store.load ().records.size == 1);
            var previous_requests = source.requests;
            var previous_state = Utils.Filesystem.get_file_content (fixture.store.path);
            body = fixture.run ("restart-status", out status, out output);
            assert (status == 0 && body.get_boolean_member ("restart_pending"));
            assert (source.requests == previous_requests);
            assert (Utils.Filesystem.get_file_content (fixture.store.path) == previous_state);
        } finally {
            fixture.close ();
        }
    }

    private void test_companion_preserves_identity () {
        var fixture = new CompanionFixture ();
        try {
            var group = fixture.runner.group;
            var definition = new ProviderRegistry ().get_by_id ("proton-cachyos-wineland");
            assert (definition != null);
            var default_url = "https://fixtures.invalid/default.zip";
            var variant_url = "https://fixtures.invalid/wow64.zip";
            var upstream = new Release ("v2", "", "", new Models.Assets.Asset ("runner.zip", default_url),
                "", 0, "release-v2", "v2");
            upstream.variants.add (new Models.Variant ("x86-64", "x86_64", "", true, default_url));
            var variant = new Models.Variant ("x86-64-wow64", "x86_64_wow64", "", false, variant_url);
            upstream.variants.add (variant);
            var tool = new ProviderTool.with_catalog ((!) definition, new StaticReleaseSource (upstream), group,
                InstallLayout.template ("default", "$release_name"));
            group.tools.add (tool);

            var old_name = tool.get_directory_name ("Proton-CachyOS Wineland Latest", variant);
            var directory = seed_managed_installation (tool, old_name, "assigned-key-in-steam", "Old name");
            var old = new Utils.Metadata ();
            old.runner_title = "Proton-CachyOS Wineland";
            old.runner_endpoint = tool.endpoint;
            old.tag = "v1";
            assert (old.save (directory));
            var cache_path = ArchiveWorkflowSupport.get_cache_archive_path (Globals.CACHE_PATH, tool.provider_id,
                upstream, variant_url, ".zip");
            assert (Utils.Filesystem.create_directory (Path.get_dirname (cache_path)));
            assert (Utils.Filesystem.modify_file (Path.build_filename (directory, "user_settings.py"), "keep settings"));
            try {
                FileUtils.set_data (cache_path, Base64.decode (Utils.Filesystem.get_file_content (
                    "fixtures/archives/wrapped-manifest-runner.zip.base64").strip ()));
            } catch (FileError e) {
                error ("Could not seed variant archive: %s", e.message);
            }
            fixture.policy.enable ();
            fixture.policy.observe ("idle");
            var body = fixture.apply ();
            assert_slot_status (companion_result (body, tool), "updated");
            assert (Utils.Metadata.load (directory).variant_id == variant.id);
            assert (Utils.Metadata.load (directory).release_id == "release-v2");
            assert (Utils.VDF.CompatibilityToolLoader.from_path (directory).internal_title == "assigned-key-in-steam");
            assert (Utils.Filesystem.get_file_content (Path.build_filename (directory, "user_settings.py")) == "keep settings");
            assert (!FileUtils.test (Path.build_filename (fixture.root, "compatibilitytools.d",
                tool.get_directory_name (tool.title + " Latest", variant)), FileTest.EXISTS));
        } finally {
            fixture.close ();
        }
    }

    private void test_companion_deferred () {
        var fixture = new CompanionFixture ();
        try {
            var installed = fixture.seed_update ();
            fixture.cache_update ();
            fixture.policy.enable ();
            fixture.policy.observe ("playing");
            var playing = companion_result (fixture.apply (), fixture.runner);
            assert_slot_status (playing, "deferred");
            assert (playing.get_string_member ("reason") == "game_running");

            fixture.policy.observe ("unknown");
            assert_slot_status (companion_result (fixture.apply (), fixture.runner), "deferred");
            fixture.policy.observe ("idle", 7000);
            var stale = companion_result (fixture.apply (), fixture.runner);
            assert_slot_status (stale, "deferred");
            assert (stale.get_string_member ("reason") == "game_state_unknown");
            fixture.policy.observe ("idle", -1000);
            assert_slot_status (companion_result (fixture.apply (), fixture.runner), "deferred");
            fixture.policy.observe ("idle", 0, "previous-login");
            assert_slot_status (companion_result (fixture.apply (), fixture.runner), "deferred");
            fixture.policy.disconnect_observer ();
            assert_slot_status (companion_result (fixture.apply (), fixture.runner), "deferred");
            assert (Utils.Metadata.load (installed).tag == "v1");
            assert (fixture.recorder.receipts.is_empty);
        } finally {
            fixture.close ();
        }
    }

    private void test_companion_final_gate () {
        var fixture = new CompanionFixture ();
        try {
            var installed = fixture.seed_update ();
            fixture.cache_update ();
            fixture.policy.enable ();
            fixture.policy.observe ("idle");
            Test.message ("Starting a game after archive staging");
            var starts_game = new FinalStageQuery (installed, () => {
                fixture.policy.observe ("playing");
            });
            InstallationService.instance.configure_compatibility_process_guard (
                new CompatibilityProcessGuard (starts_game));
            assert_slot_status (companion_result (fixture.apply (), fixture.runner), "deferred");
            assert (starts_game.exercised);
            assert (Utils.Metadata.load (installed).tag == "v1");
            assert (!FileUtils.test (replacement_journal (installed), FileTest.EXISTS));

            fixture.policy.observe ("idle");
            Test.message ("Canceling while the staged archive is pending promotion");
            var cancellable = new Cancellable ();
            var cancel_at_stage = new FinalStageQuery (installed, () => {
                cancellable.cancel ();
            });
            InstallationService.instance.configure_compatibility_process_guard (
                new CompatibilityProcessGuard (cancel_at_stage));
            int status;
            CLI.RecordingCliOutputSink output;
            var canceled = fixture.run ("apply", out status, out output, cancellable);
            assert (cancel_at_stage.exercised && cancellable.is_cancelled ());
            assert (status == 130 && canceled.get_string_member ("status") == "canceled");
            assert (canceled.get_int_member ("updated_count") == 0);
            assert (Utils.Metadata.load (installed).tag == "v1");
            assert (!FileUtils.test (replacement_journal (installed), FileTest.EXISTS));
            assert (fixture.recorder.receipts.is_empty);

            fixture.policy.observe ("idle");
            Test.message ("Reloading Decky while the staged archive is pending promotion");
            var reload_at_stage = new FinalStageQuery (installed, () => {
                fixture.policy.observe ("idle", 0, null, "reloaded-plugin");
            });
            InstallationService.instance.configure_compatibility_process_guard (
                new CompatibilityProcessGuard (reload_at_stage));
            assert_slot_status (companion_result (fixture.apply (), fixture.runner), "deferred");
            assert (reload_at_stage.exercised && Utils.Metadata.load (installed).tag == "v1");

            Test.message ("Rejecting a slot changed by another writer during staging");
            fixture.policy.observe ("idle", 0, null, "reloaded-plugin");
            var change_at_stage = new FinalStageQuery (installed, () => {
                var changed = Utils.Metadata.load (installed);
                changed.tag = "concurrent-release";
                changed.release_id = "fixture-concurrent-release";
                assert (changed.save (installed));
            });
            InstallationService.instance.configure_compatibility_process_guard (
                new CompatibilityProcessGuard (change_at_stage));
            var skipped = companion_result (fixture.apply (), fixture.runner);
            assert_slot_status (skipped, "skipped");
            assert (skipped.get_string_member ("reason") == "slot_changed");
            assert (change_at_stage.exercised);
            assert (Utils.Metadata.load (installed).tag == "concurrent-release");
            assert (fixture.recorder.receipts.is_empty);

            Test.message ("Retrying from the new Decky session");
            configure_fixture_services (fixture.recorder, fixture.root);
            fixture.policy.observe ("idle", 0, null, "reloaded-plugin");
            assert_slot_status (companion_result (fixture.apply (), fixture.runner), "updated");
            assert (Utils.Metadata.load (installed).tag == "v2");
        } finally {
            fixture.close ();
        }
    }

    private void test_companion_manual_apply () {
        var fixture = new CompanionFixture ();
        try {
            fixture.policy.mode = GamingUpdateSessionMode.DESKTOP;
            var installed = fixture.seed_update ();
            fixture.cache_update ();
            // Automatically published observations alone cannot authorize a manual apply.
            fixture.policy.observe ("idle");
            assert_slot_status (companion_result (fixture.apply (), fixture.runner), "deferred");

            fixture.policy.observe ("playing", 0, null, "manual", true);
            var playing = companion_result (fixture.apply (), fixture.runner);
            assert_slot_status (playing, "deferred");
            assert (playing.get_string_member ("reason") == "game_running");
            fixture.policy.observe ("unknown", 0, null, "manual", true);
            assert (companion_result (fixture.apply (), fixture.runner).get_string_member ("reason") == "game_state_unknown");
            fixture.policy.observe ("idle", 7000, null, "manual", true);
            assert_slot_status (companion_result (fixture.apply (), fixture.runner), "deferred");
            fixture.policy.observe ("idle", 0, "previous-login", "manual", true);
            assert_slot_status (companion_result (fixture.apply (), fixture.runner), "deferred");

            fixture.policy.observe ("idle", 0, null, "manual", true);
            var revoke_at_stage = new FinalStageQuery (installed, () => {
                fixture.policy.disconnect_observer (true);
            });
            InstallationService.instance.configure_compatibility_process_guard (
                new CompatibilityProcessGuard (revoke_at_stage));
            assert_slot_status (companion_result (fixture.apply (), fixture.runner), "deferred");
            assert (revoke_at_stage.exercised && Utils.Metadata.load (installed).tag == "v1");

            fixture.policy.observe ("idle", 0, null, "manual", true);
            var switch_at_stage = new FinalStageQuery (installed, () => {
                fixture.policy.mode = GamingUpdateSessionMode.GAMING;
            });
            InstallationService.instance.configure_compatibility_process_guard (
                new CompatibilityProcessGuard (switch_at_stage));
            assert_slot_status (companion_result (fixture.apply (), fixture.runner), "deferred");
            assert (switch_at_stage.exercised && Utils.Metadata.load (installed).tag == "v1");

            fixture.policy.mode = GamingUpdateSessionMode.DESKTOP;
            fixture.policy.observe ("idle", 0, null, "manual", true);
            var enable_at_stage = new FinalStageQuery (installed, () => {
                fixture.policy.enable ();
                fixture.policy.observe ("idle", 0, null, "manual");
            });
            InstallationService.instance.configure_compatibility_process_guard (
                new CompatibilityProcessGuard (enable_at_stage));
            assert_slot_status (companion_result (fixture.apply (), fixture.runner), "deferred");
            assert (enable_at_stage.exercised && Utils.Metadata.load (installed).tag == "v1");
            assert (fixture.recorder.receipts.is_empty);

            fixture.policy.disable ();
            configure_fixture_services (fixture.recorder, fixture.root);
            fixture.policy.observe ("idle", 0, null, "manual", true);
            assert_slot_status (companion_result (fixture.apply (), fixture.runner), "updated");
            assert (Utils.Metadata.load (installed).tag == "v2");
            assert (fixture.recorder.receipts.size == 1);
        } finally {
            fixture.close ();
        }
    }

    private void test_companion_recovery (bool legacy_journal, bool manual = false) {
        var fixture = new CompanionFixture ();
        try {
            var installed = fixture.seed_update (null, "v2", legacy_journal ? null : "Renamed Fixture Slot");
            var backup = slot_artifact (installed, ".protonplus-previous-");
            var journal = replacement_journal (installed);
            assert (FileUtils.rename (installed, backup) == 0);
            var contents = legacy_journal ? "prepared" : "prepared\n" + Path.get_basename (installed);
            assert (Utils.Filesystem.modify_file (journal, contents));
            if (!manual)
                fixture.policy.enable ();
            fixture.policy.observe ("playing", 0, null, "recovery", manual);

            var check = companion_result (fixture.check (), fixture.runner);
            assert (check.get_boolean_member ("recovery_pending"));
            assert (!FileUtils.test (installed, FileTest.EXISTS));
            assert (FileUtils.test (backup, FileTest.IS_DIR));
            var deferred = companion_result (fixture.apply (), fixture.runner);
            assert_slot_status (deferred, "deferred");
            assert (!FileUtils.test (installed, FileTest.EXISTS));
            assert (FileUtils.test (journal, FileTest.IS_REGULAR));

            fixture.policy.observe ("idle", 0, null, "recovery", manual);
            var game_during_recovery = new FinalStageQuery (installed, () => {
                fixture.policy.observe ("playing", 0, null, "recovery", manual);
            });
            InstallationService.instance.configure_compatibility_process_guard (
                new CompatibilityProcessGuard (game_during_recovery));
            assert_slot_status (companion_result (fixture.apply (), fixture.runner), "deferred");
            assert (game_during_recovery.exercised && !FileUtils.test (installed, FileTest.EXISTS));
            assert (FileUtils.test (journal, FileTest.IS_REGULAR));

            configure_fixture_services (fixture.recorder, fixture.root);
            fixture.policy.observe ("idle", 0, null, "recovery", manual);
            assert_slot_status (companion_result (fixture.apply (), fixture.runner), "up_to_date");
            assert (Utils.Metadata.load (installed).tag == "v2");
            assert (!FileUtils.test (backup, FileTest.EXISTS));
            assert (!FileUtils.test (journal, FileTest.EXISTS));
        } finally {
            fixture.close ();
        }
    }

    private void test_companion_timer_handoff () {
        var fixture = new CompanionFixture ();
        try {
            var native_source = new StaticReleaseSource (fixture.latest);
            var native = fixture.add ("fixture-native-timer", "Fixture Native Timer", native_source);
            fixture.seed_update (native, "v2");
            var other = new FixtureLutrisLauncher (Path.build_filename (fixture.root, "other"));
            var group = new Group ("Fixture", "", "/runners/wine", other, "fixture");
            other.groups = { group };
            group.tools = new Gee.LinkedList<Tool> ();
            var other_source = new StaticReleaseSource (fixture.latest);
            var other_tool = add_runner (other, group, "fixture-other-timer", "Fixture Other Timer", fixture.latest,
                null, Category.WINE, null, other_source);
            fixture.seed_update (other_tool, "v2");
            fixture.launchers.add (other);

            fixture.policy.enable ();
            fixture.policy.observe ("playing");
            var args = new string[] { "protonplus", "update", "all" };
            assert (run_cli (args, fixture.handler (new CLI.RecordingCliOutputSink ())) == 0);
            assert (native_source.requests == 0 && other_source.requests == 1);

            fixture.policy.disconnect_observer ();
            fixture.policy.mode = GamingUpdateSessionMode.UNKNOWN;
            assert (run_cli (args, fixture.handler (new CLI.RecordingCliOutputSink ())) == 0);
            assert (native_source.requests == 0 && other_source.requests == 2);

            fixture.policy.mode = GamingUpdateSessionMode.DESKTOP;
            fixture.policy.observe ("playing");
            assert (run_cli (args, fixture.handler (new CLI.RecordingCliOutputSink ())) == 0);
            assert (native_source.requests == 0 && other_source.requests == 3);
            fixture.policy.observe ("unknown");
            assert (run_cli (args, fixture.handler (new CLI.RecordingCliOutputSink ())) == 0);
            assert (native_source.requests == 0 && other_source.requests == 4);
            fixture.policy.observe ("unknown", 7000);
            assert (run_cli (args, fixture.handler (new CLI.RecordingCliOutputSink ())) == 0);
            assert (native_source.requests == 1 && other_source.requests == 5);
            fixture.policy.disconnect_observer ();
            assert (run_cli (args, fixture.handler (new CLI.RecordingCliOutputSink ())) == 0);
            assert (native_source.requests == 2 && other_source.requests == 6);

            fixture.policy.mode = GamingUpdateSessionMode.GAMING;
            fixture.policy.session_id = "new-login";
            assert (run_cli (args, fixture.handler (new CLI.RecordingCliOutputSink ())) == 0);
            assert (native_source.requests == 2 && other_source.requests == 7);

            fixture.policy.disable ();
            fixture.policy.observe ("idle", 0, null, "manual", true);
            Test.message ("Manual apply observation leaves automatic scheduling with the timer");
            assert (run_cli (args, fixture.handler (new CLI.RecordingCliOutputSink ())) == 0);
            assert (native_source.requests == 3 && other_source.requests == 8);

            var installed = fixture.seed_update ();
            fixture.cache_update ();
            var enable_at_stage = new FinalStageQuery (installed, () => {
                fixture.policy.enable ();
                fixture.policy.observe ("playing");
            });
            InstallationService.instance.configure_compatibility_process_guard (
                new CompatibilityProcessGuard (enable_at_stage));
            assert (run_cli (args, fixture.handler (new CLI.RecordingCliOutputSink ())) == 0);
            assert (enable_at_stage.exercised);
            assert (Utils.Metadata.load (installed).tag == "v1");
            assert (other_source.requests == 9);
        } finally {
            fixture.close ();
        }
    }

    private void test_steam_lifecycle_receipts () {
        var root = temporary_directory ();
        var previous_cache = Globals.CACHE_PATH;
        var previous_capabilities = Globals.CPU_CAPABILITIES;
        Globals.CACHE_PATH = Path.build_filename (root, "cache");
        Globals.CPU_CAPABILITIES = new CpuCapabilities (CpuArchitecture.X86_64, X86_64Level.V2);
        InstallationService.reset_lifecycle_configuration_for_tests ();
        SteamConfigurationService.reset_configuration ();

        try {
            var install_url = "https://fixtures.invalid/install.zip";
            var install_release = release ("v2", "v2", install_url);
            ProviderTool install_runner;
            var install_launcher = setup_launcher (Path.build_filename (root, "install"),
                "fixture-install", "Fixture Install", install_release, out install_runner);
            cache_archive (Globals.CACHE_PATH, install_runner, install_release);
            var install_recorder = new RecordingSteamChange ();
            configure_fixture_services (install_recorder, root);
            var install_output = new ProtonPlus.CLI.RecordingCliOutputSink ();
            var install_handler = new FixtureHandler (launcher_list (install_launcher),
                FixtureJobBehavior.NORMAL, install_output);
            assert (run_cli ({ "protonplus", "install", install_launcher.instance_id,
                install_runner.provider_id, "latest" }, install_handler) == 0);
            assert (install_handler.last_job != null);
            assert (install_output.stdout_text.contains ("Successfully installed Fixture Install Latest"));
            assert (install_output.stderr_text == "");
            assert_single_receipt (install_recorder, SteamChangeKind.COMPATIBILITY_TOOL_INSTALLED,
                install_launcher, ((!) install_handler.last_job).install_location);

            InstallationService.reset_lifecycle_configuration_for_tests ();
            SteamConfigurationService.reset_configuration ();
            var uninstall_recorder = new RecordingSteamChange ();
            configure_fixture_services (uninstall_recorder, root);
            var uninstall_output = new ProtonPlus.CLI.RecordingCliOutputSink ();
            var uninstall_handler = new FixtureHandler (launcher_list (install_launcher),
                FixtureJobBehavior.NORMAL, uninstall_output);
            assert (run_cli ({ "protonplus", "uninstall", install_launcher.instance_id,
                install_runner.provider_id, "all" }, uninstall_handler) == 0);
            assert (uninstall_handler.last_job != null);
            assert (uninstall_output.stdout_text.contains ("Successfully uninstalled Fixture Install Latest"));
            assert (uninstall_output.stderr_text == "");
            assert_single_receipt (uninstall_recorder, SteamChangeKind.COMPATIBILITY_TOOL_REMOVED,
                install_launcher, ((!) uninstall_handler.last_job).install_location);

            var update_url = "https://fixtures.invalid/update.zip";
            var update_release = release ("v2", "v2", update_url);
            ProviderTool update_runner;
            var update_launcher = setup_launcher (Path.build_filename (root, "update"),
                "fixture-update", "Fixture Update", update_release, out update_runner);
            seed_latest_installation (update_runner, "v1");
            cache_archive (Globals.CACHE_PATH, update_runner, update_release);
            InstallationService.reset_lifecycle_configuration_for_tests ();
            SteamConfigurationService.reset_configuration ();
            var update_recorder = new RecordingSteamChange ();
            configure_fixture_services (update_recorder, root);
            var update_output = new ProtonPlus.CLI.RecordingCliOutputSink ();
            var update_handler = new FixtureHandler (launcher_list (update_launcher),
                FixtureJobBehavior.NORMAL, update_output);
            assert (run_cli ({ "protonplus", "update", update_launcher.instance_id,
                update_runner.provider_id }, update_handler) == 0);
            assert (update_output.stdout_text.contains ("Successfully updated Fixture Update"));
            assert (update_output.stderr_text == "");
            var update_location = Path.build_filename (update_launcher.directory, "compatibilitytools.d",
                "%s Latest".printf (update_runner.title));
            assert_single_receipt (update_recorder,
                SteamChangeKind.COMPATIBILITY_TOOL_UPDATED_OR_REPLACED, update_launcher, update_location);
            assert (run_cli ({ "protonplus", "update", update_launcher.instance_id,
                update_runner.provider_id }, new FixtureHandler (launcher_list (update_launcher))) == 0);
            assert (update_recorder.receipts.size == 1);

            var rejected_handler = new FixtureHandler (launcher_list (update_launcher));
            assert (run_cli ({ "protonplus", "install", update_launcher.instance_id,
                "unknown-runner", "latest" }, rejected_handler) == 1);
            assert (update_recorder.receipts.size == 1);

            var incompatible_url = "https://fixtures.invalid/incompatible.zip";
            ProviderTool incompatible_runner;
            var incompatible_launcher = setup_launcher (Path.build_filename (root, "incompatible"),
                "fixture-incompatible", "Fixture Incompatible", release ("v2", "v2", incompatible_url,
                    VariantCompatibility.for_x86_64_level (X86_64Level.V3)), out incompatible_runner);
            assert (run_cli ({ "protonplus", "install", incompatible_launcher.instance_id,
                incompatible_runner.provider_id, "latest" }, new FixtureHandler (launcher_list (incompatible_launcher))) == 1);
            assert (update_recorder.receipts.size == 1);

            var cancel_url = "https://fixtures.invalid/cancel.zip";
            ProviderTool cancel_runner;
            var cancel_launcher = setup_launcher (Path.build_filename (root, "cancel"),
                "fixture-cancel", "Fixture Cancel", release ("v2", "v2", cancel_url), out cancel_runner);
            var cancel_handler = new FixtureHandler (launcher_list (cancel_launcher), FixtureJobBehavior.CANCEL_DOWNLOAD);
            assert (run_cli ({ "protonplus", "install", cancel_launcher.instance_id,
                cancel_runner.provider_id, "latest" }, cancel_handler) == 1);
            assert (cancel_handler.last_job != null && ((!) cancel_handler.last_job).canceled);
            assert (update_recorder.receipts.size == 1);

            var failed_url = "https://fixtures.invalid/failed.zip";
            var failed_release = release ("v2", "v2", failed_url);
            ProviderTool failed_runner;
            var failed_launcher = setup_launcher (Path.build_filename (root, "failed"),
                "fixture-failed", "Fixture Failed", failed_release, out failed_runner);
            cache_archive (Globals.CACHE_PATH, failed_runner, failed_release);
            var failed_output = new ProtonPlus.CLI.RecordingCliOutputSink ();
            var failed_handler = new FixtureHandler (launcher_list (failed_launcher),
                FixtureJobBehavior.FAIL_PROMOTION, failed_output);
            assert (run_cli ({ "protonplus", "install", failed_launcher.instance_id,
                failed_runner.provider_id, "latest" }, failed_handler) == 1);
            assert (failed_output.stderr_text.contains ("Error: Installation failed: Moving failed"));
            assert (update_recorder.receipts.size == 1);

            var persistence_url = "https://fixtures.invalid/persistence.zip";
            var persistence_release = release ("v2", "v2", persistence_url);
            ProviderTool persistence_runner;
            var persistence_launcher = setup_launcher (Path.build_filename (root, "persistence"),
                "fixture-persistence", "Fixture Persistence", persistence_release, out persistence_runner);
            cache_archive (Globals.CACHE_PATH, persistence_runner, persistence_release);
            InstallationService.reset_lifecycle_configuration_for_tests ();
            SteamConfigurationService.reset_configuration ();
            var persistence_recorder = new RecordingSteamChange ();
            persistence_recorder.next_result = SteamRestartRecordResult.PERSISTENCE_FAILED;
            configure_fixture_services (persistence_recorder, root);
            var persistence_output = new ProtonPlus.CLI.RecordingCliOutputSink ();
            var persistence_handler = new FixtureHandler (launcher_list (persistence_launcher),
                FixtureJobBehavior.NORMAL, persistence_output);
            assert (run_cli ({ "protonplus", "install", persistence_launcher.instance_id,
                persistence_runner.provider_id, "latest" }, persistence_handler) == 0);
            assert (persistence_handler.last_job != null);
            assert (((!) persistence_handler.last_job).steam_restart_warning != null);
            assert (persistence_output.stdout_text.contains ("Warning:"));
            assert (persistence_output.stderr_text == "");
            assert (FileUtils.test (((!) persistence_handler.last_job).install_location, FileTest.IS_DIR));
            assert (persistence_recorder.receipts.size == 1);

            InstallationService.reset_lifecycle_configuration_for_tests ();
            SteamConfigurationService.reset_configuration ();
            assert (SteamConfigurationService.instance == null);
            var teardown_url = "https://fixtures.invalid/teardown.zip";
            var teardown_release = release ("v2", "v2", teardown_url);
            ProviderTool teardown_runner;
            var teardown_launcher = setup_launcher (Path.build_filename (root, "teardown"),
                "fixture-teardown", "Fixture Teardown", teardown_release, out teardown_runner);
            cache_archive (Globals.CACHE_PATH, teardown_runner, teardown_release);
            assert (run_cli ({ "protonplus", "install", teardown_launcher.instance_id,
                teardown_runner.provider_id, "latest" }, new FixtureHandler (launcher_list (teardown_launcher))) == 0);
            assert (persistence_recorder.receipts.size == 1);
        } finally {
            InstallationService.reset_lifecycle_configuration_for_tests ();
            SteamConfigurationService.reset_configuration ();
            Globals.CPU_CAPABILITIES = previous_capabilities;
            Globals.CACHE_PATH = previous_cache;
            assert (delete_directory (root));
        }
    }
}
