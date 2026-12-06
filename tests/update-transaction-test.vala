namespace AppTests.UpdateTransactionTest {
    using GLib;
    using ProtonPlus;
    using ProtonPlus.Models;
    using ProtonPlus.Models.Launchers;
    using ProtonPlus.Models.Providers;
    using ProtonPlus.Models.Tools;
    using ProtonPlus.Providers.Sources;
    using ProtonPlus.Services;

    private class FailingReleaseSource : Object, ReleaseSource {
        private ReturnCode code;
        public Release? recovered_release;

        public FailingReleaseSource (ReturnCode code) {
            this.code = code;
        }

        public async ReleasePageResult fetch_page (ProviderDefinition definition, int requested_page, int limit, Cancellable? cancellable = null) {
            if (recovered_release != null) {
                var releases = new Gee.LinkedList<Release> ();
                releases.add ((!) recovered_release);
                return ReleasePageResult.success (new ReleasePage (releases, requested_page + 1, false));
            }
            return ReleasePageResult.failure (code);
        }
    }

    private class StaticReleaseSource : Object, ReleaseSource {
        private Release release;
        public int requests { get; private set; default = 0; }

        public StaticReleaseSource (Release release) {
            this.release = release;
        }

        public async ReleasePageResult fetch_page (ProviderDefinition definition, int requested_page, int limit, Cancellable? cancellable = null) {
            requests++;
            var releases = new Gee.LinkedList<Release> ();
            releases.add (release);
            return ReleasePageResult.success (new ReleasePage (releases, requested_page + 1, false));
        }
    }

    private class FixtureCoordinator : Object, ProtonPlus.Services.InstallationOperationCoordinator {
        public int install_calls { get; private set; default = 0; }
        public string selected_url { get; private set; default = ""; }
        public string selected_variant_id { get; private set; default = ""; }

        public async ReturnCode install_for_update (ProtonPlus.Services.InstallJob job) {
            install_calls++;
            selected_url = job.selected_asset.download_url;
            selected_variant_id = job.selected_variant_id ?? "";
            return ReturnCode.FILESYSTEM_ERROR;
        }
    }

    private class SettingsCollisionJob : InstallJob {
        public SettingsCollisionJob (Release release, ProviderTool runner, string directory) {
            base (release, runner, InstallJob.Mode.LATEST, directory);
        }

        public override async bool promote_staged_installation (string staged_install_path) {
            // Model an archive whose settings path cannot accept a file.
            assert (ProtonPlus.Utils.Filesystem.create_directory (
                Path.build_filename (staged_install_path, "user_settings.py")));
            return yield base.promote_staged_installation (staged_install_path);
        }
    }

    private class BackupCleanupFailureJob : InstallJob {
        public int cleanup_attempts { get; private set; }
        public string leftover_path { get; private set; }

        public BackupCleanupFailureJob (Release release, ProviderTool runner, string directory) {
            base (release, runner, InstallJob.Mode.LATEST, directory);
        }

        public override async bool delete_replacement_backup (string path) {
            cleanup_attempts++;
            leftover_path = path;
            // Simulate a partial cleanup, after the backup has lost user settings.
            assert (FileUtils.unlink (Path.build_filename (path, "user_settings.py")) == 0);
            return false;
        }
    }

    private class FixtureSteamLauncher : Launcher {
        private SteamRestartTarget target;

        public FixtureSteamLauncher (string root) {
            base ("Steam fixture", InstallationTypes.SYSTEM, "", { root }, "steam",
                null, root, "steam", "steam-system");
            target = SteamRestartTarget.for_native (root, "Steam", "steam.desktop");
        }

        public override SteamRestartTarget? get_steam_restart_target () {
            return target;
        }
    }

    private class RecordingSteamChange : Object, SteamChangeRecorder {
        public Gee.List<SteamChangeReceipt> receipts = new Gee.ArrayList<SteamChangeReceipt> ();

        public SteamRestartRecordResult record (SteamChangeReceipt receipt) {
            receipts.add (receipt);
            return SteamRestartRecordResult.ADDED;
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
            var executable = Path.build_filename (target, "proton");
            var argv = new Gee.ArrayList<string> ();
            argv.add (executable);
            var records = new Gee.ArrayList<CompatibilityProcessRecord> ();
            records.add (new CompatibilityProcessRecord (9090, executable, argv));
            return CompatibilityProcessInspectionResult.clear (records);
        }
    }

    public void register_tests () {
        Test.add_func ("/update-transaction/interrupted-between-renames", () => test_recovery (false, false));
        Test.add_func ("/update-transaction/interrupted-after-promotion", () => test_recovery (true, false));
        Test.add_func ("/update-transaction/interrupted-after-commit", () => test_recovery (true, true));
        Test.add_func ("/update-transaction/unavailable-replacement-reports-error", () => test_recovery (false, false, false));
        Test.add_func ("/update-transaction/completion-follows-finalization", () => test_update_completion (false));
        Test.add_func ("/update-transaction/completion-follows-rollback", () => test_update_completion (true));
        Test.add_func ("/update-transaction/failed-backup-cleanup-keeps-update", () => test_update_completion (false, true));
        Test.add_func ("/update-transaction/migrates-settings-prefix-and-cleans-backup", test_migrates_settings_prefix_and_cleans_backup);
        Test.add_func ("/update-transaction/settings-collision-replaces-archive-copy", test_settings_collision_replaces_archive_copy);
        Test.add_func ("/update-transaction/settings-copy-failure-rolls-back-runner", test_settings_copy_failure_rolls_back_runner);
        Test.add_func ("/update-transaction/migrates-settings-symlink", test_migrates_settings_symlink);
        Test.add_func ("/update-transaction/migrates-dangling-settings-symlink", test_migrates_dangling_settings_symlink);
        Test.add_func ("/update-transaction/migrates-prefix-symlinks", test_migrates_prefix_symlinks);
        Test.add_func ("/update-transaction/settings-symlink-replaces-archive-copy", test_settings_symlink_replaces_archive_copy);
        Test.add_func ("/update-transaction/latest-lookup-failures-are-propagated", test_latest_lookup_failures_are_propagated);
        Test.add_func ("/update-transaction/failed-lookup-can-retry-exact-update", test_failed_lookup_can_retry_exact_update);
        Test.add_func ("/update-transaction/latest-identity-controls-update-detection", test_latest_identity_controls_update_detection);
        Test.add_func ("/update-transaction/latest-actions-release-identity-and-legacy-tag", test_latest_actions_release_identity);
        Test.add_func ("/update-transaction/latest-restores-installed-variant", test_latest_restores_installed_variant);
        Test.add_func ("/update-transaction/sarek-packaging-transition", test_sarek_packaging_transition);
        Test.add_func ("/update-transaction/latest-incompatible-restored-variant-is-skipped", test_latest_incompatible_restored_variant_is_skipped);
        Test.add_func ("/update-transaction/latest-legacy-variant-falls-back-to-compatible-release", test_latest_legacy_variant_falls_back_to_compatible_release);
        Test.add_func ("/update-transaction/latest-legacy-variant-without-compatible-release-is-untouched", test_latest_legacy_variant_without_compatible_release_is_untouched);
        Test.add_func ("/update-transaction/stable-variant-id-survives-release-display-name-change", test_stable_variant_id_survives_release_display_name_change);
        Test.add_func ("/update-transaction/renamed-latest-updates-and-removes-original-slot", test_renamed_latest_update);
        Test.add_func ("/update-transaction/renamed-latest-backup-restores-original-slot", test_renamed_latest_backup);
        Test.add_func ("/update-transaction/renamed-current-latest-persists-slot-mode", test_renamed_current_latest);
        Test.add_func ("/update-transaction/bulk-update-shares-feed-across-installations", () => test_bulk_update_shares_feed (false));
        Test.add_func ("/update-transaction/bulk-update-stops-after-cancellation", () => test_bulk_update_shares_feed (true));
        Test.add_func ("/update-transaction/bulk-updates-skip-incompatible-targets", test_bulk_updates_skip_incompatible_targets);
        Test.add_func ("/update-transaction/bulk-updates-relocated-collection", () => test_linked_tool_updates (false));
        Test.add_func ("/update-transaction/linked-tool-is-reported-and-preserved", () => test_linked_tool_updates (true));
        Test.add_func ("/update-transaction/background-update-records-steam-receipt", test_background_update_records_steam_receipt);
        Test.add_func ("/update-transaction/bulk-update-uses-target-aware-process-policy", test_bulk_update_uses_target_aware_process_policy);
    }

    private string create_temp_directory () {
        try {
            InstallationService.instance.configure_compatibility_process_guard (
                new CompatibilityProcessGuard (new EmptyCompatibilityProcessQuery ())
            );
            return DirUtils.make_tmp ("protonplus-update-transaction-test-XXXXXX");
        } catch (FileError e) {
            critical ("Could not create test directory: %s", e.message);
            assert_not_reached ();
        }
    }

    private ReturnCode finalize_replacement (string runner_directory, string backup_directory, bool migrate_default_prefix) {
        var loop = new MainLoop ();
        ReturnCode result = ReturnCode.FILESYSTEM_ERROR;
        var workflow = new ProtonPlus.Services.StandardArchiveWorkflow ();

        workflow.finalize_replaced_runner.begin (
            runner_directory,
            backup_directory,
            migrate_default_prefix,
            null,
            (obj, res) => {
                result = workflow.finalize_replaced_runner.end (res);
                loop.quit ();
            }
        );
        loop.run ();
        return result;
    }

    private ProviderTool failing_runner (string root, ReturnCode code) {
        var launcher = new Launcher ("Fixture", Launcher.InstallationTypes.SYSTEM, "", { root });
        var group = new Group ("Fixture", "", "", launcher);
        var definition = new ProviderDefinition (new ProviderConfig () {
            category = Category.PROTON,
            source_type = SourceType.GITHUB,
            provider_id = "fixture-failing",
            title = "Fixture Runner",
            description = "",
            endpoint = "https://example.test/releases",
            repository_url = "https://example.test/source",
            sort_priority = 1,
            variants = { new VariantDefinition ("standard", "default", "$release_name", true) },
            install_layouts = { InstallLayout.template ("default", "$release_name") }
        });
        return new ProviderTool.with_catalog (
            definition, new FailingReleaseSource (code), group, InstallLayout.template ("default", "$release_name")
        );
    }

    private ProviderTool static_runner (string root, Release release, Launcher? launcher = null) {
        launcher = launcher ?? new Launcher ("Fixture", Launcher.InstallationTypes.SYSTEM, "", { root });
        var group = new Group ("Fixture", "", "", launcher);
        var definition = new ProviderDefinition (new ProviderConfig () {
            category = Category.PROTON,
            source_type = SourceType.GITHUB,
            provider_id = "fixture-static",
            title = "Fixture Runner",
            description = "",
            endpoint = "https://example.test/releases",
            repository_url = "https://example.test/source",
            sort_priority = 1,
            variants = { new VariantDefinition ("standard", "default", "$release_name", true) },
            install_layouts = { InstallLayout.template ("default", "$release_name") }
        });
        if (release.variants.size == 0) {
            release.variants.add (new ProtonPlus.Models.Variant (
                "default", "Default", "", true, release.asset.download_url
            ));
        }
        return new ProviderTool.with_catalog (
            definition, new StaticReleaseSource (release), group,
            InstallLayout.template ("default", "$release_name")
        );
    }

    private ReturnCode update_specific_runner (ProviderTool runner) {
        return update_specific_runner_with_coordinator (runner, new FixtureCoordinator ());
    }

    private ReturnCode service_update_specific_runner (ProviderTool runner) {
        var loop = new MainLoop ();
        ReturnCode result = ReturnCode.FILESYSTEM_ERROR;
        InstallationService.instance.update_specific_runner.begin (runner, (obj, response) => {
            result = InstallationService.instance.update_specific_runner.end (response);
            loop.quit ();
        });
        loop.run ();
        return result;
    }

    private ReturnCode update_specific_runner_with_coordinator (
        ProviderTool runner,
        FixtureCoordinator coordinator,
        string? installation_location = null
    ) {
        var loop = new MainLoop ();
        ReturnCode result = ReturnCode.FILESYSTEM_ERROR;
        var workflow = new ProtonPlus.Services.StandardArchiveWorkflow ();
        workflow.update_specific_runner.begin (runner, coordinator, installation_location, null, (obj, response) => {
            result = workflow.update_specific_runner.end (response);
            loop.quit ();
        });
        loop.run ();
        return result;
    }

    private bool delete_directory (string path) {
        var loop = new MainLoop ();
        bool deleted = false;

        ProtonPlus.Utils.Filesystem.delete_directory.begin (path, (obj, result) => {
            deleted = ProtonPlus.Utils.Filesystem.delete_directory.end (result);
            loop.quit ();
        });
        loop.run ();
        return deleted;
    }

    private void create_file (string path, string content) {
        ProtonPlus.Utils.Filesystem.create_file (path, content);
        assert (ProtonPlus.Utils.Filesystem.get_file_content (path) == content);
    }

    private void cache_archive (string cache, ProviderTool runner, Release release,
        string fixture_name = "runner.zip.base64", string? variant_url = null) {
        var archive = ArchiveWorkflowSupport.get_cache_archive_path (
            cache, runner.provider_id, release, variant_url ?? release.asset.download_url, ".zip");
        assert (ProtonPlus.Utils.Filesystem.create_directory (Path.get_dirname (archive)));
        try {
            FileUtils.set_data (archive, Base64.decode (ProtonPlus.Utils.Filesystem.get_file_content (
                Path.build_filename ("fixtures", "archives", fixture_name)
            ).strip ()));
        } catch (FileError e) {
            critical ("Could not seed cached archive: %s", e.message);
            assert_not_reached ();
        }
    }

    private void seed_latest_installation (ProviderTool runner, string tag) {
        var directory = Path.build_filename (runner.group.launcher.directory, "compatibilitytools.d",
            "%s Latest".printf (runner.title));
        assert (ProtonPlus.Utils.Filesystem.create_directory (directory));
        var metadata = new ProtonPlus.Utils.Metadata ();
        metadata.tag = tag;
        metadata.provider_id = runner.provider_id;
        metadata.tool_id = runner.id;
        metadata.launcher_id = runner.group.launcher.tool_target_id;
        assert (metadata.save (directory));
    }

    private void assert_no_replacement_backup (string location) {
        try {
            var parent = Dir.open (Path.get_dirname (location));
            string? name;
            while ((name = parent.read_name ()) != null)
                assert (!name.has_prefix (".protonplus-previous-"));
        } catch (FileError e) {
            assert_not_reached ();
        }
    }

    private void test_linked_tool_updates (bool link_individual_tool) {
        var loop = new MainLoop ();
        test_linked_tool_updates_async.begin (link_individual_tool, (obj, result) => {
            test_linked_tool_updates_async.end (result);
            loop.quit ();
        });
        loop.run ();
    }

    private async void test_linked_tool_updates_async (bool link_individual_tool) {
        var root = create_temp_directory ();
        var previous_cache = Globals.CACHE_PATH;
        var previous_capabilities = Globals.CPU_CAPABILITIES;
        Globals.CACHE_PATH = Path.build_filename (root, "cache");
        Globals.CPU_CAPABILITIES = new CpuCapabilities (CpuArchitecture.X86_64, X86_64Level.V3);

        try {
            var launcher = new FixtureSteamLauncher (root);
            var group = new Group ("Proton", "", "/compatibilitytools.d", launcher, "proton");
            group.tools = new Gee.LinkedList<Models.Tool> ();
            launcher.groups = { group };
            var managed_root = launcher.get_primary_managed_tool_directory (group);
            var physical_root = Path.build_filename (root, "relocated");
            assert (DirUtils.create (physical_root, 0700) == 0);
            assert (Posix.symlink ("relocated", managed_root) == 0);

            var service = InstallationService.instance;
            var providers = new ProviderRegistry ();
            var launchers = new List<Launcher> ();
            launchers.append (launcher);
            var jobs = new Gee.ArrayList<InstallJob> ();
            var sources = new Gee.ArrayList<StaticReleaseSource> ();
            var provider_ids = new string[] { "proton-cachyos", "proton-ge" };
            var variant_ids = new string[] { "x86-64-v3", "x86" };
            var variant_suffixes = new string[] { "-x86_64_v3", "" };
            var external_tool = Path.build_filename (root, "external-installation");

            for (var index = 0; index < provider_ids.length; index++) {
                var definition = providers.get_by_id (provider_ids[index]);
                var release_url = "https://fixtures.invalid/%s.zip".printf (provider_ids[index]);
                var release = new Release ("v2", "", "", new Models.Assets.Asset ("runner.zip", release_url),
                    "", 0, "release-v2", "v2");
                foreach (var variant in definition.get_variants ())
                    if (variant.id == variant_ids[index])
                        release.variants.add (new Models.Variant (variant.id, variant.name, variant.format, variant.is_default,
                            release_url, variant.compatibility));
                assert (release.variants.size == 1);
                var source = new StaticReleaseSource (release);
                sources.add (source);
                var runner = new ProviderTool.with_catalog (definition, source, group, definition.get_install_layout ("steam"));
                group.tools.add (runner);
                var name = "%s Latest%s".printf (runner.title, variant_suffixes[index]);
                var location = Path.build_filename (managed_root, name);
                var linked = link_individual_tool && index == 0;
                var installation = linked ? external_tool : location;
                assert (DirUtils.create (installation, 0700) == 0);
                var metadata = new ProtonPlus.Utils.Metadata ();
                metadata.provider_id = runner.provider_id;
                metadata.tool_id = runner.id;
                metadata.launcher_id = launcher.tool_target_id;
                metadata.variant_id = variant_ids[index];
                metadata.tag = "v1";
                assert (metadata.save (installation));
                if (linked)
                    assert (Posix.symlink ("../external-installation", location) == 0);
                cache_archive (Globals.CACHE_PATH, runner, release);
                var job = new InstallJob (release, runner, InstallJob.Mode.LATEST);
                var variant = release.variants[0];
                job.set_selected_variant (variant.name, variant.resolved_asset (), variant.id);
                assert (job.install_location == location);
                jobs.add (job);
            }

            var expected = link_individual_tool ? ReturnCode.SYMLINKED_TOOL_DIRECTORY : ReturnCode.RUNNERS_UPDATED;
            assert ((yield service.check_for_updates (launchers)) == expected);
            assert (sources[0].requests == (link_individual_tool ? 0 : 1));
            assert (sources[1].requests == 1);
            assert_symlink_target (managed_root, "relocated");
            assert (ProtonPlus.Utils.Metadata.load (jobs[1].install_location).tag == "v2");
            var cachyos = jobs[0];
            var installed = ProtonPlus.Utils.Metadata.load (cachyos.install_location);
            assert (installed.tag == (link_individual_tool ? "v1" : "v2") && installed.variant_id == "x86-64-v3");
            if (link_individual_tool) {
                assert ((yield cachyos.update ()) == ReturnCode.SYMLINKED_TOOL_DIRECTORY);
                assert ((yield cachyos.install_replacement ()) == ReturnCode.SYMLINKED_TOOL_DIRECTORY);
                assert (sources[0].requests == 0);
                assert_symlink_target (cachyos.install_location, "../external-installation");
                assert (ProtonPlus.Utils.Metadata.load (external_tool).tag == "v1");
                assert (Posix.unlink (cachyos.install_location) == 0);
                assert (Posix.symlink ("../missing", cachyos.install_location) == 0);
                assert ((yield cachyos.install ()) == ReturnCode.SYMLINKED_TOOL_DIRECTORY);
                assert_symlink_target (cachyos.install_location, "../missing");
            }
            assert_no_replacement_backup (cachyos.install_location);
        } finally {
            InstallationService.reset_lifecycle_configuration_for_tests ();
            Globals.CACHE_PATH = previous_cache;
            Globals.CPU_CAPABILITIES = previous_capabilities;
            assert (yield ProtonPlus.Utils.Filesystem.delete_directory (root));
        }
    }

    private void test_recovery (bool promoted, bool committed, bool has_backup = true) {
        var root = create_temp_directory ();
        var directory = Path.build_filename (root, "Fixture Runner Latest");
        var key = Checksum.compute_for_string (ChecksumType.SHA256, Path.get_basename (directory));
        var backup = Path.build_filename (root, ".protonplus-previous-" + key);
        var receipt = Path.build_filename (root, ".protonplus-replacement-" + key);
        var release_id = committed ? "v2" : "v1";
        var release = new Release (release_id, "", "",
            new Models.Assets.Asset ("runner.zip", "https://fixtures.invalid/recovery.zip"),
            "", 0, release_id, release_id);
        var runner = static_runner (root, release, new FixtureSteamLauncher (root));
        var recorder = new RecordingSteamChange ();
        InstallationService.instance.configure_steam_change_recorder (recorder);
        try {
            var metadata = new ProtonPlus.Utils.Metadata ();
            if (has_backup) {
                assert (ProtonPlus.Utils.Filesystem.create_directory (backup));
                metadata.tag = "v1";
                assert (metadata.save (backup));
                create_file (Path.build_filename (backup, "user_settings.py"), "original");
            }
            if (promoted) {
                assert (ProtonPlus.Utils.Filesystem.create_directory (directory));
                metadata.tag = "v2";
                assert (metadata.save (directory));
                create_file (Path.build_filename (directory, "user_settings.py"), "promoted");
            }
            create_file (receipt, committed ? "committed" : "prepared");
            var job = new InstallJob (release, runner, InstallJob.Mode.LATEST, directory);
            // Repeat the same entry point after recovery to verify it is safe to retry.
            for (var attempt = 0; attempt < 2; attempt++) {
                var loop = new MainLoop ();
                ReturnCode code = ReturnCode.INVALID_DATA;
                job.update.begin ((obj, result) => {
                    code = job.update.end (result);
                    loop.quit ();
                });
                loop.run ();
                assert (code == (has_backup ? ReturnCode.NOTHING_TO_UPDATE : ReturnCode.FILESYSTEM_ERROR));
            }
            if (has_backup) {
                assert (ProtonPlus.Utils.Metadata.load (directory).tag == release_id);
                assert (ProtonPlus.Utils.Filesystem.get_file_content (Path.build_filename (directory, "user_settings.py"))
                    == (committed ? "promoted" : "original"));
                assert_no_replacement_backup (directory);
                assert (!FileUtils.test (receipt, FileTest.EXISTS));
            } else {
                assert (job.error_message != null && job.error_message.contains (directory));
                assert (FileUtils.test (receipt, FileTest.IS_REGULAR));
                assert (!FileUtils.test (directory, FileTest.EXISTS));
            }
            assert (recorder.receipts.size == (committed ? 1 : 0));
        } finally {
            InstallationService.reset_lifecycle_configuration_for_tests ();
            assert (delete_directory (root));
        }
    }

    private void test_update_completion (bool fail_migration, bool fail_cleanup = false) {
        var root = create_temp_directory ();
        var previous_cache = Globals.CACHE_PATH;
        Globals.CACHE_PATH = Path.build_filename (root, "cache");
        InstallationService.reset_lifecycle_configuration_for_tests ();
        InstallationService.instance.configure_compatibility_process_guard (
            new CompatibilityProcessGuard (new EmptyCompatibilityProcessQuery ()));
        var recorder = new RecordingSteamChange ();
        InstallationService.instance.configure_steam_change_recorder (recorder);
        var manager = ProtonPlus.Utils.DownloadManager.instance;
        ulong handler = 0;
        try {
            var url = "https://fixtures.invalid/completion.zip";
            var release = new Release ("v2", "", "", new Models.Assets.Asset ("runner.zip", url), "", 0, "v2", "v2");
            var runner = static_runner (root, release, new FixtureSteamLauncher (root));
            cache_archive (Globals.CACHE_PATH, runner, release);
            var directory = Path.build_filename (root, "runner");
            assert (ProtonPlus.Utils.Filesystem.create_directory (directory));
            var metadata = new ProtonPlus.Utils.Metadata ();
            metadata.tag = "v1";
            if (fail_cleanup) {
                metadata.provider_id = runner.provider_id;
                metadata.tool_id = runner.id;
                metadata.launcher_id = runner.group.launcher.tool_target_id;
                metadata.variant_id = "default";
                metadata.release_id = "v1";
                metadata.install_mode = "latest";
                runner.group.tools = new Gee.LinkedList<Tool> ();
                runner.group.tools.add (runner);
                create_file (Path.build_filename (directory, "compatibilitytool.vdf"),
                    "\"compatibilitytools\" { \"compat_tools\" { \"fixture_old\" { \"display_name\" \"Fixture Old\" } } }");
            }
            assert (metadata.save (directory));
            create_file (Path.build_filename (directory, "old-marker"), "old");
            create_file (Path.build_filename (directory, "user_settings.py"), "user settings");
            InstallJob job = fail_migration
                ? new SettingsCollisionJob (release, runner, directory)
                : new InstallJob (release, runner, InstallJob.Mode.LATEST, directory);
            if (fail_cleanup)
                job = new BackupCleanupFailureJob (release, runner, directory);
            var completions = 0;
            handler = manager.download_finished.connect ((finished, success) => {
                assert (finished == job);
                completions++;
                assert (success == !fail_migration);
                assert (job.is_finished && job.install_success == success);
                assert (!manager.active_downloads.contains (job));
                assert (ProtonPlus.Utils.Filesystem.get_file_content (
                    Path.build_filename (directory, "user_settings.py")) == "user settings");
                assert (ProtonPlus.Utils.Metadata.load (directory).tag == (success ? "v2" : "v1"));
                if (!fail_cleanup)
                    assert_no_replacement_backup (job.install_location);
                assert (FileUtils.test (Path.build_filename (directory, "old-marker"), FileTest.EXISTS) == fail_migration);
            });
            if (fail_migration)
                Test.expect_message (null, LogLevelFlags.LEVEL_WARNING, "*Failed to copy*");
            var loop = new MainLoop ();
            ReturnCode result = ReturnCode.INVALID_DATA;
            job.update.begin ((obj, response) => {
                result = job.update.end (response);
                loop.quit ();
            });
            loop.run ();
            if (fail_migration)
                Test.assert_expected_messages ();
            assert (result == (fail_migration ? ReturnCode.FILESYSTEM_ERROR : ReturnCode.RUNNER_UPDATED));
            assert (completions == 1);
            assert (recorder.receipts.size == (fail_migration ? 0 : 1));
            if (fail_cleanup) {
                var failed_cleanup = (BackupCleanupFailureJob) job;
                assert (failed_cleanup.cleanup_attempts == 1);
                assert (job.cleanup_warning != null && job.cleanup_warning.contains (failed_cleanup.leftover_path));
                assert (FileUtils.test (Path.build_filename (failed_cleanup.leftover_path, "old-marker"), FileTest.IS_REGULAR));
                assert (recorder.receipts[0].kind == SteamChangeKind.COMPATIBILITY_TOOL_UPDATED_OR_REPLACED);
                assert (recorder.receipts[0].resource_key == directory);
                assert (ProtonPlus.Utils.Metadata.load (failed_cleanup.leftover_path).release_id == "v1");
                // An intact receipt and manifest must not make an old backup discoverable.
                var discovery = new SteamCompatibilityToolDiscovery (
                    Launcher.InstallationTypes.SYSTEM, false, Path.build_filename (root, "missing-system"));
                discovery.discover_launcher_roots (root);
                foreach (var tool in discovery.get_snapshot ())
                    assert (tool.internal_title != "fixture_old");
                // With the live slot absent, the leftover alone cannot schedule an update.
                assert (FileUtils.rename (directory, Path.build_filename (root, "cache", "fixture-live")) == 0);
                runner.group.refresh_installed_state ();
                assert (runner.group.installed_tool_inventory.get_installation_for_path (failed_cleanup.leftover_path) == null);
                assert (InstallationService.instance.get_update_candidates (runner.group).is_empty);
            }
            if (fail_migration) {
                var failure = manager.recent_failures.first ();
                assert (failure.is_update && failure.step == InstallJob.Step.FINALIZING);
                assert (!failure.retry_supported);
            }
        } finally {
            if (handler != 0)
                manager.disconnect (handler);
            InstallationService.reset_lifecycle_configuration_for_tests ();
            Globals.CACHE_PATH = previous_cache;
            assert (delete_directory (root));
        }
    }

    private void test_migrates_settings_prefix_and_cleans_backup () {
        var root = create_temp_directory ();
        var runner_directory = Path.build_filename (root, "runner");
        var backup_directory = Path.build_filename (root, "backup");
        var runner_prefix = Path.build_filename (runner_directory, "files", "share", "default_pfx");
        var backup_prefix = Path.build_filename (backup_directory, "files", "share", "default_pfx");
        assert (ProtonPlus.Utils.Filesystem.create_directory (runner_prefix));
        assert (ProtonPlus.Utils.Filesystem.create_directory (backup_prefix));
        create_file (Path.build_filename (runner_directory, "marker.txt"), "new runner\n");
        create_file (Path.build_filename (runner_prefix, "prefix.txt"), "new prefix\n");
        create_file (Path.build_filename (backup_directory, "marker.txt"), "old runner\n");
        create_file (Path.build_filename (backup_directory, "user_settings.py"), "old settings\n");
        create_file (Path.build_filename (backup_prefix, "prefix.txt"), "old prefix\n");

        assert (finalize_replacement (runner_directory, backup_directory, true) == ReturnCode.RUNNER_UPDATED);
        assert (ProtonPlus.Utils.Filesystem.get_file_content (Path.build_filename (runner_directory, "marker.txt")) == "new runner\n");
        assert (ProtonPlus.Utils.Filesystem.get_file_content (Path.build_filename (runner_directory, "user_settings.py")) == "old settings\n");
        assert (ProtonPlus.Utils.Filesystem.get_file_content (Path.build_filename (runner_prefix, "prefix.txt")) == "old prefix\n");
        assert (!FileUtils.test (backup_directory, FileTest.EXISTS));
        assert (!FileUtils.test ("%s.failed".printf (backup_directory), FileTest.EXISTS));
        assert (delete_directory (root));
    }

    private void test_settings_collision_replaces_archive_copy () {
        var root = create_temp_directory ();
        var runner_directory = Path.build_filename (root, "runner");
        var backup_directory = Path.build_filename (root, "backup");
        assert (ProtonPlus.Utils.Filesystem.create_directory (runner_directory));
        assert (ProtonPlus.Utils.Filesystem.create_directory (backup_directory));
        create_file (Path.build_filename (runner_directory, "marker.txt"), "new runner\n");
        create_file (Path.build_filename (runner_directory, "user_settings.py"), "archive settings\n");
        create_file (Path.build_filename (backup_directory, "marker.txt"), "old runner\n");
        create_file (Path.build_filename (backup_directory, "user_settings.py"), "user settings\n");

        assert (finalize_replacement (runner_directory, backup_directory, false) == ReturnCode.RUNNER_UPDATED);
        assert (ProtonPlus.Utils.Filesystem.get_file_content (Path.build_filename (runner_directory, "marker.txt")) == "new runner\n");
        assert (ProtonPlus.Utils.Filesystem.get_file_content (Path.build_filename (runner_directory, "user_settings.py")) == "user settings\n");
        assert (!FileUtils.test (backup_directory, FileTest.EXISTS));
        assert (!FileUtils.test ("%s.failed".printf (backup_directory), FileTest.EXISTS));
        assert (delete_directory (root));
    }

    private void test_settings_copy_failure_rolls_back_runner () {
        var root = create_temp_directory ();
        var runner_directory = Path.build_filename (root, "runner");
        var backup_directory = Path.build_filename (root, "backup");
        assert (ProtonPlus.Utils.Filesystem.create_directory (runner_directory));
        assert (ProtonPlus.Utils.Filesystem.create_directory (backup_directory));
        create_file (Path.build_filename (runner_directory, "marker.txt"), "new runner\n");
        assert (ProtonPlus.Utils.Filesystem.create_directory (
            Path.build_filename (runner_directory, "user_settings.py")
        ));
        create_file (Path.build_filename (backup_directory, "marker.txt"), "old runner\n");
        create_file (Path.build_filename (backup_directory, "user_settings.py"), "user settings\n");

        Test.expect_message (null, LogLevelFlags.LEVEL_WARNING, "*Failed to copy*");
        assert (finalize_replacement (runner_directory, backup_directory, false) == ReturnCode.FILESYSTEM_ERROR);
        Test.assert_expected_messages ();
        assert (ProtonPlus.Utils.Filesystem.get_file_content (Path.build_filename (runner_directory, "marker.txt")) == "old runner\n");
        assert (ProtonPlus.Utils.Filesystem.get_file_content (Path.build_filename (runner_directory, "user_settings.py")) == "user settings\n");
        assert (!FileUtils.test (backup_directory, FileTest.EXISTS));
        assert (!FileUtils.test ("%s.failed".printf (backup_directory), FileTest.EXISTS));
        assert (delete_directory (root));
    }

    private void test_migrates_settings_symlink () {
        var root = create_temp_directory ();
        var runner_directory = Path.build_filename (root, "runner");
        var backup_directory = Path.build_filename (root, "backup");
        var settings_target = Path.build_filename (root, "shared-settings.py");
        assert (ProtonPlus.Utils.Filesystem.create_directory (runner_directory));
        assert (ProtonPlus.Utils.Filesystem.create_directory (backup_directory));
        create_file (settings_target, "shared settings\n");

        var backup_settings = Path.build_filename (backup_directory, "user_settings.py");
        assert (Posix.symlink (settings_target, backup_settings) == 0);

        assert (finalize_replacement (runner_directory, backup_directory, false) == ReturnCode.RUNNER_UPDATED);
        var runner_settings = Path.build_filename (runner_directory, "user_settings.py");
        assert (FileUtils.test (runner_settings, FileTest.IS_SYMLINK));
        assert (ProtonPlus.Utils.Filesystem.get_file_content (runner_settings) == "shared settings\n");
        assert (!FileUtils.test (backup_directory, FileTest.EXISTS));
        assert (delete_directory (root));
    }

    private void assert_symlink_target (string path, string target) {
        assert (FileUtils.test (path, FileTest.IS_SYMLINK));
        try {
            assert (FileUtils.read_link (path) == target);
        } catch (FileError e) {
            assert_not_reached ();
        }
    }

    private void test_migrates_dangling_settings_symlink () {
        var root = create_temp_directory ();
        var runner = Path.build_filename (root, "runner");
        var backup = Path.build_filename (root, "backup");
        assert (ProtonPlus.Utils.Filesystem.create_directory (runner));
        assert (ProtonPlus.Utils.Filesystem.create_directory (backup));
        var target = "../missing-settings.py";
        assert (Posix.symlink (target, Path.build_filename (backup, "user_settings.py")) == 0);

        assert (finalize_replacement (runner, backup, false) == ReturnCode.RUNNER_UPDATED);
        assert_symlink_target (Path.build_filename (runner, "user_settings.py"), target);
        assert (!FileUtils.test (backup, FileTest.EXISTS));
        assert (delete_directory (root));
    }

    private void test_migrates_prefix_symlinks () {
        foreach (var dangling in new bool[] { false, true }) {
            // Replace both archive directories and live/dangling archive links.
            for (var destination_kind = 0; destination_kind < 3; destination_kind++) {
                var root = create_temp_directory ();
                var runner = Path.build_filename (root, "runner");
                var backup = Path.build_filename (root, "backup");
                var prefix = Path.build_filename (runner, "files", "share", "default_pfx");
                var backup_prefix = Path.build_filename (backup, "files", "share", "default_pfx");
                var external = Path.build_filename (root, "shared-prefix");
                assert (ProtonPlus.Utils.Filesystem.create_directory (Path.get_dirname (prefix)));
                assert (ProtonPlus.Utils.Filesystem.create_directory (Path.get_dirname (backup_prefix)));
                assert (ProtonPlus.Utils.Filesystem.create_directory (external));
                create_file (Path.build_filename (external, "marker"), "shared prefix\n");
                var target = dangling ? "../../../missing-prefix" : "../../../shared-prefix";
                assert (Posix.symlink (target, backup_prefix) == 0);
                if (destination_kind == 0)
                    assert (ProtonPlus.Utils.Filesystem.create_directory (prefix));
                else
                    assert (Posix.symlink (destination_kind == 1 ? external : "missing-archive-prefix", prefix) == 0);

                assert (finalize_replacement (runner, backup, true) == ReturnCode.RUNNER_UPDATED);
                assert_symlink_target (prefix, target);
                assert (ProtonPlus.Utils.Filesystem.get_file_content (Path.build_filename (external, "marker")) == "shared prefix\n");
                assert (!FileUtils.test (backup, FileTest.EXISTS));
                assert (delete_directory (root));
            }
        }
    }

    private void test_settings_symlink_replaces_archive_copy () {
        var root = create_temp_directory ();
        var runner_directory = Path.build_filename (root, "runner");
        var backup_directory = Path.build_filename (root, "backup");
        var settings_target = Path.build_filename (root, "shared-settings.py");
        assert (ProtonPlus.Utils.Filesystem.create_directory (runner_directory));
        assert (ProtonPlus.Utils.Filesystem.create_directory (backup_directory));
        create_file (Path.build_filename (runner_directory, "marker.txt"), "new runner\n");
        create_file (Path.build_filename (runner_directory, "user_settings.py"), "new settings\n");
        create_file (Path.build_filename (backup_directory, "marker.txt"), "old runner\n");
        create_file (settings_target, "old settings\n");

        var backup_settings = Path.build_filename (backup_directory, "user_settings.py");
        assert (Posix.symlink (settings_target, backup_settings) == 0);

        assert (finalize_replacement (runner_directory, backup_directory, false) == ReturnCode.RUNNER_UPDATED);
        assert (ProtonPlus.Utils.Filesystem.get_file_content (Path.build_filename (runner_directory, "marker.txt")) == "new runner\n");
        assert_symlink_target (Path.build_filename (runner_directory, "user_settings.py"), settings_target);
        assert (ProtonPlus.Utils.Filesystem.get_file_content (settings_target) == "old settings\n");
        assert (!FileUtils.test (backup_directory, FileTest.EXISTS));
        assert (!FileUtils.test ("%s.failed".printf (backup_directory), FileTest.EXISTS));
        assert (delete_directory (root));
    }

    private void test_latest_lookup_failures_are_propagated () {
        ReturnCode[] failures = {
            ReturnCode.REQUEST_FAILED,
            ReturnCode.CONNECTION_ISSUE,
            ReturnCode.CONNECTION_REFUSED,
            ReturnCode.CONNECTION_UNKNOWN,
            ReturnCode.API_LIMIT_REACHED,
            ReturnCode.INVALID_ACCESS_TOKEN,
            ReturnCode.TLS_HANDSHAKE_ERROR
        };

        foreach (var failure in failures) {
            var root = create_temp_directory ();
            var runner = failing_runner (root, failure);
            var directory = Path.build_filename (root, "Fixture Runner Latest");
            assert (ProtonPlus.Utils.Filesystem.create_directory (directory));
            var metadata = new ProtonPlus.Utils.Metadata ();
            metadata.tag = "installed-release";
            assert (metadata.save (directory));

            assert (update_specific_runner (runner) == failure);
            assert (delete_directory (root));
        }
    }

    private void test_failed_lookup_can_retry_exact_update () {
        var root = create_temp_directory ();
        var previous_cache = Globals.CACHE_PATH;
        Globals.CACHE_PATH = Path.build_filename (root, "cache");
        try {
            var launcher = new FixtureSteamLauncher (root);
            var group = new Group ("Proton", "", "/compatibilitytools.d", launcher, "proton");
            group.tools = new Gee.LinkedList<Tool> ();
            var definition = new ProviderRegistry ().get_by_id ("proton-ge");
            assert (definition != null);
            var source = new FailingReleaseSource (ReturnCode.CONNECTION_ISSUE);
            var runner = new ProviderTool.with_catalog ((!) definition, source, group,
                InstallLayout.template ("default", "$release_name"));
            group.tools.add (runner);
            var directory = Path.build_filename (root, "compatibilitytools.d", "Proton-GE Latest");
            assert (ProtonPlus.Utils.Filesystem.create_directory (directory));
            var metadata = new ProtonPlus.Utils.Metadata ();
            metadata.tag = "v1";
            assert (metadata.save (directory));
            var job = new InstallJob (new Release ("v1", "", "", new Models.Assets.Asset ("", ""), ""),
                runner, InstallJob.Mode.LATEST, directory);
            var service = InstallationService.instance;
            var manager = ProtonPlus.Utils.DownloadManager.instance;
            var loop = new MainLoop ();
            var code = ReturnCode.INVALID_DATA;
            job.update.begin ((obj, result) => {
                code = job.update.end (result);
                loop.quit ();
            });
            loop.run ();
            assert (code == ReturnCode.CONNECTION_ISSUE && manager.active_downloads.is_empty);
            var failure = manager.recent_failures.first ();
            assert (failure.is_update && failure.step == InstallJob.Step.CHECKING_RELEASE && failure.retry_supported);

            var url = "https://fixtures.invalid/download-retry-update.zip";
            var release = new Release ("v2", "", "", new Models.Assets.Asset ("runner.zip", url), "", 0, "v2", "v2");
            release.variants.add (new Models.Variant ("standard", "default", "", true, url, null, release.asset));
            cache_archive (Globals.CACHE_PATH, runner, release);
            source.recovered_release = release;
            service.retry_download.begin (failure, (obj, result) => {
                assert (service.retry_download.end (result));
                loop.quit ();
            });
            loop.run ();
            assert (!manager.recent_failures.contains (failure));
            assert (ProtonPlus.Utils.Metadata.load (directory).tag == "v2");
        } finally {
            InstallationService.reset_lifecycle_configuration_for_tests ();
            Globals.CACHE_PATH = previous_cache;
            assert (delete_directory (root));
        }
    }

    private void test_renamed_latest_update () {
        foreach (var legacy in new bool[] { false, true }) {
            foreach (var alternate in new bool[] { false, true }) {
                var root = create_temp_directory ();
                var previous_cache = Globals.CACHE_PATH;
                Globals.CACHE_PATH = Path.build_filename (root, "cache");
                try {
                    var launcher = new FixtureSteamLauncher (root);
                    var group = new Group ("Proton", "", "/compatibilitytools.d", launcher, "proton");
                    group.tools = new Gee.LinkedList<Tool> ();
                    var definition = new ProviderRegistry ().get_by_id ("proton-cachyos-wineland");
                    assert (definition != null);
                    var default_url = "https://fixtures.invalid/renamed-default.zip";
                    var alternate_url = "https://fixtures.invalid/renamed-wow64.zip";
                    var release = new Release ("v2", "", "", new Models.Assets.Asset ("runner.zip", default_url),
                        "", 0, "release-v2", "v2");
                    release.variants.add (new Models.Variant ("x86-64", "x86_64", "", true, default_url));
                    release.variants.add (new Models.Variant ("x86-64-wow64", "x86_64_wow64", "", false, alternate_url));
                    var source = new StaticReleaseSource (release);
                    var runner = new ProviderTool.with_catalog ((!) definition, source, group,
                        InstallLayout.template ("default", "$release_name"));
                    group.tools.add (runner);
                    var variant = release.variants[alternate ? 1 : 0];
                    var directory = Path.build_filename (root, "compatibilitytools.d",
                        runner.get_directory_name ("Proton-CachyOS Wineland Latest", variant));
                    assert (ProtonPlus.Utils.Filesystem.create_directory (directory));
                    create_file (Path.build_filename (directory, "compatibilitytool.vdf"),
                        "\"compat_tools\" { \"historical-steam-key\" { \"display_name\" \"Old display\" } }");
                    create_file (Path.build_filename (directory, "user_settings.py"), "keep settings");
                    var metadata = new ProtonPlus.Utils.Metadata ();
                    metadata.runner_endpoint = runner.endpoint;
                    metadata.runner_title = "Proton-CachyOS Wineland";
                    metadata.tag = "v1";
                    if (!legacy) {
                        metadata.provider_id = runner.provider_id;
                        metadata.tool_id = runner.id;
                        metadata.launcher_id = launcher.tool_target_id;
                        metadata.variant_id = variant.id;
                    }
                    assert (metadata.save (directory));
                    cache_archive (Globals.CACHE_PATH, runner, release, "wrapped-manifest-runner.zip.base64",
                        variant.resolved_asset ().download_url);
                    var recorder = new RecordingSteamChange ();
                    InstallationService.instance.configure_steam_change_recorder (recorder);

                    assert (service_update_specific_runner (runner) == ReturnCode.RUNNER_UPDATED);
                    assert (recorder.receipts.size == 1);
                    assert (recorder.receipts[0].resource_key == Filename.canonicalize (directory, null));
                    var installed = ProtonPlus.Utils.VDF.CompatibilityToolLoader.from_path (directory);
                    assert (installed.internal_title == "historical-steam-key");
                    var display_title = alternate ? "Proton-Wineland Latest (x86_64_wow64)" : "Proton-Wineland Latest";
                    assert (installed.display_title == display_title);
                    assert (ProtonPlus.Utils.Filesystem.get_file_content (
                        Path.build_filename (directory, "user_settings.py")) == "keep settings");
                    metadata = ProtonPlus.Utils.Metadata.load (directory);
                    assert (metadata.install_mode == "latest");
                    assert (metadata.runner_title == runner.title);
                    assert (metadata.variant_id == variant.id);
                    assert (metadata.tag == "v2");
                    assert (!FileUtils.test (Path.build_filename (root, "compatibilitytools.d",
                        runner.get_directory_name ("Proton-Wineland Latest", variant)), FileTest.EXISTS));

                    // After metadata uses the new title, persisted mode and
                    // variant still bind both GUI and background operations.
                    assert (service_update_specific_runner (runner) == ReturnCode.NOTHING_TO_UPDATE);
                    var job = new InstallJob (release, runner, InstallJob.Mode.LATEST);
                    job.set_selected_variant (variant.name, null, variant.id);
                    assert (job.install_location == directory);
                    assert (job.state == InstallJob.State.UP_TO_DATE);
                    assert (job.get_usage_identifier () == "historical-steam-key");
                    var loop = new MainLoop ();
                    ReturnCode removed = ReturnCode.FILESYSTEM_ERROR;
                    job.remove.begin (false, (obj, response) => {
                        removed = job.remove.end (response);
                        loop.quit ();
                    });
                    loop.run ();
                    assert (removed == ReturnCode.RUNNER_REMOVED);
                    assert (!FileUtils.test (directory, FileTest.EXISTS));
                    assert_no_replacement_backup (directory);
                } finally {
                    InstallationService.instance.configure_steam_change_recorder (null);
                    Globals.CACHE_PATH = previous_cache;
                    assert (delete_directory (root));
                }
            }
        }
    }

    private void test_renamed_latest_backup () {
        var root = create_temp_directory ();
        var release = new Release ("v2", "", "", new Models.Assets.Asset (
            "runner.zip", "https://fixtures.invalid/backup.zip"), "", 0, "release-v2", "v2");
        release.variants.add (new Models.Variant ("standard", "default", "", true, release.asset.download_url));
        var runner = static_runner (root, release);
        var directory = Path.build_filename (root, "Previous Runner Latest");
        var backup = "%s Backup".printf (directory);
        assert (ProtonPlus.Utils.Filesystem.create_directory (backup));
        var metadata = new ProtonPlus.Utils.Metadata ();
        metadata.provider_id = runner.provider_id;
        metadata.tool_id = runner.id;
        metadata.launcher_id = runner.group.launcher.tool_target_id;
        metadata.runner_title = "Previous Runner";
        metadata.tag = "v2";
        assert (metadata.save (backup));
        runner.group.refresh_installed_state ();
        var job = new InstallJob (release, runner, InstallJob.Mode.LATEST);
        assert (job.install_location == directory);
        assert (job.state == InstallJob.State.UP_TO_DATE);
        assert (service_update_specific_runner (runner) == ReturnCode.NOTHING_TO_UPDATE);
        assert (FileUtils.test (directory, FileTest.IS_DIR));
        assert (!FileUtils.test (backup, FileTest.EXISTS));
        assert (!FileUtils.test (Path.build_filename (root, "Fixture Runner Latest"), FileTest.EXISTS));
        assert (delete_directory (root));
    }

    private void test_renamed_current_latest () {
        var root = create_temp_directory ();
        var release = new Release ("v2", "", "", new Models.Assets.Asset (
            "runner.zip", "https://fixtures.invalid/current.zip"), "", 0, "release-v2", "v2");
        release.variants.add (new Models.Variant ("standard", "default", "", true, release.asset.download_url));
        var runner = static_runner (root, release);
        var directory = Path.build_filename (root, "Previous Runner Latest");
        assert (ProtonPlus.Utils.Filesystem.create_directory (directory));
        var metadata = new ProtonPlus.Utils.Metadata ();
        metadata.provider_id = runner.provider_id;
        metadata.tool_id = runner.id;
        metadata.launcher_id = runner.group.launcher.tool_target_id;
        metadata.runner_title = "Previous Runner";
        assert (metadata.save (directory));
        create_file (Path.build_filename (directory, "version"), "123 v2\n");
        create_file (Path.build_filename (directory, "proton"), "CURRENT_PREFIX_VERSION=\"v2\"\n");
        assert (service_update_specific_runner (runner) == ReturnCode.NOTHING_TO_UPDATE);
        metadata = ProtonPlus.Utils.Metadata.load (directory);
        assert (metadata.install_mode == "latest");
        assert (metadata.variant_id == "standard");
        assert (metadata.runner_title == runner.title);
        runner.group.refresh_installed_state ();
        var job = new InstallJob (release, runner, InstallJob.Mode.LATEST);
        assert (job.install_location == directory);
        assert (job.state == InstallJob.State.UP_TO_DATE);
        assert (delete_directory (root));
    }

    private void test_latest_identity_controls_update_detection () {
        var current_root = create_temp_directory ();
        var current_release = new Release (
            "v2", "", "", new Models.Assets.Asset ("runner.zip", "https://example.test/v2.zip"),
            "", 0, "release-v2", "v2"
        );
        var current_runner = static_runner (current_root, current_release);
        var current_directory = Path.build_filename (current_root, "Fixture Runner Latest");
        assert (ProtonPlus.Utils.Filesystem.create_directory (current_directory));
        var current_metadata = new ProtonPlus.Utils.Metadata ();
        current_metadata.tag = "v2";
        current_metadata.release_id = "release-v2";
        assert (current_metadata.save (current_directory));
        var current_coordinator = new FixtureCoordinator ();

        assert (update_specific_runner_with_coordinator (current_runner, current_coordinator) == ReturnCode.NOTHING_TO_UPDATE);
        assert (current_coordinator.install_calls == 0);

        var stale_root = create_temp_directory ();
        var stale_runner = static_runner (stale_root, current_release);
        var stale_directory = Path.build_filename (stale_root, "Fixture Runner Latest");
        assert (ProtonPlus.Utils.Filesystem.create_directory (stale_directory));
        var stale_metadata = new ProtonPlus.Utils.Metadata ();
        stale_metadata.tag = "v1";
        stale_metadata.release_id = "release-v1";
        assert (stale_metadata.save (stale_directory));
        var stale_coordinator = new FixtureCoordinator ();

        assert (update_specific_runner_with_coordinator (stale_runner, stale_coordinator) == ReturnCode.FILESYSTEM_ERROR);
        assert (stale_coordinator.install_calls == 1);

        assert (delete_directory (current_root));
        assert (delete_directory (stale_root));
    }

    private void test_latest_actions_release_identity () {
        var root = create_temp_directory ();
        var release = new Release (
            "42", "", "", new Models.Assets.Asset ("runner.zip", "https://fixtures.invalid/actions.zip"),
            "", 0, "latest-run-id", "", Release.Kind.GITHUB_ACTION
        );
        var runner = static_runner (root, release);
        var directory = Path.build_filename (root, "Fixture Runner Latest");
        assert (ProtonPlus.Utils.Filesystem.create_directory (directory));
        var metadata = new ProtonPlus.Utils.Metadata ();
        metadata.tag = "42";
        var coordinator = new FixtureCoordinator ();

        foreach (var id in new string[] { "latest-run-id", "", "older-run-id" }) {
            if (id == "older-run-id") {
                create_file (Path.build_filename (directory, "version"), "123 42\n");
                create_file (Path.build_filename (directory, "proton"), "CURRENT_PREFIX_VERSION=\"42\"\n");
            }
            metadata.release_id = id;
            assert (metadata.save (directory));
            var result = update_specific_runner_with_coordinator (runner, coordinator);
            if (id == "older-run-id")
                assert (result == ReturnCode.FILESYSTEM_ERROR && coordinator.install_calls == 1);
            else
                assert (result == ReturnCode.NOTHING_TO_UPDATE && coordinator.install_calls == 0);
        }
        assert (delete_directory (root));
    }

    private void test_sarek_packaging_transition () {
        var root = create_temp_directory ();
        var definition = new ProviderRegistry ().get_by_id ("dxvk-sarek");
        var releases = new GitHubReleaseSource ().parse_response (definition,
            Utils.Filesystem.get_file_content ("fixtures/providers/github/sarek.json"), 1, 25).require_page ().releases;
        var launcher = new Launcher ("Fixture", Launcher.InstallationTypes.SYSTEM, "", { root });
        var group = new Group ("Fixture", "", "", launcher);
        var runner = new ProviderTool.with_catalog (definition, new StaticReleaseSource (releases[0]),
            group, definition.get_install_layout ("default"));
        var directory = Path.build_filename (root, "DXVK (Sarek) Latest");
        assert (ProtonPlus.Utils.Filesystem.create_directory (directory));
        var metadata = new ProtonPlus.Utils.Metadata ();
        metadata.tag = "v1.11.0";
        metadata.variant_id = "standard";
        assert (metadata.save (directory));
        create_file (Path.build_filename (directory, "sentinel"), "keep me");
        var coordinator = new FixtureCoordinator ();
        assert (update_specific_runner_with_coordinator (runner, coordinator, directory) == ReturnCode.FILESYSTEM_ERROR);
        assert (coordinator.install_calls == 1 && coordinator.selected_variant_id == "standard");
        assert (coordinator.selected_url == releases[0].asset.download_url);
        assert (Utils.Filesystem.get_file_content (Path.build_filename (directory, "sentinel")) == "keep me");

        // Standard is a separate legacy archive. A later unified release must
        // not silently replace that explicit selection during automatic update.
        metadata.variant_id = "non-async";
        assert (metadata.save (directory));
        coordinator = new FixtureCoordinator ();
        Test.expect_message (null, LogLevelFlags.LEVEL_WARNING, "*does not contain installed variant non-async*");
        assert (update_specific_runner_with_coordinator (runner, coordinator, directory) == ReturnCode.INVALID_DATA);
        Test.assert_expected_messages ();
        assert (coordinator.install_calls == 0);
        assert (Utils.Filesystem.get_file_content (Path.build_filename (directory, "sentinel")) == "keep me");
        assert (delete_directory (root));
    }

    private void test_latest_restores_installed_variant () {
        var root = create_temp_directory ();
        var release = new Release (
            "v2", "", "", new Models.Assets.Asset ("runner.zip", "https://example.test/default.zip"),
            "", 0, "release-v2", "v2"
        );
        release.variants.add (new ProtonPlus.Models.Variant (
            "default", "Default", "runner", true, "https://example.test/default.zip"
        ));
        release.variants.add (new ProtonPlus.Models.Variant (
            "alternate", "Alternate", "runner-alternate", false, "https://example.test/alternate.zip"
        ));
        var runner = static_runner (root, release);
        var directory = Path.build_filename (root, "Fixture Runner Latest-Alternate");
        assert (ProtonPlus.Utils.Filesystem.create_directory (directory));
        var metadata = new ProtonPlus.Utils.Metadata ();
        metadata.tag = "v1";
        metadata.release_id = "release-v1";
        metadata.variant_id = "alternate";
        assert (metadata.save (directory));

        var coordinator = new FixtureCoordinator ();

        assert (update_specific_runner_with_coordinator (runner, coordinator, directory) == ReturnCode.FILESYSTEM_ERROR);
        assert (coordinator.install_calls == 1);
        assert (coordinator.selected_url == "https://example.test/alternate.zip");
        assert (coordinator.selected_variant_id == "alternate");

        assert (delete_directory (root));
    }

    private void test_latest_incompatible_restored_variant_is_skipped () {
        var root = create_temp_directory ();
        var release = new Release (
            "v2", "", "", new Models.Assets.Asset ("runner.zip", "https://example.test/v3.zip"),
            "", 0, "release-v2", "v2"
        );
        release.variants.add (new ProtonPlus.Models.Variant (
            "v3", "Optimized", "", true, "https://example.test/v3.zip",
            VariantCompatibility.for_x86_64_level (X86_64Level.V3)
        ));
        var runner = static_runner (root, release);
        var directory = Path.build_filename (root, "Fixture Runner Latest-Optimized");
        assert (ProtonPlus.Utils.Filesystem.create_directory (directory));
        var metadata = new ProtonPlus.Utils.Metadata ();
        metadata.tag = "v1";
        metadata.variant_id = "v3";
        assert (metadata.save (directory));

        var previous_capabilities = Globals.CPU_CAPABILITIES;
        Globals.CPU_CAPABILITIES = new CpuCapabilities (CpuArchitecture.X86_64, X86_64Level.V2);
        var coordinator = new FixtureCoordinator ();
        assert (update_specific_runner_with_coordinator (runner, coordinator, directory) == ReturnCode.INCOMPATIBLE_VARIANT);
        assert (coordinator.install_calls == 0);
        assert (FileUtils.test (directory, FileTest.IS_DIR));
        Globals.CPU_CAPABILITIES = previous_capabilities;
        assert (delete_directory (root));
    }

    private void test_latest_legacy_variant_falls_back_to_compatible_release () {
        var root = create_temp_directory ();
        var release = new Release (
            "v2", "", "", new Models.Assets.Asset ("runner.zip", "https://example.test/v3.zip"),
            "", 0, "release-v2", "v2"
        );
        release.variants.add (new ProtonPlus.Models.Variant (
            "v3", "Optimized", "", true, "https://example.test/v3.zip",
            VariantCompatibility.for_x86_64_level (X86_64Level.V3)
        ));
        release.variants.add (new ProtonPlus.Models.Variant (
            "base", "Baseline", "", false, "https://example.test/base.zip",
            VariantCompatibility.for_x86_64_level (X86_64Level.BASELINE)
        ));
        var runner = static_runner (root, release);
        var directory = Path.build_filename (root, "Fixture Runner Latest");
        assert (ProtonPlus.Utils.Filesystem.create_directory (directory));
        var metadata = new ProtonPlus.Utils.Metadata ();
        metadata.tag = "v1";
        assert (metadata.save (directory));

        var previous_capabilities = Globals.CPU_CAPABILITIES;
        Globals.CPU_CAPABILITIES = new CpuCapabilities (CpuArchitecture.X86_64, X86_64Level.V2);
        var coordinator = new FixtureCoordinator ();
        assert (update_specific_runner_with_coordinator (runner, coordinator, directory) == ReturnCode.FILESYSTEM_ERROR);
        assert (coordinator.install_calls == 1);
        assert (coordinator.selected_variant_id == "base");
        assert (coordinator.selected_url == "https://example.test/base.zip");
        Globals.CPU_CAPABILITIES = previous_capabilities;
        assert (delete_directory (root));
    }

    private void test_latest_legacy_variant_without_compatible_release_is_untouched () {
        var root = create_temp_directory ();
        var release = new Release (
            "v2", "", "", new Models.Assets.Asset ("runner.zip", "https://example.test/v3.zip"),
            "", 0, "release-v2", "v2"
        );
        release.variants.add (new ProtonPlus.Models.Variant (
            "v3", "Optimized", "", true, "https://example.test/v3.zip",
            VariantCompatibility.for_x86_64_level (X86_64Level.V3)
        ));
        var runner = static_runner (root, release);
        var directory = Path.build_filename (root, "Fixture Runner Latest");
        assert (ProtonPlus.Utils.Filesystem.create_directory (directory));
        ProtonPlus.Utils.Filesystem.create_file (Path.build_filename (directory, "old-marker"), "old\n");
        var metadata = new ProtonPlus.Utils.Metadata ();
        metadata.tag = "v1";
        assert (metadata.save (directory));

        var previous_capabilities = Globals.CPU_CAPABILITIES;
        Globals.CPU_CAPABILITIES = new CpuCapabilities (CpuArchitecture.X86_64, X86_64Level.V2);
        var coordinator = new FixtureCoordinator ();
        assert (update_specific_runner_with_coordinator (runner, coordinator, directory) == ReturnCode.INCOMPATIBLE_VARIANT);
        assert (coordinator.install_calls == 0);
        assert (ProtonPlus.Utils.Filesystem.get_file_content (Path.build_filename (directory, "old-marker")) == "old\n");
        Globals.CPU_CAPABILITIES = previous_capabilities;
        assert (delete_directory (root));
    }

    private void test_stable_variant_id_survives_release_display_name_change () {
        var root = create_temp_directory ();
        var old_release = new Release (
            "v1", "", "", new Models.Assets.Asset ("runner.zip", "https://example.test/old.zip"),
            "", 0, "release-v1", "v1"
        );
        old_release.variants.add (new ProtonPlus.Models.Variant (
            "baseline", "Original name", "", true, "https://example.test/old.zip"
        ));
        var runner = static_runner (root, old_release);
        var job = new ProtonPlus.Services.InstallJob (old_release, runner, ProtonPlus.Services.InstallJob.Mode.LATEST);
        job.set_selected_variant ("Original name", old_release.asset, "baseline");

        var updated_release = new Release (
            "v2", "", "", new Models.Assets.Asset ("runner.zip", "https://example.test/new.zip"),
            "", 0, "release-v2", "v2"
        );
        updated_release.variants.add (new ProtonPlus.Models.Variant (
            "baseline", "Renamed build", "", true, "https://example.test/new.zip"
        ));
        updated_release.variants.add (new ProtonPlus.Models.Variant (
            "alternate", "Original name", "", false, "https://example.test/alternate.zip"
        ));
        job.set_release_for_update (updated_release);

        assert (job.selected_variant_id == "baseline");
        assert (job.selected_variant_name == "Renamed build");
        assert (job.selected_asset.download_url == "https://example.test/new.zip");
        assert (delete_directory (root));
    }

    private void test_bulk_update_shares_feed (bool cancel) {
        var root = create_temp_directory ();
        var previous_cache = Globals.CACHE_PATH;
        Globals.CACHE_PATH = Path.build_filename (root, "cache");
        var url = "https://fixtures.invalid/shared-feed.zip";
        var release = new Release ("v2", "", "", new Models.Assets.Asset ("runner.zip", url), "", 0, "v2", "v2");
        release.variants.add (new Models.Variant ("default", "Default", "", true, url));
        var source = new StaticReleaseSource (release);
        var definition = static_runner (root, release).definition;
        var launcher = new Launcher ("Fixture", Launcher.InstallationTypes.SYSTEM, "", { root }, "fixture");
        var group = new Group ("Fixture", "", "", launcher, "fixture");
        group.tools = new Gee.LinkedList<Tool> ();
        launcher.groups = { group };
        var runner = new ProviderTool.with_catalog (definition, source, group, InstallLayout.template ("default", "$release_name"));
        group.tools.add (runner);
        try {
            foreach (var name in new string[] { "First Latest Slot", "Second Latest Slot" }) {
                var path = Path.build_filename (root, name);
                assert (ProtonPlus.Utils.Filesystem.create_directory (path));
                var metadata = new ProtonPlus.Utils.Metadata ();
                metadata.provider_id = runner.provider_id;
                metadata.tool_id = runner.id;
                metadata.launcher_id = launcher.tool_target_id;
                metadata.variant_id = "default";
                metadata.tag = "v1";
                metadata.install_mode = "latest";
                assert (metadata.save (path));
            }
            cache_archive (Globals.CACHE_PATH, runner, release);
            var scope = new Gee.ArrayList<Launcher> ();
            scope.add (launcher);
            var service = InstallationService.instance;
            var loop = new MainLoop ();
            var attempts = 0;
            var token = new Cancellable ();
            var request = new ToolUpdateRequest (token, () => {
                if (++attempts == 2 && cancel)
                    token.cancel ();
            });
            service.update_batch.begin (scope, request, (obj, result) => {
                var batch = service.update_batch.end (result);
                assert (batch.outcomes.size == (cancel ? 1 : 2) && batch.canceled == cancel);
                foreach (var outcome in batch.outcomes) {
                    assert (outcome.updated);
                    assert (ProtonPlus.Utils.Metadata.load (outcome.path).tag == "v2");
                }
                assert (source.requests == 1);
                if (cancel) {
                    var updated_path = batch.outcomes[0].path;
                    foreach (var name in new string[] { "First Latest Slot", "Second Latest Slot" }) {
                        var path = Path.build_filename (root, name);
                        if (path != updated_path)
                            assert (ProtonPlus.Utils.Metadata.load (path).tag == "v1");
                    }
                }
                loop.quit ();
            });
            loop.run ();
        } finally {
            InstallationService.reset_lifecycle_configuration_for_tests ();
            Globals.CACHE_PATH = previous_cache;
            assert (delete_directory (root));
        }
    }

    private void test_bulk_updates_skip_incompatible_targets () {
        var root = create_temp_directory ();
        var cache = Path.build_filename (root, "cache");
        var tools = Path.build_filename (root, "tools");
        var previous_cache_path = Globals.CACHE_PATH;
        Globals.CACHE_PATH = cache;
        assert (ProtonPlus.Utils.Filesystem.create_directory (cache));
        assert (ProtonPlus.Utils.Filesystem.create_directory (tools));

        var launcher = new Launcher ("Fixture", Launcher.InstallationTypes.SYSTEM, "", { tools }, "fixture");
        var group = new Group ("Fixture", "", "", launcher, "fixture");
        group.tools = new Gee.LinkedList<Models.Tool> ();
        launcher.groups = { group };

        var compatible_url = "https://fixtures.invalid/compatible-runner.zip";
        var compatible_release = new Release (
            "v2", "", "", new Models.Assets.Asset ("runner.zip", compatible_url), "", 0, "compatible-v2", "v2"
        );
        compatible_release.variants.add (new ProtonPlus.Models.Variant (
            "base", "Baseline", "", true, compatible_url,
            VariantCompatibility.for_x86_64_level (X86_64Level.BASELINE)
        ));
        var incompatible_release = new Release (
            "v2", "", "", new Models.Assets.Asset ("runner.zip", "https://fixtures.invalid/incompatible-runner.zip"), "", 0, "incompatible-v2", "v2"
        );
        incompatible_release.variants.add (new ProtonPlus.Models.Variant (
            "v3", "Optimized", "", true, "https://fixtures.invalid/incompatible-runner.zip",
            VariantCompatibility.for_x86_64_level (X86_64Level.V3)
        ));

        var compatible_definition = new ProviderDefinition (new ProviderConfig () {
            category = Category.PROTON,
            source_type = SourceType.GITHUB,
            provider_id = "compatible-fixture",
            title = "Compatible Runner",
            description = "",
            endpoint = "https://example.test/releases",
            repository_url = "https://example.test/source",
            sort_priority = 1,
            variants = { new VariantDefinition ("base", "Baseline", "$release_name", true) },
            install_layouts = { InstallLayout.template ("default", "$release_name") }
        });
        var incompatible_definition = new ProviderDefinition (new ProviderConfig () {
            category = Category.PROTON,
            source_type = SourceType.GITHUB,
            provider_id = "incompatible-fixture",
            title = "Incompatible Runner",
            description = "",
            endpoint = "https://example.test/releases",
            repository_url = "https://example.test/source",
            sort_priority = 1,
            variants = { new VariantDefinition ("v3", "Optimized", "$release_name", true) },
            install_layouts = { InstallLayout.template ("default", "$release_name") }
        });
        var compatible_source = new StaticReleaseSource (compatible_release);
        var incompatible_source = new StaticReleaseSource (incompatible_release);
        var compatible_runner = new ProviderTool.with_catalog (
            compatible_definition, compatible_source, group, InstallLayout.template ("default", "$release_name")
        );
        var incompatible_runner = new ProviderTool.with_catalog (
            incompatible_definition, incompatible_source, group, InstallLayout.template ("default", "$release_name")
        );
        group.tools.add (incompatible_runner);
        group.tools.add (compatible_runner);

        var compatible_directory = Path.build_filename (tools, "Compatible Runner Latest");
        var incompatible_directory = Path.build_filename (tools, "Incompatible Runner Latest");
        assert (ProtonPlus.Utils.Filesystem.create_directory (compatible_directory));
        assert (ProtonPlus.Utils.Filesystem.create_directory (incompatible_directory));
        ProtonPlus.Utils.Filesystem.create_file (Path.build_filename (incompatible_directory, "old-marker"), "old\n");
        var compatible_metadata = new ProtonPlus.Utils.Metadata ();
        compatible_metadata.tag = "v1";
        compatible_metadata.provider_id = compatible_runner.provider_id;
        compatible_metadata.tool_id = compatible_runner.id;
        compatible_metadata.launcher_id = launcher.tool_target_id;
        assert (compatible_metadata.save (compatible_directory));
        var incompatible_metadata = new ProtonPlus.Utils.Metadata ();
        incompatible_metadata.tag = "v1";
        incompatible_metadata.variant_id = "v3";
        incompatible_metadata.provider_id = incompatible_runner.provider_id;
        incompatible_metadata.tool_id = incompatible_runner.id;
        incompatible_metadata.launcher_id = launcher.tool_target_id;
        assert (incompatible_metadata.save (incompatible_directory));

        cache_archive (cache, compatible_runner, compatible_release);

        var previous_capabilities = Globals.CPU_CAPABILITIES;
        Globals.CPU_CAPABILITIES = new CpuCapabilities (CpuArchitecture.X86_64, X86_64Level.V2);
        var launchers = new List<Launcher> ();
        launchers.append (launcher);
        var loop = new MainLoop ();
        ReturnCode result = ReturnCode.FILESYSTEM_ERROR;
        ProtonPlus.Services.InstallationService.instance.check_for_updates.begin (launchers, (obj, response) => {
            result = ProtonPlus.Services.InstallationService.instance.check_for_updates.end (response);
            loop.quit ();
        });
        loop.run ();

        assert (result == ReturnCode.RUNNERS_UPDATED);
        assert (incompatible_source.requests == 1);
        assert (compatible_source.requests == 1);
        assert (ProtonPlus.Utils.Filesystem.get_file_content (Path.build_filename (incompatible_directory, "old-marker")) == "old\n");
        assert (ProtonPlus.Utils.Filesystem.get_file_content (Path.build_filename (compatible_directory, "marker.txt")) == "new runner\n");
        Globals.CPU_CAPABILITIES = previous_capabilities;
        Globals.CACHE_PATH = previous_cache_path;
        assert (delete_directory (root));
    }

    private void test_background_update_records_steam_receipt () {
        var root = create_temp_directory ();
        var cache = Path.build_filename (root, "cache");
        var steam_root = Path.build_filename (root, "host-data", "Steam");
        var previous_cache = Globals.CACHE_PATH;
        var previous_capabilities = Globals.CPU_CAPABILITIES;
        Globals.CACHE_PATH = cache;
        Globals.CPU_CAPABILITIES = new CpuCapabilities (CpuArchitecture.X86_64, X86_64Level.V2);
        InstallationService.reset_lifecycle_configuration_for_tests ();
        InstallationService.instance.configure_compatibility_process_guard (
            new CompatibilityProcessGuard (new EmptyCompatibilityProcessQuery ())
        );

        try {
            assert (ProtonPlus.Utils.Filesystem.create_directory (cache));
            assert (ProtonPlus.Utils.Filesystem.create_directory (Path.build_filename (
                steam_root, "compatibilitytools.d"
            )));
            var steam = new FixtureSteamLauncher (steam_root);
            var faugus = new FaugusLauncher (
                Launcher.InstallationTypes.SYSTEM,
                root,
                Path.build_filename (root, "host-data"),
                Path.build_filename (root, "config"),
                Path.build_filename (root, "data"),
                Path.build_filename (root, "state")
            );
            assert (faugus.directory == steam_root);
            assert (steam.get_steam_restart_target ().id == faugus.get_steam_restart_target ().id);

            var steam_group = new Group ("Proton", "", "/compatibilitytools.d", steam, "proton");
            steam_group.tools = new Gee.LinkedList<Models.Tool> ();
            steam.groups = { steam_group };
            var faugus_group = new Group ("Proton", "", "/compatibilitytools.d", faugus, "proton");
            faugus_group.tools = new Gee.LinkedList<Models.Tool> ();
            faugus.groups = { faugus_group };

            var update_url = "https://fixtures.invalid/background-update.zip";
            var update_release = new Release (
                "v2", "", "", new Models.Assets.Asset ("runner.zip", update_url), "", 0,
                "background-v2", "v2"
            );
            update_release.variants.add (new Models.Variant ("base", "Baseline", "", true, update_url,
                VariantCompatibility.for_x86_64_level (X86_64Level.BASELINE)));
            var update_definition = new ProviderDefinition (new ProviderConfig () {
                category = Category.PROTON,
                source_type = SourceType.GITHUB,
                provider_id = "background-provider",
                title = "Background Runner",
                description = "",
                endpoint = "https://fixtures.invalid/releases",
                repository_url = "https://fixtures.invalid/source",
                sort_priority = 1,
                variants = { new VariantDefinition ("base", "Baseline", "$release_name", true,
                VariantCompatibility.for_x86_64_level (X86_64Level.BASELINE)) },
                install_layouts = { InstallLayout.template ("default", "$release_name") }
            });
            var update_source = new StaticReleaseSource (update_release);
            var update_runner = new ProviderTool.with_catalog (
                update_definition, update_source, steam_group,
                InstallLayout.template ("default", "$release_name")
            );
            steam_group.tools.add (update_runner);
            var duplicate_source = new StaticReleaseSource (update_release);
            var faugus_duplicate = new ProviderTool.with_catalog (
                update_definition, duplicate_source, faugus_group,
                InstallLayout.template ("default", "$release_name")
            );
            faugus_group.tools.add (faugus_duplicate);
            assert (update_runner.id == faugus_duplicate.id);
            seed_latest_installation (update_runner, "v1");
            cache_archive (cache, update_runner, update_release);

            var current_url = "https://fixtures.invalid/background-current.zip";
            var current_release = new Release (
                "v2", "", "", new Models.Assets.Asset ("runner.zip", current_url), "", 0,
                "background-current-v2", "v2"
            );
            current_release.variants.add (new Models.Variant ("base", "Baseline", "", true, current_url));
            var current_definition = new ProviderDefinition (new ProviderConfig () {
                category = Category.PROTON,
                source_type = SourceType.GITHUB,
                provider_id = "background-current",
                title = "Current Runner",
                description = "",
                endpoint = "https://fixtures.invalid/releases",
                repository_url = "https://fixtures.invalid/source",
                sort_priority = 1,
                variants = { new VariantDefinition ("base", "Baseline", "$release_name", true) },
                install_layouts = { InstallLayout.template ("default", "$release_name") }
            });
            var current_source = new StaticReleaseSource (current_release);
            var current_runner = new ProviderTool.with_catalog (
                current_definition, current_source, steam_group,
                InstallLayout.template ("default", "$release_name")
            );
            steam_group.tools.add (current_runner);
            seed_latest_installation (current_runner, "v2");

            var incompatible_url = "https://fixtures.invalid/background-incompatible.zip";
            var incompatible_release = new Release (
                "v2", "", "", new Models.Assets.Asset ("runner.zip", incompatible_url), "", 0,
                "background-incompatible-v2", "v2"
            );
            incompatible_release.variants.add (new Models.Variant ("v3", "Optimized", "", true,
                incompatible_url, VariantCompatibility.for_x86_64_level (X86_64Level.V3)));
            var incompatible_definition = new ProviderDefinition (new ProviderConfig () {
                category = Category.PROTON,
                source_type = SourceType.GITHUB,
                provider_id = "background-incompatible",
                title = "Incompatible Runner",
                description = "",
                endpoint = "https://fixtures.invalid/releases",
                repository_url = "https://fixtures.invalid/source",
                sort_priority = 1,
                variants = { new VariantDefinition ("v3", "Optimized", "$release_name", true,
                VariantCompatibility.for_x86_64_level (X86_64Level.V3)) },
                install_layouts = { InstallLayout.template ("default", "$release_name") }
            });
            var incompatible_source = new StaticReleaseSource (incompatible_release);
            var incompatible_runner = new ProviderTool.with_catalog (
                incompatible_definition, incompatible_source, steam_group,
                InstallLayout.template ("default", "$release_name")
            );
            steam_group.tools.add (incompatible_runner);
            seed_latest_installation (incompatible_runner, "v1");

            var recorder = new RecordingSteamChange ();
            InstallationService.instance.configure_steam_change_recorder (recorder);
            var launchers = new List<Launcher> ();
            launchers.append (steam);
            launchers.append (faugus);
            var loop = new MainLoop ();
            ReturnCode result = ReturnCode.FILESYSTEM_ERROR;
            var removal_checked = false;
            var manager = ProtonPlus.Utils.DownloadManager.instance;
            var removed_handler = manager.download_removed.connect ((job) => {
                // Finalization has finished, but the update still owns its reservation.
                assert_no_replacement_backup (job.install_location);
                job.remove.begin (false, (obj, response) => {
                    assert (job.remove.end (response) == ReturnCode.OPERATION_IN_PROGRESS);
                    removal_checked = true;
                });
            });
            InstallationService.instance.check_for_updates.begin (launchers, (obj, response) => {
                result = InstallationService.instance.check_for_updates.end (response);
                loop.quit ();
            });
            loop.run ();
            manager.disconnect (removed_handler);
            assert (removal_checked);

            assert (result == ReturnCode.RUNNERS_UPDATED);
            assert (recorder.receipts.size == 1);
            var receipt = recorder.receipts.get (0);
            assert (receipt.kind == SteamChangeKind.COMPATIBILITY_TOOL_UPDATED_OR_REPLACED);
            assert (receipt.target.id == steam.get_steam_restart_target ().id);
            var expected_path = Path.build_filename (steam_root, "compatibilitytools.d", "Background Runner Latest");
            assert (receipt.resource_key == Filename.canonicalize (expected_path, null));
            assert (duplicate_source.requests == 0);
            assert (current_source.requests == 1);
            assert (incompatible_source.requests == 1);

            InstallationService.instance.check_for_updates.begin (launchers, (obj, response) => {
                result = InstallationService.instance.check_for_updates.end (response);
                loop.quit ();
            });
            loop.run ();
            assert (result == ReturnCode.NOTHING_TO_UPDATE);
            assert (recorder.receipts.size == 1);
        } finally {
            InstallationService.reset_lifecycle_configuration_for_tests ();
            Globals.CPU_CAPABILITIES = previous_capabilities;
            Globals.CACHE_PATH = previous_cache;
            assert (delete_directory (root));
        }
    }

    private void test_bulk_update_uses_target_aware_process_policy () {
        var root = create_temp_directory ();
        var cache = Path.build_filename (root, "cache");
        var tools = Path.build_filename (root, "tools");
        var previous_cache = Globals.CACHE_PATH;
        var previous_capabilities = Globals.CPU_CAPABILITIES;
        Globals.CACHE_PATH = cache;
        Globals.CPU_CAPABILITIES = new CpuCapabilities (
            CpuArchitecture.X86_64, X86_64Level.BASELINE
        );
        InstallationService.reset_lifecycle_configuration_for_tests ();

        try {
            assert (ProtonPlus.Utils.Filesystem.create_directory (cache));
            var url = "https://fixtures.invalid/bulk-guard.zip";
            var release = new Release (
                "v2", "", "", new Models.Assets.Asset ("runner.zip", url), "", 0,
                "bulk-v2", "v2"
            );
            release.variants.add (new Models.Variant (
                "standard", "default", "", true, url
            ));
            assert (ProtonPlus.Utils.Filesystem.create_directory (tools));
            assert (ProtonPlus.Utils.Filesystem.create_directory (
                Path.build_filename (tools, "compatibilitytools.d")
            ));
            var launcher = new Launcher (
                "Fixture", Launcher.InstallationTypes.SYSTEM, "", { tools }
            );
            var group = new Group (
                "Proton", "", "/compatibilitytools.d", launcher, "proton"
            );
            group.tools = new Gee.LinkedList<Models.Tool> ();
            launcher.groups = { group };
            var definition = new ProviderDefinition (new ProviderConfig () {
                category = Category.PROTON,
                source_type = SourceType.GITHUB,
                provider_id = "fixture-bulk-guard",
                title = "Fixture Runner",
                description = "",
                endpoint = "https://example.test/releases",
                repository_url = "https://example.test/source",
                sort_priority = 1,
                variants = { new VariantDefinition ("standard", "default", "$release_name", true) },
                install_layouts = { InstallLayout.template ("default", "$release_name") }
            });
            var runner = new ProviderTool.with_catalog (
                definition, new StaticReleaseSource (release), group,
                InstallLayout.template ("default", "$release_name")
            );
            group.tools.add (runner);
            seed_latest_installation (runner, "v1");
            var location = Path.build_filename (
                runner.group.launcher.directory, "compatibilitytools.d",
                "%s Latest".printf (runner.title)
            );
            create_file (Path.build_filename (location, "old-marker"), "preserved\n");
            InstallationService.instance.configure_compatibility_process_guard (
                new CompatibilityProcessGuard (new TargetCompatibilityProcessQuery (location))
            );

            var result = service_update_specific_runner (runner);
            assert (result == ReturnCode.RUNNERS_IN_USE);
            assert (ProtonPlus.Utils.Filesystem.get_file_content (
                Path.build_filename (location, "old-marker")
            ) == "preserved\n");
        } finally {
            InstallationService.reset_lifecycle_configuration_for_tests ();
            Globals.CPU_CAPABILITIES = previous_capabilities;
            Globals.CACHE_PATH = previous_cache;
            assert (delete_directory (root));
        }
    }
}
