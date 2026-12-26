namespace AppTests.InstallerTransactionTest {
    using GLib;
    using ProtonPlus;
    using ProtonPlus.Models;
    using ProtonPlus.Models.Providers;
    using ProtonPlus.Providers.Sources;
    using ProtonPlus.Services;

    private class FixtureJob : ProtonPlus.Services.InstallJob {
        public int extraction_calls;
        public override async string? extract_archive (string workspace, string name, string extension, bool flat) {
            extraction_calls++;
            return yield base.extract_archive (workspace, name, extension, flat);
        }

        private string fixture_path;
        private bool cancel_download;
        private bool fail_promotion;
        public bool fail_download = false;
        public int download_calls { get; private set; default = 0; }

        public FixtureJob (
            Models.Tools.ProviderTool runner,
            string location,
            string fixture_path,
            bool cancel_download = false,
            bool fail_promotion = false,
            ProtonPlus.Services.InstallJob.Mode mode = ProtonPlus.Services.InstallJob.Mode.VERSIONED,
            int64 download_size = 0,
            string digest = "",
            string tag = "fixture-tag",
            string? release_id = null
        ) {
            base (new Release (
                tag == "fixture-tag" ? "Fixture Runner" : tag, "", "", new Models.Assets.Asset (
                    "runner.zip", "https://fixtures.invalid/%s".printf (Path.get_basename (fixture_path)),
                    download_size, digest
                ),
                "", null, fixture_release_id (tag, release_id), tag
            ), runner, mode, location);
            this.fixture_path = fixture_path;
            this.cancel_download = cancel_download;
            this.fail_promotion = fail_promotion;
            var variant = runner.definition.managed_steam_manifest ? runner.variants[0] : null;
            release.variants.add (new Models.Variant (
                variant?.id ?? "fixture-default", variant?.name ?? "Default", "", true,
                release.asset.download_url, variant?.compatibility, release.asset
            ));
        }

        public FixtureJob.for_release (Models.Tools.ProviderTool runner, Release release, string fixture_path,
            InstallJob.Mode mode = InstallJob.Mode.VERSIONED) {
            base (release, runner, mode);
            this.fixture_path = fixture_path;
        }

        private static string fixture_release_id (string tag, string? release_id) {
            // Vala 0.56.18 frees the fallback early when this expression is inlined in base().
            if (release_id != null)
                return release_id;
            return tag == "fixture-tag" ? "fixture-release-id" : "fixture-release-" + tag;
        }

        public override async bool download_archive (string url, string path, out string? error_message) {
            download_calls++;
            if (fail_download) {
                error_message = "Fixture connection interrupted";
                return false;
            }
            if (cancel_download) {
                ProtonPlus.Utils.Filesystem.create_file (path, "partial download");
                canceled = true;
                error_message = "Download canceled";
                return false;
            }
            var copied = yield ProtonPlus.Utils.Filesystem.copy_file (fixture_path, path);
            error_message = copied ? null : "Could not copy fixture";
            return copied;
        }

        public override async bool promote_staged_installation (string staged_install_path) {
            if (fail_promotion)
                return false;
            return yield base.promote_staged_installation (staged_install_path);
        }
    }

    private class RecordingLauncher : Launcher {
        public string registered_path { get; private set; default = ""; }
        public string removed_path { get; private set; default = ""; }

        public RecordingLauncher () {
            base ("Recording launcher", InstallationTypes.SYSTEM, "", {}, "recording");
        }

        public override void register_compatibility_tool_from_path (string tool_path) {
            registered_path = tool_path;
        }

        public override void unregister_compatibility_tool_by_path (string tool_path) {
            removed_path = tool_path;
        }
    }

    private class RestartTargetLauncher : Launcher {
        private SteamRestartTarget target;
        public RestartTargetLauncher (string root) {
            base ("Steam fixture", InstallationTypes.SYSTEM, "", { root }, "steam-fixture");
            target = SteamRestartTarget.for_native (root);
        }
        public override SteamRestartTarget? get_steam_restart_target () { return target; }
    }

    private class RecordingRestartChange : Object, SteamChangeRecorder {
        public SteamRestartRecordResult next_result = SteamRestartRecordResult.ADDED;
        public int calls = 0;
        public SteamChangeReceipt? last_receipt = null;
        public Gee.List<SteamChangeReceipt> receipts = new Gee.ArrayList<SteamChangeReceipt> ();
        public SteamRestartRecordResult record (SteamChangeReceipt receipt) {
            calls++;
            last_receipt = receipt;
            receipts.add (receipt);
            return next_result;
        }
    }

    private class SequentialProcessQuery : Object, CompatibilityProcessQueryBackend {
        private Gee.ArrayList<CompatibilityProcessInspectionResult> results =
            new Gee.ArrayList<CompatibilityProcessInspectionResult> ();
        public int calls { get; private set; default = 0; }

        public SequentialProcessQuery (
            CompatibilityProcessInspectionResult initial,
            CompatibilityProcessInspectionResult final_result
        ) {
            results.add (initial);
            results.add (final_result);
        }

        public async CompatibilityProcessInspectionResult inspect_processes () {
            var index = int.min (calls, results.size - 1);
            calls++;
            return results[index];
        }
    }

    private class EmptyCompatibilityProcessQuery : Object, CompatibilityProcessQueryBackend {
        public async CompatibilityProcessInspectionResult inspect_processes () {
            return CompatibilityProcessInspectionResult.clear ();
        }
    }

    private class FixtureLatestSource : Object, ReleaseSource {
        public Release release;
        public Release? preview;

        public async Models.Tools.ReleasePageResult fetch_page (
            ProviderDefinition definition, int requested_page, int limit, Cancellable? cancellable = null
        ) {
            var releases = new Gee.LinkedList<Release> ();
            var preview_page = preview != null && requested_page == 1;
            releases.add (preview_page ? preview : release);
            return Models.Tools.ReleasePageResult.success (new Models.Tools.ReleasePage (releases, requested_page + 1, preview_page));
        }
    }

    private string read_optiscaler_fixture (string path) throws Error {
        string contents;
        FileUtils.get_contents (path, out contents);
        return contents;
    }

    private void test_optiscaler_collisions_and_owned_removal () {
        string root = "";
        try {
            root = DirUtils.make_tmp ("protonplus-optiscaler-test-XXXXXX");
            var payload = Path.build_filename (root, "payload");
            var game = Path.build_filename (root, "game");
            assert (DirUtils.create_with_parents (Path.build_filename (payload, "D3D12_Optiscaler"), 0700) == 0);
            assert (DirUtils.create_with_parents (Path.build_filename (payload, "Licenses"), 0700) == 0);
            assert (DirUtils.create_with_parents (Path.build_filename (game, "Licenses"), 0700) == 0);
            foreach (var name in new string[] {
                "OptiScaler.dll", "OptiScaler.ini", "fakenvapi.ini", "D3D12_Optiscaler/D3D12Core.dll",
                "Licenses/DirectX_LICENSE.txt", "Licenses/FidelityFX_v1_LICENSE.md",
                "Licenses/FidelityFX_v2_LICENSE.md", "Licenses/XeSS_LICENSE.txt",
                "amd_fidelityfx_dx12.dll", "amd_fidelityfx_vk.dll", "amd_fidelityfx_framegeneration_dx12.dll",
                "amd_fidelityfx_framegeneration_vk.dll", "amd_fidelityfx_upscaler_dx12.dll",
                "amd_fidelityfx_upscaler_vk.dll", "dlssg_to_fsr3_amd_is_better.dll", "fakenvapi.dll",
                "libxell.dll", "libxess.dll", "libxess_dx11.dll", "libxess_fg.dll"
            })
                FileUtils.set_contents (Path.build_filename (payload, name), name);
            var receipt = new KeyFile ();
            receipt.set_integer ("install", "format", 1);
            receipt.set_string ("install", "directory", ".");
            receipt.set_string ("install", "dll", "dxgi");
            var receipt_path = Path.build_filename (game, ".protonplus-optiscaler");
            assert (GameOptiScaler.install_status (game) == OptiScalerInstallStatus.NOT_INSTALLED);
            var conflict = Path.build_filename (game, "DXGI.DLL");
            FileUtils.set_contents (conflict, "existing mod");
            try {
                GameOptiScaler.stage_install (receipt, receipt_path, game, payload, "dxgi");
                assert_not_reached ();
            } catch (Error error) {
                assert (error is IOError.EXISTS);
            }
            assert (!FileUtils.test (receipt_path, FileTest.EXISTS));
            assert (FileUtils.unlink (conflict) == 0);
            var user_file = Path.build_filename (game, "Licenses", "game-license.txt");
            FileUtils.set_contents (user_file, "keep");
            GameOptiScaler.stage_install (receipt, receipt_path, game, payload, "dxgi");
            assert (GameOptiScaler.install_status (game) == OptiScalerInstallStatus.RECOVERY_REQUIRED);
            GameOptiScaler.promote_install (receipt, receipt_path, game, "dxgi");
            assert (GameOptiScaler.install_status (game) == OptiScalerInstallStatus.MANAGE_EXISTING);
            receipt.set_string ("install", "phase", "installed");
            FileUtils.set_contents (receipt_path, receipt.to_data ());
            assert (GameOptiScaler.install_status (game) == OptiScalerInstallStatus.INSTALLED);
            var installed = Path.build_filename (game, "dxgi.dll");
            var ini = Path.build_filename (game, "OptiScaler.ini");
            assert (FileUtils.test (installed, FileTest.IS_REGULAR));
            FileUtils.set_contents (ini, "edited");
            GameOptiScaler.clean_install (receipt, receipt_path, game, "dxgi");
            assert (!FileUtils.test (installed, FileTest.EXISTS));
            assert (GameOptiScaler.install_status (game) == OptiScalerInstallStatus.RECOVERY_REQUIRED);
            assert (!FileUtils.test (Path.build_filename (game, "D3D12_Optiscaler"), FileTest.EXISTS));
            assert (FileUtils.test (ini, FileTest.IS_REGULAR));
            assert (FileUtils.test (user_file, FileTest.IS_REGULAR));

            assert (FileUtils.unlink (receipt_path) == 0);
            receipt = new KeyFile ();
            GameOptiScaler.stage_install (receipt, receipt_path, game, payload, "dxgi");
            // Another writer created this file after staging. Even matching
            // bytes do not make it ours if promotion never moved our copy.
            FileUtils.set_contents (installed, "OptiScaler.dll");
            try {
                GameOptiScaler.promote_install (receipt, receipt_path, game, "dxgi");
                assert_not_reached ();
            } catch (Error error) {
                assert (error is IOError.EXISTS);
            }
            GameOptiScaler.clean_install (receipt, receipt_path, game, "dxgi");
            assert (FileUtils.test (installed, FileTest.IS_REGULAR));
            assert (read_optiscaler_fixture (ini) == "edited");
            assert (FileUtils.test (user_file, FileTest.IS_REGULAR));
        } catch (Error error) {
            Test.message (error.message);
            assert_not_reached ();
        }
        assert (delete_directory (root));
    }

    private void test_optiscaler_release_check () {
        const string SHA = "sha256:0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef";
        const string URL = "https://github.com/optiscaler/OptiScaler/releases/download/v10.0.0/OptiScaler_v10.0.0.7z";
        var response = """{"draft":false,"prerelease":false,"tag_name":"v10.0.0","assets":[
            {"name":"OptiScaler_v10.0.0.7z","browser_download_url":"%s","size":1024,"digest":"%s"}]}""".printf (URL, SHA);
        try {
            var release = OptiScalerRelease.parse (response, "v0.9.5");
            assert (release != null && release.tag == "v10.0.0" && release.asset.digest == SHA);
            assert (OptiScalerRelease.parse (response, "v10") == null);
            assert (OptiScalerRelease.parse (response.replace ("\"prerelease\":false", "\"prerelease\":true"), "v0.9.5") == null);
            assert (!OptiScalerRelease.is_newer ("v10.0.0-pre1", "v0.9.5"));
            assert (OptiScalerRelease.is_newer ("v0.9.10", "v0.9.9"));
            foreach (var invalid in new string[] {
                response.replace (SHA, ""), response.replace (URL, "https://example.invalid/file"),
                response.replace ("\"tag_name\":\"v10.0.0\"", "\"tag_name\":\"broken\""), "{}"
            }) {
                try {
                    OptiScalerRelease.parse (invalid, "v0.9.5");
                    assert_not_reached ();
                } catch (IOError.INVALID_DATA error) {
                }
            }
        } catch (Error error) {
            GLib.error ("%s", error.message);
        }
    }

    private void test_optiscaler_update_and_recovery () {
        string root = "";
        try {
            root = DirUtils.make_tmp ("protonplus-optiscaler-update-XXXXXX");
            var nested = Path.build_filename (root, "nested");
            var game = Path.build_filename (root, "game");
            var receipt_path = Path.build_filename (game, ".protonplus-optiscaler");
            var ini = Path.build_filename (game, "OptiScaler.ini");
            var legacy_library = Path.build_filename (game, "libxess.dll");
            var new_library = Path.build_filename (game, "OptiScaler", "libxess.dll");
            var dll = Path.build_filename (game, "winmm.dll");
            assert (DirUtils.create (game, 0700) == 0);
            assert (DirUtils.create_with_parents (Path.build_filename (nested, "OptiScaler", "D3D12_OptiScaler"), 0700) == 0);
            assert (DirUtils.create_with_parents (Path.build_filename (nested, "Licenses"), 0700) == 0);
            foreach (var name in new string[] {
                "OptiScaler.dll", "OptiScaler.ini",
                "Licenses/DirectX_LICENSE.txt", "Licenses/FidelityFX_v1_LICENSE.md",
                "Licenses/FidelityFX_v2_LICENSE.md", "Licenses/XeSS_LICENSE.txt",
                "OptiScaler/D3D12_OptiScaler/D3D12Core.dll",
                "OptiScaler/amd_fidelityfx_framegeneration_dx12.dll", "OptiScaler/amd_fidelityfx_framegeneration_vk.dll",
                "OptiScaler/amd_fidelityfx_loader_dx12.dll", "OptiScaler/amd_fidelityfx_loader_vk.dll",
                "OptiScaler/amd_fidelityfx_upscaler_dx12.dll", "OptiScaler/amd_fidelityfx_upscaler_vk.dll",
                "OptiScaler/dlssg_to_fsr3_amd_is_better.dll",
                "OptiScaler/libxell.dll", "OptiScaler/libxess.dll", "OptiScaler/libxess_dx11.dll", "OptiScaler/libxess_fg.dll"
            })
                FileUtils.set_contents (Path.build_filename (nested, name), "new");
            var receipt = new KeyFile ();
            receipt.set_integer ("install", "format", 1);
            receipt.set_string ("install", "phase", "installed");
            receipt.set_string ("install", "release", "v0.9.5");
            receipt.set_string ("install", "directory", ".");
            receipt.set_string ("install", "dll", "winmm");
            receipt.set_string ("install", "after", "WINEDLLOVERRIDES=winmm=n,b %command%");
            receipt.set_string_list ("install", "created", {});
            foreach (var name in new string[] { "libxess.dll", "winmm.dll", "OptiScaler.ini" }) {
                FileUtils.set_contents (Path.build_filename (game, name), "old");
                receipt.set_string ("files", name, Checksum.compute_for_string (ChecksumType.SHA256, "old"));
            }
            FileUtils.set_contents (receipt_path, receipt.to_data ());
            FileUtils.set_contents (ini, "my settings");
            assert (DirUtils.create_with_parents (Path.get_dirname (new_library), 0700) == 0);
            GameOptiScaler.stage_update (receipt, receipt_path, game, nested, "winmm");
            assert (GameOptiScaler.install_status (game) == OptiScalerInstallStatus.UPDATE_RECOVERY_REQUIRED);
            FileUtils.set_contents (new_library, "foreign file");
            try {
                GameOptiScaler.promote_update (receipt, receipt_path, game, "winmm", "v10.0.0");
                assert_not_reached ();
            } catch (IOError.EXISTS error) {
            }
            receipt = new KeyFile ();
            receipt.load_from_file (receipt_path, KeyFileFlags.NONE);
            GameOptiScaler.recover_update_files (receipt, receipt_path, game, "winmm");
            assert (receipt.get_string ("install", "release") == "v0.9.5");
            assert (read_optiscaler_fixture (legacy_library) == "old");
            assert (read_optiscaler_fixture (dll) == "old");
            assert (read_optiscaler_fixture (new_library) == "foreign file");
            assert (read_optiscaler_fixture (ini) == "my settings");
            assert (FileUtils.unlink (new_library) == 0);
            assert (DirUtils.remove (Path.get_dirname (new_library)) == 0);
            assert (GameOptiScaler.install_status (game) == OptiScalerInstallStatus.INSTALLED);

            GameOptiScaler.stage_update (receipt, receipt_path, game, nested, "winmm");
            GameOptiScaler.promote_update (receipt, receipt_path, game, "winmm", "v10.0.0");
            assert (receipt.get_string ("install", "release") == "v10.0.0");
            assert (receipt.get_string ("install", "after") == "WINEDLLOVERRIDES=winmm=n,b %command%");
            assert (GameOptiScaler.install_status (game) == OptiScalerInstallStatus.INSTALLED);
            assert (!FileUtils.test (legacy_library, FileTest.EXISTS));
            assert (read_optiscaler_fixture (new_library) == "new");
            assert (read_optiscaler_fixture (dll) == "new");
            assert (read_optiscaler_fixture (ini) == "my settings");
            GameOptiScaler.clean_install (receipt, receipt_path, game, "winmm");
            assert (!FileUtils.test (Path.get_dirname (new_library), FileTest.EXISTS));
            assert (read_optiscaler_fixture (ini) == "my settings");
        } catch (Error error) {
            GLib.error ("%s", error.message);
        }
        assert (delete_directory (root));
    }

    public void register_tests () {
        Test.add_func ("/tool-storage/legacy-mixed-relocation", () => run_storage_test (StorageCase.LEGACY));
        Test.add_func ("/tool-storage/interrupted-rollback-and-commit", () => run_storage_test (StorageCase.INTERRUPTED));
        Test.add_func ("/tool-storage/missing-drive-and-owned-recovery", () => run_storage_test (StorageCase.RECOVERY));
        Test.add_func ("/tool-storage/reinstall-nightly-with-empty-catalog", () => run_storage_test (StorageCase.PREVIEW_RECOVERY));
        Test.add_func ("/tool-storage/cancel-move", () => run_storage_test (StorageCase.CANCEL_MOVE));
        Test.add_func ("/tool-storage/flatpak-access-before-copy", () => run_storage_test (StorageCase.FLATPAK_PREFLIGHT));
        Test.add_func ("/tool-storage/archive-install-and-independent-fallback", () => run_storage_test (StorageCase.ARCHIVE));
        Test.add_func ("/tool-storage/shared-migration-and-lifetime", () => run_storage_test (StorageCase.SHARED_MOVE));
        Test.add_func ("/tool-storage/shared-cachyos-migration", () => run_storage_test (StorageCase.SHARED_CACHYOS));
        Test.add_func ("/tool-storage/shared-dw-proton-migration", () => run_storage_test (StorageCase.SHARED_DW));
        Test.add_func ("/tool-storage/shared-dw-archive", () => run_storage_test (StorageCase.DW_ARCHIVE));
        Test.add_func ("/tool-storage/shared-prefix", () => run_storage_test (StorageCase.SHARED_PREFIX));
        Test.add_func ("/tool-storage/shared-replacement", () => run_storage_test (StorageCase.SHARED_REPLACEMENT));
        Test.add_func ("/tool-storage/shared-archive-transaction", () => run_storage_test (StorageCase.SHARED_ARCHIVE));
        Test.add_func ("/tool-storage/offline-reuse", () => run_storage_test (StorageCase.OFFLINE));
        Test.add_func ("/tool-storage/reuse-fallback", () => run_storage_test (StorageCase.FALLBACK));
        Test.add_func ("/tool-storage/shared-translation-libraries", () => run_storage_test (StorageCase.SHARED_LIBRARIES));
        Test.add_func ("/tool-storage/file-sha256", test_storage_digest);
        Test.add_func ("/tool-storage/reflink-and-copy-fallback", test_clone_payload);
        Test.add_func ("/tool-storage/cross-process-exclusion", test_storage_cross_process);
        Test.add_func ("/tool-storage/subprocess/lock", storage_lock_subprocess);
        Test.add_func ("/installer-transaction/optiscaler-release-check", test_optiscaler_release_check);
        Test.add_func ("/installer-transaction/optiscaler-update-and-recovery", test_optiscaler_update_and_recovery);
        Test.add_func ("/installer-transaction/optiscaler-executable-architecture", () => {
            try {
                var root = DirUtils.make_tmp ("protonplus-optiscaler-pe-XXXXXX");
                var file = Path.build_filename (root, "Game.exe");
                uint8[] header = new uint8[90];
                header[0] = 'M';
                header[1] = 'Z';
                header[60] = 64;
                header[64] = 'P';
                header[65] = 'E';
                header[68] = 0x64;
                header[69] = 0x86;
                header[86] = 0x02;
                header[88] = 0x0b;
                header[89] = 0x02;
                FileUtils.set_data (file, header);
                assert (GameOptiScaler.is_supported_executable (file));
                var win64 = Path.build_filename (root, "Game", "Binaries", "Win64");
                assert (DirUtils.create_with_parents (win64, 0700) == 0);
                var shipping = Path.build_filename (win64, "Game-Win64-Shipping.exe");
                FileUtils.set_data (shipping, header);
                assert (GameOptiScaler.unreal_shipping_executable (file) == shipping);
                assert (GameOptiScaler.suggest_game_executable (root) == shipping);

                var unity = Path.build_filename (root, "Unity");
                assert (DirUtils.create_with_parents (Path.build_filename (unity, "Player_Data"), 0700) == 0);
                var player = Path.build_filename (unity, "Player.exe");
                FileUtils.set_data (player, header);
                FileUtils.set_contents (Path.build_filename (unity, "UnityPlayer.dll"), "fixture");
                FileUtils.set_data (Path.build_filename (unity, "CrashHandler.exe"), header);
                assert (GameOptiScaler.suggest_game_executable (unity) == player);
                assert (DirUtils.create (Path.build_filename (unity, "Other_Data"), 0700) == 0);
                FileUtils.set_data (Path.build_filename (unity, "Other.exe"), header);
                assert (GameOptiScaler.suggest_game_executable (unity) == null);

                var link = Path.build_filename (root, "Linked.exe");
                assert (Posix.symlink (file, link) == 0);
                assert (!GameOptiScaler.is_supported_executable (link));
                header[68] = 0x4c;
                header[69] = 0x01;
                FileUtils.set_data (file, header);
                assert (!GameOptiScaler.is_supported_executable (file));
                FileUtils.set_contents (file, "#!/bin/sh\n");
                assert (!GameOptiScaler.is_supported_executable (file));
                assert (delete_directory (root));
            } catch (Error error) {
                Test.message (error.message);
                assert_not_reached ();
            }
        });
        Test.add_func ("/installer-transaction/optiscaler-collisions-and-owned-removal", test_optiscaler_collisions_and_owned_removal);
        Test.add_func ("/installer-transaction/stages-promotes-cleans-and-writes-metadata", test_stages_promotes_and_writes_metadata);
        Test.add_func ("/installer-transaction/canceled-download-cleans-private-workspace", test_canceled_download_cleans_workspace);
        Test.add_func ("/installer-transaction/download-failure-retained-and-retried", test_download_failure_retained_and_retried);
        Test.add_func ("/installer-transaction/failed-promotion-restores-previous-installation", test_failed_promotion_restores_previous_installation);
        Test.add_func ("/installer-transaction/duplicate-is-rejected-before-workflow", test_duplicate_is_rejected_before_workflow);
        Test.add_func ("/installer-transaction/standard-removal-finalizes-common-lifecycle", test_standard_removal_finalizes_common_lifecycle);
        Test.add_func ("/installer-transaction/standard-finalization-uses-launcher-capabilities", test_standard_finalization_uses_launcher_capabilities);
        Test.add_func ("/installer-transaction/operation-identity-prevents-duplicates", test_operation_identity_prevents_duplicates);
        Test.add_func ("/installer-transaction/cross-process-destination-reservation", test_cross_process_destination_reservation);
        Test.add_func ("/installer-transaction/subprocess/contend-for-destination", contend_for_destination_subprocess);
        Test.add_func ("/installer-transaction/nested-archive-requirement-extracts-nested-archive", test_nested_archive_requirement_extracts_nested_archive);
        Test.add_func ("/installer-transaction/nightly-flat-archives", test_nightly_flat_archives);
        Test.add_func ("/installer-transaction/invalid-download-is-not-cached", test_invalid_download_is_not_cached);
        Test.add_func ("/installer-transaction/extraction-failure-evicts-cached-archive", test_extraction_failure_evicts_cached_archive);
        Test.add_func ("/installer-transaction/competing-cache-publishers", test_competing_cache_publishers);
        Test.add_func ("/installer-transaction/archive-cache-byte-limit", test_archive_cache_byte_limit);
        Test.add_func ("/installer-transaction/stale-cache-eviction-preserves-repair", test_stale_cache_eviction);
        Test.add_func ("/installer-transaction/update-downloads-new-release-at-reused-url", test_update_at_reused_url);
        Test.add_func ("/installer-transaction/subprocess/publish-archive", publish_archive_subprocess);
        Test.add_func ("/installer-transaction/integrity-metadata-rejects-corrupt-cache", test_integrity_metadata_rejects_corrupt_cache);
        Test.add_func ("/installer-transaction/digest-mismatch-rejects-download", test_digest_mismatch_rejects_download);
        Test.add_func ("/installer-transaction/latest-rewrites-supported-compatibility-manifest-layouts", test_latest_rewrites_supported_compatibility_manifest_layouts);
        Test.add_func ("/installer-transaction/latest-variants-use-distinct-steam-keys", test_latest_variants_use_distinct_steam_keys);
        Test.add_func ("/installer-transaction/versioned-install-preserves-compatibility-manifest", test_versioned_install_preserves_compatibility_manifest);
        Test.add_func ("/installer-transaction/cachyos-preview-coexists-with-stable-latest", test_preview_coexists_with_stable_latest);
        Test.add_func ("/installer-transaction/rosemary-steam-registration", test_rosemary_steam_registration);
        Test.add_func ("/installer-transaction/rosemary-manifest-required", test_rosemary_manifest_required);
        Test.add_func ("/installer-transaction/latest-rejects-malformed-compatibility-manifest", test_latest_rejects_malformed_compatibility_manifest);
        Test.add_func ("/installer-transaction/all-built-in-providers-use-latest-workflow", test_all_built_in_providers_use_latest_workflow);
        Test.add_func ("/installer-transaction/aarch64-host-installs-x86-64-variant", test_aarch64_host_installs_x86_64_variant);
        Test.add_func ("/installer-transaction/aarch64-host-defaults-to-native-variant", test_aarch64_host_defaults_to_native_variant);
        Test.add_func ("/installer-transaction/armv8-host-rejects-armv8-1-variant", test_armv8_host_rejects_armv8_1_variant);
        Test.add_func ("/installer-transaction/current-provider-requirement-overrides-stale-release-cache", test_current_provider_requirement_overrides_stale_release_cache);
        Test.add_func ("/installer-transaction/x86-64-host-rejects-aarch64-variant", test_x86_64_host_rejects_aarch64_variant);
        Test.add_func ("/installer-transaction/incompatible-variant-stops-before-download", test_incompatible_variant_stops_before_download);
        Test.add_func ("/installer-transaction/incompatible-variant-stops-update-install", test_incompatible_variant_stops_update_install);
        Test.add_func ("/installer-transaction/records-completed-steam-workflow-and-persistence-failure", test_records_completed_steam_workflow_and_persistence_failure);
        Test.add_func ("/installer-transaction/final-active-check-preserves-original-and-cleans-staging", test_final_active_check_preserves_original_and_cleans_staging);
        Test.add_func ("/installer-transaction/final-unknown-check-preserves-original-and-cleans-staging", test_final_unknown_check_preserves_original_and_cleans_staging);
        Test.add_func ("/installer-transaction/final-removal-check-preserves-original", test_final_removal_check_preserves_original);
    }

    private enum StorageCase {
        LEGACY, INTERRUPTED, RECOVERY, PREVIEW_RECOVERY, FLATPAK_PREFLIGHT, CANCEL_MOVE, ARCHIVE,
        SHARED_MOVE, SHARED_CACHYOS, SHARED_DW, DW_ARCHIVE, SHARED_ARCHIVE, SHARED_REPLACEMENT, SHARED_PREFIX, SHARED_LIBRARIES, OFFLINE, FALLBACK
    }

    private async void exercise_storage (StorageCase test, string root) throws Error {
        switch (test) {
        case StorageCase.LEGACY:
            yield test_legacy_storage_move (root);
            break;
        case StorageCase.INTERRUPTED:
            yield test_storage_interruption (root);
            break;
        case StorageCase.RECOVERY:
            yield test_storage_recovery (root);
            break;
        case StorageCase.PREVIEW_RECOVERY:
            yield test_storage_preview_recovery (root);
            break;
        case StorageCase.CANCEL_MOVE:
            yield test_cancel_move (root);
            break;
        case StorageCase.FLATPAK_PREFLIGHT:
            yield test_storage_flatpak_preflight (root);
            break;
        case StorageCase.ARCHIVE:
            yield test_storage_archive (root);
            break;
        case StorageCase.SHARED_MOVE:
            yield test_shared_migration (root);
            break;
        case StorageCase.SHARED_CACHYOS:
            yield test_shared_migration (root, "proton-cachyos", "cachyos-11.0-20261204-slr");
            break;
        case StorageCase.SHARED_DW:
            yield test_shared_migration (root, "dw-proton", "dwproton-11.0-19");
            break;
        case StorageCase.DW_ARCHIVE:
            yield test_dw_archive (root);
            break;
        case StorageCase.SHARED_PREFIX:
            var compiler = new Subprocess (SubprocessFlags.NONE, "glib-compile-schemas", "--targetdir", root, "../data");
            assert (compiler.wait_check ());
            var schemas = new SettingsSchemaSource.from_directory (root, null, false);
            var previous = Globals.SETTINGS;
            Globals.SETTINGS = new Settings.full (schemas.lookup ("com.vysp3r.ProtonPlus.State", false), null, null);
            Globals.SETTINGS.delay ();
            assert (Globals.SETTINGS.set_boolean ("migrate-default-prefix", true));
            try {
                yield test_shared_replacement (root, true);
            } finally {
                Globals.SETTINGS = previous;
            }
            break;
        case StorageCase.SHARED_REPLACEMENT:
            yield test_shared_replacement (root);
            break;
        case StorageCase.SHARED_ARCHIVE:
            yield test_shared_archive (root);
            break;
        case StorageCase.OFFLINE:
            yield test_offline_reuse (root, "dw-proton", "dwproton-11.0-19", true);
            yield test_offline_reuse (root, "proton-cachyos", "cachyos-11.0-20261204-slr", false);
            yield test_offline_reuse (root, "proton-ge", SHARED_TAG, true);
            break;
        case StorageCase.FALLBACK:
            yield test_reuse_fallback (root);
            break;
        case StorageCase.SHARED_LIBRARIES:
            yield test_shared_libraries (root);
            break;
        }
    }

    private void run_storage_test (StorageCase test) {
        string root, cache, unused_tools, unused_location;
        prepare (out root, out cache, out unused_tools, out unused_location);
        var loop = new MainLoop ();
        exercise_storage.begin (test, root, (obj, result) => {
            try {
                exercise_storage.end (result);
            } catch (Error e) {
                Test.message ("%s", e.message);
                assert_not_reached ();
            }
            loop.quit ();
        });
        loop.run ();
        InstallationService.instance.reset_lifecycle_configuration ();
        assert (delete_directory (root));
    }

    private Models.Tools.ProviderTool storage_runner (string parent, string id, string? target_family = null,
        Launcher.InstallationTypes installation = Launcher.InstallationTypes.SYSTEM, string provider_id = "proton-ge",
        string category = "proton") throws Error {
        ToolStorageFiles.mkdir (parent);
        var launcher = new Launcher (id, installation, "", { parent }, id, null, null, target_family);
        var group = new Group (category, "", category == "proton" ? "/compatibilitytools.d" : "/" + category, launcher, category);
        var definition = new ProviderRegistry ().get_by_id (provider_id);
        var provider = ProviderCatalog.create_tool ((!) definition, group);
        assert (provider != null);
        group.tools = new Gee.LinkedList<Tool> ();
        group.tools.add ((!) provider);
        launcher.groups = { group };
        return (!) provider;
    }

    private class FixtureStorage : ToolStorage {
        public bool retain_operation;
        private ToolStorageLease? retained;

        public FixtureStorage (string root, owned ToolStorage.AccessCheck check) {
            base (Path.build_filename (root, "appdata"), (owned) check);
        }

        public override ToolStorageLease lock (bool exclusive, string name = "operations") throws Error {
            var lease = base.lock (exclusive, name);
            if (retain_operation && name == "operations")
                retained = lease;
            return lease;
        }
    }

    private FixtureStorage storage_fixture (string root) {
        return new FixtureStorage (root, (collection, executable) => {
            assert (FileUtils.test (executable, FileTest.IS_EXECUTABLE));
        });
    }

    private Gee.List<ToolCollection> bind_storage (ToolStorage storage, Models.Tools.ProviderTool[] tools) {
        var launchers = new Gee.ArrayList<Launcher> ();
        foreach (var tool in tools)
            launchers.add (tool.group.launcher);
        return ToolStorage.bind (launchers, storage);
    }

    private const string STORAGE_MANIFEST = """ "compatibilitytools" { "compat_tools" {
        "preserved-key" { "install_path" "." "display_name" "Fixture" }
    } } """;
    private const string SHARED_TAG = "GE-Proton11-18";

    private Gee.Map<string, string> shared_fixture (string runtime = "4183110", string tag = SHARED_TAG) {
        var files = new Gee.TreeMap<string, string> ();
        files.set ("version", "123 " + tag + "\n");
        files.set ("proton", "#!/bin/sh\nexit 0\n");
        files.set ("files/share/default_pfx/user.reg", "registry fixture");
        files.set ("files/share/default_pfx/system.reg", "registry fixture");
        files.set ("files/bin/wine", "wine fixture");
        files.set ("toolmanifest.vdf", "\"manifest\" { \"require_tool_appid\" \"" + runtime + "\" }");
        files.set ("compatibilitytool.vdf", STORAGE_MANIFEST);
        return files;
    }

    private void write_shared_fixture (Models.Tools.ProviderTool tool, string entry, string tag = SHARED_TAG) throws Error {
        foreach (var file in shared_fixture ("4183110", tag).entries) {
            var path = Path.build_filename (entry, file.key);
            ToolStorageFiles.mkdir (Path.get_dirname (path));
            FileUtils.set_contents (path, file.value);
        }
        assert (Posix.chmod (Path.build_filename (entry, "proton"), 0751) == 0);
        assert (Posix.symlink ("wine", Path.build_filename (entry, "files", "bin", "wine64")) == 0);
        var legacy = new Utils.Metadata () { runner_endpoint = tool.endpoint, runner_title = tool.title, tag = tag };
        assert (legacy.save (entry));
    }

    private string shared_fixture_target (string entry) {
        var reference = Path.build_filename (entry, ".protonplus-payload-reference");
        return FileUtils.test (reference, FileTest.IS_REGULAR) ? Utils.Filesystem.get_file_content (reference) : "";
    }

    private async void test_shared_migration (string root, string provider = "proton-ge", string tag = SHARED_TAG) throws Error {
        var storage = storage_fixture (root);
        var steam = storage_runner (Path.build_filename (root, "a"), "fixture-steam", Launchers.Steam.FAMILY_ID,
            Launcher.InstallationTypes.SYSTEM, provider);
        var lutris = storage_runner (Path.build_filename (root, "b"), "fixture-lutris", Launchers.Lutris.FAMILY_ID,
            Launcher.InstallationTypes.SYSTEM, provider);
        var modified = storage_runner (Path.build_filename (root, "c"), "fixture-modified", Launchers.Lutris.FAMILY_ID,
            Launcher.InstallationTypes.SYSTEM, provider);
        var collections = bind_storage (storage, { steam, lutris, modified });
        var steam_path = Path.build_filename (collections[0].root, tag);
        var lutris_path = Path.build_filename (collections[1].root, tag);
        var modified_path = Path.build_filename (collections[2].root, tag);
        write_shared_fixture (steam, steam_path, tag);
        write_shared_fixture (lutris, lutris_path, tag);
        write_shared_fixture (modified, modified_path, tag);
        FileUtils.set_contents (Path.build_filename (steam_path, "user_settings.py"), "user_settings = {}\n");
        foreach (var entry in new string[] { steam_path, lutris_path, modified_path }) {
            var module = Path.build_filename (entry, "protonfixes");
            ToolStorageFiles.mkdir (module);
            FileUtils.set_contents (Path.build_filename (module, "fixture.py"), "value = 1\n");
            // Exercise ordered hashing across more than one queue of mixed sizes.
            for (int i = 0; i < 40; i++) {
                var bytes = new uint8[i % 2 == 0 ? 65536 + i : 12];
                bytes[0] = (uint8) i;
                FileUtils.set_data (Path.build_filename (module, "part-%02d".printf (i)), bytes);
            }
        }
        var cache = Path.build_filename (steam_path, "protonfixes", "__pycache__");
        ToolStorageFiles.mkdir (cache);
        uint8[] bytecode_header = { 1, 2, '\r', '\n', 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 };
        FileUtils.set_data (Path.build_filename (cache, "fixture.cpython-313.pyc"), bytecode_header);
        FileUtils.set_contents (Path.build_filename (modified_path, "files", "bin", "wine"), "local edit");

        // A container can see the tool path without seeing its sibling pool.
        var hidden = yield storage.review (collections, "/var/protonplus-test-drive", true);
        assert (hidden.size == 3 && hidden[0].conflict == null && hidden[0].shared_destination (tag) == null);
        var drive = Path.build_filename (root, "first-drive");
        ToolStorageFiles.mkdir (drive);
        storage.set_preferred_folder (drive);
        var review = yield storage.review (collections, drive);
        assert (review.size == 3);
        var pair = new Gee.ArrayList<ToolStorageReview> ();
        pair.add (review[0]);
        yield storage.check_move (pair, new Cancellable ());
        assert (review[0].shared_destination (tag) == null);

        pair.add (review[1]);
        yield storage.check_move (pair, new Cancellable ());
        var pool = review[0].shared_destination (tag);
        assert (pool != null);
        assert (review[1].shared_destination (tag) == pool);
        yield storage.check_move (review, new Cancellable ());
        var modified_pool = review[2].shared_destination (tag);
        assert (modified_pool != null && modified_pool != pool);
        var selected = new Gee.HashSet<string> ();
        selected.add (pool);
        var separate_bytes = ToolStorage.estimate_staging_bytes (pair, new Gee.HashSet<string> ());
        var shared_bytes = ToolStorage.estimate_staging_bytes (pair, selected);
        assert (separate_bytes != null && shared_bytes != null && (!) separate_bytes > (!) shared_bytes);

        // Even when the initial digests are reused, the final check must
        // notice a same-length payload edit after staging.
        var wine = Path.build_filename (steam_path, "files", "bin", "wine");
        storage.checkpoint = (phase) => {
            if (phase == ToolStorage.MovePhase.PREPARED)
                FileUtils.set_contents (wine, "wine changed");
        };
        try {
            yield storage.relocate (review[0], false, false, InstallationService.instance, selected);
            assert_not_reached ();
        } catch (IOError.BUSY e) {
        }
        storage.checkpoint = null;
        yield storage.recover_interrupted (collections);
        assert (!FileUtils.test (collections[0].root, FileTest.IS_SYMLINK));
        assert (Utils.Filesystem.get_file_content (wine) == "wine changed");
        FileUtils.set_contents (wine, "wine fixture");

        var local_file = Path.build_filename (collections[0].root, "local-settings");
        FileUtils.set_contents (local_file, "before copy");
        storage.checkpoint = (phase) => {
            if (phase == ToolStorage.MovePhase.COPIED)
                FileUtils.set_contents (local_file, "after copy");
        };
        try {
            yield storage.relocate (review[0], true, false, InstallationService.instance, selected);
            assert_not_reached ();
        } catch (IOError.BUSY e) {
        }
        storage.checkpoint = null;
        yield storage.recover_interrupted (collections);
        string text;
        FileUtils.get_contents (local_file, out text);
        assert (text == "after copy");
        assert (!FileUtils.test (collections[0].root, FileTest.IS_SYMLINK));
        assert (!FileUtils.test (review[0].destination, FileTest.EXISTS));
        assert (FileUtils.unlink (local_file) == 0);

        storage.checkpoint = (phase) => {
            if (phase == ToolStorage.MovePhase.PREPARED)
                throw new IOError.CANCELLED ("fixture interruption");
        };
        try {
            yield storage.relocate (review[0], false, false, InstallationService.instance, selected);
            assert_not_reached ();
        } catch (IOError.CANCELLED e) {
        }
        assert (FileUtils.test (pool, FileTest.IS_DIR));
        assert (!FileUtils.test (Path.build_filename (steam_path, "proton"), FileTest.IS_SYMLINK));
        storage.checkpoint = null;
        yield storage.recover_interrupted (collections);
        assert (!FileUtils.test (pool, FileTest.EXISTS));

        foreach (var item in review) {
            uint64 shared_processed = 0;
            yield storage.relocate (item, false, false, InstallationService.instance, selected, (phase, processed, total) => {
                if (phase == ToolStorage.RelocationPhase.SHARING) {
                    assert (total == 0 && processed >= shared_processed);
                    shared_processed = processed;
                }
            });
            assert ((shared_processed > 0) == (item.shared_destination (tag) == pool));
            if (item == review[0]) {
                var remaining = yield storage.review (collections, drive);
                assert (remaining[0].collection == review[1].collection);
                var single = new Gee.ArrayList<ToolStorageReview> ();
                single.add (remaining[0]);
                yield storage.check_move (single, new Cancellable ());
                assert (single[0].shared_destination (tag) == pool);
            }
        }
        assert (shared_fixture_target (steam_path) == pool);
        assert (shared_fixture_target (lutris_path) == pool);
        assert (shared_fixture_target (modified_path) == "");
        hidden = yield storage.review (collections, "/run/media-other/protonplus-test-drive");
        assert (hidden.size == 3 && hidden[0].conflict != null && hidden[1].conflict != null);
        assert (hidden[2].conflict == null);
        var launcher_script = Path.build_filename (steam_path, "proton");
        assert (!FileUtils.test (launcher_script, FileTest.IS_SYMLINK));
        assert (ToolStorageFiles.identity (launcher_script) != ToolStorageFiles.identity (Path.build_filename (pool, "proton")));
        assert (FileUtils.test (Path.build_filename (steam_path, "user_settings.py"), FileTest.IS_REGULAR));
        assert (!FileUtils.test (Path.build_filename (lutris_path, "user_settings.py"), FileTest.EXISTS));
        assert (!FileUtils.test (Path.build_filename (pool, "user_settings.py"), FileTest.EXISTS));
        FileUtils.get_contents (Path.build_filename (modified_path, "files", "bin", "wine"), out text);
        assert (text == "local edit");
        FileUtils.get_contents (Path.build_filename (steam_path, "compatibilitytool.vdf"), out text);
        assert (text == STORAGE_MANIFEST);
        assert (Utils.VDF.CompatibilityToolLoader.try_from_paths (steam_path, steam_path)?.internal_title == "preserved-key");
        assert (ToolStorageFiles.identity (Path.build_filename (steam_path, "toolmanifest.vdf")) !=
            ToolStorageFiles.identity (Path.build_filename (lutris_path, "toolmanifest.vdf")));
        assert (ToolStorageFiles.link_target (Path.build_filename (pool, "files", "bin", "wine64")) == "wine");
        assert (!FileUtils.test (Path.build_filename (pool, "protonfixes", "__pycache__"), FileTest.EXISTS));
        Posix.Stat info;
        assert (Posix.stat (Path.build_filename (steam_path, "proton"), out info) == 0 && (info.st_mode & 0777) == 0551);

        if (provider == "proton-ge") {
            // Simulate a pre-upgrade GE registration on the original drive.
            assert (FileUtils.unlink (launcher_script) == 0);
            assert (Posix.symlink (Path.build_filename (pool, "proton"), launcher_script) == 0);
        }
        var next = Path.build_filename (root, "second-drive");
        ToolStorageFiles.mkdir (next);
        storage.set_preferred_folder (next);
        review = yield storage.review (collections, next, true);
        assert (review.size == 3 && review[0].conflict == null);
        yield storage.relocate (review[0], false, false, InstallationService.instance);
        assert (!FileUtils.test (launcher_script, FileTest.IS_SYMLINK));
        assert (FileUtils.test (launcher_script, FileTest.IS_EXECUTABLE));
        assert (Utils.Filesystem.get_file_content (Path.build_filename (steam_path, "user_settings.py")) == "user_settings = {}\n");
        var next_pool = shared_fixture_target (steam_path);
        assert (next_pool != pool && next_pool.has_prefix (next + "/") && FileUtils.test (next_pool, FileTest.IS_DIR));
        assert (shared_fixture_target (lutris_path) == pool && FileUtils.test (pool, FileTest.IS_DIR));
        var first_job = new FixtureJob (lutris, lutris_path, "unused.zip");
        assert ((yield first_job.remove (false)) == ReturnCode.RUNNER_REMOVED);
        assert (!FileUtils.test (pool, FileTest.EXISTS) && FileUtils.test (next_pool, FileTest.IS_DIR));
        var last_job = new FixtureJob (steam, steam_path, "unused.zip");
        assert ((yield last_job.remove (false)) == ReturnCode.RUNNER_REMOVED);
        assert (!FileUtils.test (next_pool, FileTest.EXISTS));
    }

    private string shared_archive (string root, string name, string runtime = "4183110") throws Error {
        return write_storage_archive (root, name, SHARED_TAG, shared_fixture (runtime));
    }

    private string write_storage_archive (string root, string name, string directory, Gee.Map<string, string> files) throws Error {
        var path = Path.build_filename (root, name);
        var archive = new Archive.Write ();
        assert (archive.set_format_zip () == Archive.Result.OK);
        assert (archive.open_filename (path) == Archive.Result.OK);
        foreach (var file in files.entries) {
            var entry = new Archive.Entry (archive);
            entry.set_pathname (Path.build_filename (directory, file.key));
            entry.set_filetype (Archive.FileType.IFREG);
            entry.set_perm ((Archive.FileMode) (file.key == "proton" ? 0755 : 0644));
            entry.set_size (file.value.data.length);
            assert (archive.write_header (entry) == Archive.Result.OK);
            assert (archive.write_data (file.value.data) == file.value.data.length);
            assert (archive.finish_entry () == Archive.Result.OK);
        }
        assert (archive.close () == Archive.Result.OK);
        return path;
    }

    private async void test_dw_archive (string root) throws Error {
        const string tag = "dwproton-11.0-19";
        var storage = storage_fixture (root);
        var steam = storage_runner (Path.build_filename (root, "a"), "fixture-steam", Launchers.Steam.FAMILY_ID,
            Launcher.InstallationTypes.SYSTEM, "dw-proton");
        var lutris = storage_runner (Path.build_filename (root, "b"), "fixture-lutris", Launchers.Lutris.FAMILY_ID,
            Launcher.InstallationTypes.SYSTEM, "dw-proton");
        var collections = bind_storage (storage, { steam, lutris });
        var files = shared_fixture ("4183110", tag);
        for (int i = 0; i < 512; i++)
            files.set ("files/lib/module-%d".printf (i), "fixture");
        var archive = write_storage_archive (root, "dw.zip", tag, files);
        var steam_path = Path.build_filename (collections[0].root, tag);
        var lutris_path = Path.build_filename (collections[1].root, tag);
        // A different catalog tag keeps the earlier install private despite identical archive bytes.
        var first = new FixtureJob (steam, steam_path, archive, false, false, InstallJob.Mode.VERSIONED, 0, "", "older-tag");
        assert ((yield first.install ()) == ReturnCode.RUNNER_INSTALLED);
        var second = new FixtureJob (lutris, lutris_path, archive, false, false, InstallJob.Mode.VERSIONED, 0, "", tag);
        assert ((yield second.install ()) == ReturnCode.RUNNER_INSTALLED);
        var pool = shared_fixture_target (lutris_path);
        assert (pool != "" && shared_fixture_target (steam_path) == "");
        var module = Path.build_filename (pool, "files", "lib", "module-511");
        Posix.Stat info;
        assert (Posix.lstat (module, out info) == 0 && (info.st_mode & 0222) == 0);
        assert (Utils.Filesystem.get_file_content (module) == "fixture");
        assert ((yield second.remove (false)) == ReturnCode.RUNNER_REMOVED);
        assert (!FileUtils.test (pool, FileTest.EXISTS));
        assert (FileUtils.test (Path.build_filename (steam_path, "proton"), FileTest.IS_EXECUTABLE));
    }

    private async void test_shared_replacement (string root, bool migrate = false) throws Error {
        var storage = storage_fixture (root);
        var steam = storage_runner (Path.build_filename (root, "a"), "fixture-steam", Launchers.Steam.FAMILY_ID);
        var lutris = storage_runner (Path.build_filename (root, "b"), "fixture-lutris", Launchers.Lutris.FAMILY_ID);
        var collections = bind_storage (storage, { steam, lutris });
        var a = Path.build_filename (collections[0].root, "Proton-GE Latest");
        var b = Path.build_filename (collections[1].root, "Proton-GE Latest");
        const string older = "GE-Proton11-17";
        var files = shared_fixture ("4183110", older);
        files.set ("files/share/default_pfx/user.reg", "older registry");
        var old = write_storage_archive (root, "old.zip", older, files);
        var next = shared_archive (root, "new.zip");
        var mode = InstallJob.Mode.LATEST;
        var first = new FixtureJob (steam, a, old, false, false, mode, 0, "", older);
        var peer = new FixtureJob (lutris, b, old, false, false, mode, 0, "", older);
        assert ((yield first.install ()) == ReturnCode.RUNNER_INSTALLED);
        assert ((yield peer.install ()) == ReturnCode.RUNNER_INSTALLED);
        var original = shared_fixture_target (a);
        assert (original != "" && shared_fixture_target (b) == original);
        var token = Uuid.string_random ();
        var workspace = Path.build_filename (Globals.CACHE_PATH, ".protonplus-install-" + token);
        ToolStorageFiles.mkdir (workspace);
        FileUtils.set_contents (workspace + "/.protonplus-collection", token);
        var operation = yield Utils.CacheManager.begin_cache_operation ();
        yield Utils.CacheManager.prune (Globals.CACHE_PATH);
        assert (FileUtils.test (workspace, FileTest.IS_DIR));
        operation.release ();
        yield Utils.CacheManager.prune (Globals.CACHE_PATH);
        assert (!FileUtils.test (workspace, FileTest.EXISTS));
        var stage = Path.build_filename (collections[0].root, ".protonplus-stage-" + token);
        var unknown = Path.build_filename (collections[0].root, ".protonplus-stage-" + Uuid.string_random ());
        ToolStorageFiles.mkdir (stage);
        ToolStorageFiles.mkdir (unknown);
        FileUtils.set_contents (stage + "/.protonplus-collection", token);
        FileUtils.set_contents (unknown + "/.protonplus-collection", token);
        assert (Posix.symlink (original, stage + "/installation") == 0);
        yield storage.recover_interrupted (collections);
        assert (!FileUtils.test (stage, FileTest.EXISTS));
        assert (FileUtils.test (unknown, FileTest.IS_DIR) && FileUtils.test (original, FileTest.IS_DIR));
        assert (delete_directory (unknown));
        FileUtils.set_contents (a + "/user_settings.py", "steam");
        FileUtils.set_contents (b + "/user_settings.py", "lutris");
        var key = Utils.VDF.CompatibilityToolLoader.try_from_paths (a, a).internal_title;
        var digest = "sha256:" + file_sha256 (next);
        var upgrade = new FixtureJob (steam, a, next, false, false, mode, 0, digest, SHARED_TAG);
        assert ((yield upgrade.install_replacement ()) == ReturnCode.RUNNER_INSTALLED);
        var updated = shared_fixture_target (a);
        assert (updated != "" && updated != original && shared_fixture_target (b) == original);
        assert (Utils.Metadata.load (b).tag == older && Utils.Metadata.load (a).tag == SHARED_TAG);
        assert (Utils.VDF.CompatibilityToolLoader.try_from_paths (a, a).internal_title == key);
        var canceled = new FixtureJob (lutris, b, next, false, false, mode, 0, digest, SHARED_TAG);
        var handler = canceled.notify["step"].connect (() => {
            if (canceled.step == InstallJob.Step.LINKING)
                canceled.canceled = true;
        });
        assert ((yield canceled.install_replacement ()) == ReturnCode.EXTRACTION_FAILED);
        canceled.disconnect (handler);
        assert (shared_fixture_target (b) == original && shared_fixture_target (a) == updated);
        var rollback = new FixtureJob (lutris, b, next, false, true, mode, 0, digest, SHARED_TAG);
        assert ((yield rollback.install_replacement ()) == ReturnCode.FILESYSTEM_ERROR);
        assert (shared_fixture_target (b) == original && shared_fixture_target (a) == updated);
        var join = new FixtureJob (lutris, b, next, false, false, mode, 0, digest, SHARED_TAG);
        assert ((yield join.install_replacement ()) == ReturnCode.RUNNER_INSTALLED);
        assert (join.download_calls == 0 && join.extraction_calls == 0);
        assert (shared_fixture_target (b) == updated && !FileUtils.test (original, FileTest.EXISTS));
        const string registry = "/files/share/default_pfx/user.reg";
        assert (Utils.Filesystem.get_file_content (updated + registry) == "registry fixture");
        assert (Utils.Filesystem.get_file_content (a + registry) == (migrate ? "older registry" : "registry fixture"));
        assert (FileUtils.test (a + "/files", FileTest.IS_SYMLINK) != migrate);
        if (migrate) {
            assert (Posix.access (a + "/files/share/default_pfx", Posix.W_OK) == 0);
            FileUtils.set_contents (a + registry, "steam only");
            assert (Utils.Filesystem.get_file_content (b + registry) == "older registry");
        }
        assert ((yield first.install_replacement ()) == ReturnCode.RUNNER_INSTALLED);
        assert (shared_fixture_target (a) == original && shared_fixture_target (b) == updated);
        foreach (var path in new string[] { a, b }) {
            assert (Utils.Filesystem.get_file_content (path + "/user_settings.py") == (path == a ? "steam" : "lutris"));
            assert (FileUtils.test (path + "/proton", FileTest.IS_EXECUTABLE));
            assert (!FileUtils.test (path + "/proton", FileTest.IS_SYMLINK));
        }
        if (migrate) {
            var drive = Path.build_filename (root, "drive");
            ToolStorageFiles.mkdir (drive);
            storage.set_preferred_folder (drive);
            var review = yield storage.review (collections, drive, true);
            assert (review.size == 2);
            foreach (var item in review)
                yield storage.relocate (item, false, false, InstallationService.instance);
            assert (Utils.Filesystem.get_file_content (a + registry) == "steam only");
            assert (Utils.Filesystem.get_file_content (b + registry) == "older registry");
            assert (Utils.Filesystem.get_file_content (shared_fixture_target (a) + registry) == "older registry");
            assert (Utils.Filesystem.get_file_content (a + "/files/bin/wine") == "wine fixture");
        }
        assert ((yield first.remove (false)) == ReturnCode.RUNNER_REMOVED);
        assert ((yield join.remove (false)) == ReturnCode.RUNNER_REMOVED);
    }

    private async void test_shared_archive (string root) throws Error {
        var storage = storage_fixture (root);
        var steam = storage_runner (Path.build_filename (root, "a"), "fixture-steam", Launchers.Steam.FAMILY_ID);
        var lutris = storage_runner (Path.build_filename (root, "b"), "fixture-lutris", Launchers.Lutris.FAMILY_ID);
        var collections = bind_storage (storage, { steam, lutris });
        var steam_path = Path.build_filename (collections[0].root, SHARED_TAG);
        var lutris_path = Path.build_filename (collections[1].root, SHARED_TAG);
        var archive = shared_archive (root, "shared.zip");
        var first = new FixtureJob (steam, steam_path, archive, false, false, InstallJob.Mode.VERSIONED, 0, "", SHARED_TAG);
        var second = new FixtureJob (lutris, lutris_path, archive, false, false, InstallJob.Mode.VERSIONED, 0, "", SHARED_TAG);
        assert ((yield first.install ()) == ReturnCode.RUNNER_INSTALLED);
        assert ((yield second.install ()) == ReturnCode.RUNNER_INSTALLED);
        assert (first.extraction_calls == 1 && second.download_calls == 0 && second.extraction_calls == 0);
        var pool = shared_fixture_target (steam_path);
        assert (pool != "" && shared_fixture_target (lutris_path) == pool);

        assert (FileUtils.unlink (archive_cache_path (Globals.CACHE_PATH, first)) == 0);
        var downloaded = new FixtureJob (lutris, Path.build_filename (collections[1].root, "Downloaded"),
            archive, false, false, InstallJob.Mode.VERSIONED, 0, "", SHARED_TAG);
        assert ((yield downloaded.install ()) == ReturnCode.RUNNER_INSTALLED);
        assert (downloaded.download_calls == 1 && downloaded.extraction_calls == 0);
        assert (shared_fixture_target (downloaded.install_location) == pool);
        assert ((yield downloaded.remove (false)) == ReturnCode.RUNNER_REMOVED);

        var independent_path = Path.build_filename (collections[1].root, "Other asset");
        var other_archive = shared_archive (root, "other.zip", "1391110");
        var alternate = new FixtureJob (lutris, independent_path, other_archive, false, false, InstallJob.Mode.VERSIONED,
            0, "sha256:" + file_sha256 (other_archive), SHARED_TAG);
        assert ((yield alternate.install ()) == ReturnCode.RUNNER_INSTALLED);
        assert (alternate.extraction_calls == 1 && shared_fixture_target (independent_path) == "");
        var reference = Path.build_filename (lutris_path, ".protonplus-payload-reference");
        assert (FileUtils.unlink (reference) == 0);
        // The lock worker can still hold its closure after the main loop resumes.
        storage.retain_operation = true;
        assert ((yield first.remove (false)) == ReturnCode.RUNNER_REMOVED);
        storage.retain_operation = false;
        assert (FileUtils.test (lutris_path + "/files/bin/wine", FileTest.IS_REGULAR));
        FileUtils.set_contents (reference, root + "/" + Path.get_basename (pool));
        assert ((yield alternate.remove (false)) == ReturnCode.RUNNER_REMOVED);
        assert (FileUtils.test (lutris_path + "/files/bin/wine", FileTest.IS_REGULAR));
        FileUtils.set_contents (reference, pool);
        assert (FileUtils.test (Path.build_filename (lutris_path, "proton"), FileTest.IS_EXECUTABLE));
        assert ((yield second.remove (false)) == ReturnCode.RUNNER_REMOVED);
        assert (!FileUtils.test (pool, FileTest.EXISTS));
        var failed = new FixtureJob (steam, steam_path, archive, false, true, InstallJob.Mode.VERSIONED, 0, "", SHARED_TAG);
        assert ((yield failed.install ()) == ReturnCode.FILESYSTEM_ERROR);
        assert (!FileUtils.test (pool, FileTest.EXISTS));
        assert (!FileUtils.test (steam_path, FileTest.EXISTS));
    }

    private string template_path (string root, string pool) throws Error {
        var directory = Path.build_filename (root, "appdata", "tool-storage", "payloads");
        var prefix = Checksum.compute_for_string (ChecksumType.SHA256, pool) + ".reuse-";
        var records = Dir.open (directory);
        string? name;
        while ((name = records.read_name ()) != null)
            if (name.has_prefix (prefix))
                return Path.build_filename (directory, name);
        return "";
    }

    private async void test_offline_reuse (string base_dir, string provider, string tag, bool steam_first) throws Error {
        var root = Path.build_filename (base_dir, provider);
        var storage = storage_fixture (root);
        var a = storage_runner (Path.build_filename (root, "a"), "fixture-a",
            steam_first ? Launchers.Steam.FAMILY_ID : Launchers.Lutris.FAMILY_ID, Launcher.InstallationTypes.SYSTEM, provider);
        var b = storage_runner (Path.build_filename (root, "b"), "fixture-b",
            steam_first ? Launchers.Lutris.FAMILY_ID : Launchers.Steam.FAMILY_ID, Launcher.InstallationTypes.SYSTEM, provider);
        var collections = bind_storage (storage, { a, b });
        var files = shared_fixture ("4183110", tag);
        files.set ("user_settings.py", "original = True");
        var module = string.nfill (16384, 'x');
        for (var i = 0; i < 512; i++)
            files.set ("files/lib/module-%d".printf (i), module);
        var archive = write_storage_archive (root, "offline.zip", tag, files);
        var digest = "sha256:" + file_sha256 (archive);
        var first_path = Path.build_filename (collections[0].root, steam_first ? "Latest" : tag);
        var second_path = Path.build_filename (collections[1].root, steam_first ? tag : "Latest");
        var first = new FixtureJob (a, first_path, archive, false, false,
            steam_first ? InstallJob.Mode.LATEST : InstallJob.Mode.VERSIONED, 0, digest, tag);
        var second = new FixtureJob (b, second_path, archive, false, false,
            steam_first ? InstallJob.Mode.VERSIONED : InstallJob.Mode.LATEST, 0, digest, tag);
        var started = get_monotonic_time ();
        assert ((yield first.install ()) == ReturnCode.RUNNER_INSTALLED);
        var elapsed = get_monotonic_time () - started;
        assert (first.download_calls == 1 && first.extraction_calls == 1);
        var pool = shared_fixture_target (first_path);
        assert (pool != "" && FileUtils.test (template_path (root, pool), FileTest.IS_REGULAR));
        var cached = archive_cache_path (Globals.CACHE_PATH, first);
        assert (FileUtils.unlink (cached) == 0);
        FileUtils.set_contents (Path.build_filename (first_path, "user_settings.py"), "local = True");
        FileUtils.set_contents (Path.build_filename (first_path, "toolmanifest.vdf"), "local manifest");
        FileUtils.set_contents (Path.build_filename (first_path, "compatibilitytool.vdf"), "local key");
        second.fail_download = true;
        var phases = new Gee.ArrayList<InstallJob.Step> ();
        var handler = second.notify["step"].connect (() => phases.add (second.step));
        started = get_monotonic_time ();
        assert ((yield second.install ()) == ReturnCode.RUNNER_INSTALLED);
        Test.message ("%s 512 x 16 KiB: first %.2f ms, reuse %.2f ms", provider, elapsed / 1000.0,
            (get_monotonic_time () - started) / 1000.0);
        second.disconnect (handler);
        assert (second.download_calls == 0 && second.extraction_calls == 0 && !FileUtils.test (cached, FileTest.EXISTS));
        assert (phases.contains (InstallJob.Step.VERIFYING_SHARED) && phases.contains (InstallJob.Step.LINKING));
        assert (!phases.contains (InstallJob.Step.DOWNLOADING) && !phases.contains (InstallJob.Step.EXTRACTING) &&
            !phases.contains (InstallJob.Step.MOVING));
        assert (shared_fixture_target (second_path) == pool);
        assert (Utils.Metadata.load (second_path).launcher_id == b.group.launcher.tool_target_id);
        assert (Utils.Metadata.load (second_path).install_mode == (steam_first ? "versioned" : "latest"));
        assert (Utils.Filesystem.get_file_content (Path.build_filename (second_path, "user_settings.py")) == "original = True");
        assert (Utils.Filesystem.get_file_content (Path.build_filename (second_path, "toolmanifest.vdf")) == files["toolmanifest.vdf"]);
        assert (Utils.VDF.CompatibilityToolLoader.try_from_paths (second_path, second_path)?.internal_title ==
            (steam_first ? "preserved-key" : second.title));
        foreach (var path in new string[] { first_path, second_path }) {
            var script = Path.build_filename (path, "proton");
            assert (!FileUtils.test (script, FileTest.IS_SYMLINK));
            assert (Utils.Filesystem.get_file_content (script) == files["proton"]);
        }
        assert ((yield second.remove (false)) == ReturnCode.RUNNER_REMOVED);
        assert (FileUtils.test (Path.build_filename (first_path, "proton"), FileTest.IS_EXECUTABLE));
        assert ((yield first.remove (false)) == ReturnCode.RUNNER_REMOVED);
        assert (!FileUtils.test (pool, FileTest.EXISTS) && !FileUtils.test (template_path (root, pool), FileTest.EXISTS));
    }

    private async void test_reuse_fallback (string root) throws Error {
        bool deny = false;
        var storage = new ToolStorage (Path.build_filename (root, "appdata"), (collection, path) => {
            if (deny && Path.get_basename (path) == "proton")
                throw new IOError.PERMISSION_DENIED ("fixture sandbox");
        });
        var a = storage_runner (Path.build_filename (root, "a"), "steam", Launchers.Steam.FAMILY_ID);
        var b = storage_runner (Path.build_filename (root, "b"), "lutris", Launchers.Lutris.FAMILY_ID,
            Launcher.InstallationTypes.FLATPAK);
        var collections = bind_storage (storage, { a, b });
        var archive = shared_archive (root, "fallback.zip");
        var digest = "sha256:" + file_sha256 (archive);
        var original = Path.build_filename (collections[0].root, SHARED_TAG);
        var path = Path.build_filename (collections[1].root, SHARED_TAG);
        var first = new FixtureJob (a, original, archive, false, false, InstallJob.Mode.VERSIONED, 0, digest, SHARED_TAG);
        assert ((yield first.install ()) == ReturnCode.RUNNER_INSTALLED);
        var pool = shared_fixture_target (original);
        var record = template_path (root, pool);
        var lease = storage.lock (true);
        var blocked = new FixtureJob (b, path, archive, false, false, InstallJob.Mode.VERSIONED, 0, digest, SHARED_TAG);
        assert ((yield blocked.install ()) == ReturnCode.OPERATION_IN_PROGRESS);
        assert (blocked.download_calls == 0 && blocked.extraction_calls == 0);
        lease.release ();
        foreach (var phase in new InstallJob.Step[] { InstallJob.Step.VERIFYING_SHARED, InstallJob.Step.LINKING }) {
            var canceled = new FixtureJob (b, path, archive, false, false, InstallJob.Mode.VERSIONED, 0, digest, SHARED_TAG);
            var handler = canceled.notify["step"].connect (() => {
                if (canceled.step == phase)
                    canceled.canceled = true;
            });
            assert ((yield canceled.install ()) == ReturnCode.EXTRACTION_FAILED);
            canceled.disconnect (handler);
            assert (canceled.extraction_calls == 0 && !FileUtils.test (path, FileTest.EXISTS));
            no_entries (collections[1].root, ".protonplus-stage-");
        }
        var failed = new FixtureJob (b, path, archive, false, true, InstallJob.Mode.VERSIONED, 0, digest, SHARED_TAG);
        assert ((yield failed.install ()) == ReturnCode.FILESYSTEM_ERROR);
        assert (failed.extraction_calls == 0 && failed.download_calls == 0 && !FileUtils.test (path, FileTest.EXISTS));
        assert (FileUtils.test (Path.build_filename (original, "proton"), FileTest.IS_EXECUTABLE));
        no_entries (collections[1].root, ".protonplus-stage-");

        for (int i = 0; i < 4; i++) {
            var job = new FixtureJob (b, path, archive, false, false, InstallJob.Mode.VERSIONED, 0, digest, SHARED_TAG);
            if (i == 0)
                assert (FileUtils.unlink (record) == 0);
            if (i == 1)
                FileUtils.set_contents (record, "broken");
            if (i == 2) {
                job.release.variants.add (new Models.Variant ("alternate", "Alternate", "", false,
                    job.release.asset.download_url, null, job.release.asset));
                job.set_selected_variant ("Alternate", job.release.asset, "alternate");
            }
            deny = i == 3;
            assert ((yield job.install ()) == ReturnCode.RUNNER_INSTALLED);
            assert (job.extraction_calls == 1 && shared_fixture_target (path) == (deny ? "" : pool));
            assert ((yield job.remove (false)) == ReturnCode.RUNNER_REMOVED);
        }
        deny = false;
        var drive = Path.build_filename (root, "new-drive");
        ToolStorageFiles.mkdir (drive);
        storage.set_preferred_folder (drive);
        var review = yield storage.review (collections, drive, true);
        foreach (var item in review)
            yield storage.relocate (item, false, false, InstallationService.instance);
        assert (!FileUtils.test (record, FileTest.EXISTS));
        pool = shared_fixture_target (original);
        assert (pool.has_prefix (drive + "/") && template_path (root, pool) != "");
        // Empty collections stay on the old drive. Bind a fresh target on the new one.
        var c = storage_runner (Path.build_filename (root, "c"), "other", Launchers.Lutris.FAMILY_ID,
            Launcher.InstallationTypes.SNAP);
        var moved = bind_storage (storage, { c });
        storage.ensure_collection (moved[0]);
        path = Path.build_filename (moved[0].root, SHARED_TAG);
        var relocated = new FixtureJob (c, path, archive, false, false, InstallJob.Mode.VERSIONED, 0, digest, SHARED_TAG);
        assert (FileUtils.unlink (archive_cache_path (Globals.CACHE_PATH, first)) == 0);
        relocated.fail_download = true;
        assert (FileUtils.rename (drive, drive + "-offline") == 0);
        assert ((yield relocated.install ()) == ReturnCode.STORAGE_UNAVAILABLE);
        assert (FileUtils.rename (drive + "-offline", drive) == 0);
        assert ((yield relocated.install ()) == ReturnCode.RUNNER_INSTALLED);
        assert (relocated.download_calls == 0 && relocated.extraction_calls == 0 && shared_fixture_target (path) == pool);
        assert ((yield relocated.remove (false)) == ReturnCode.RUNNER_REMOVED);
        // Launcher-only files are excluded from extraction fingerprints, but must
        // never be accepted inside a pool where Python might discover them.
        var injected = Path.build_filename (pool, "user_settings.py");
        assert (Posix.chmod (pool, 0700) == 0);
        FileUtils.set_contents (injected, "unexpected = True");
        assert (Posix.chmod (pool, 0500) == 0);
        var untrusted = new FixtureJob (c, path, archive, false, false, InstallJob.Mode.VERSIONED, 0, digest, SHARED_TAG);
        assert ((yield untrusted.install ()) == ReturnCode.INVALID_DATA);
        assert (untrusted.download_calls == 0 && untrusted.extraction_calls == 0);
        assert (Posix.chmod (pool, 0700) == 0 && FileUtils.unlink (injected) == 0);
        assert (Posix.chmod (pool, 0500) == 0);

        var modified = Path.build_filename (pool, "files", "bin", "wine");
        assert (Posix.chmod (modified, 0644) == 0);
        FileStream stream = FileStream.open (modified, "w");
        stream.puts ("tampered");
        stream.flush ();
        assert (Posix.chmod (modified, 0444) == 0);
        var corrupt = new FixtureJob (c, path, archive, false, false, InstallJob.Mode.VERSIONED, 0, digest, SHARED_TAG);
        assert ((yield corrupt.install ()) == ReturnCode.INVALID_DATA);
        assert (corrupt.extraction_calls == 0 && !FileUtils.test (path, FileTest.EXISTS));
        assert (Utils.Filesystem.get_file_content (modified) == "tampered");
        assert ((yield first.remove (false)) == ReturnCode.RUNNER_REMOVED);
    }

    private async void test_shared_libraries (string root) throws Error {
        const string tag = "v2.0";
        var storage = storage_fixture (root);
        foreach (var provider in new string[] { "dxvk-doitsujin", "dxvk-gplasync-ph42on", "dxvk-sarek", "vkd3d-proton", "vkd3d-lutris" }) {
            var dxvk = provider.has_prefix ("dxvk");
            var category = dxvk ? "dxvk" : "vkd3d";
            var provider_root = Path.build_filename (root, provider);
            var first = storage_runner (Path.build_filename (provider_root, "a"), provider + "-a", Launchers.Lutris.FAMILY_ID,
                Launcher.InstallationTypes.SYSTEM, provider, category);
            var second = storage_runner (Path.build_filename (provider_root, "b"), provider + "-b",
                dxvk ? Launchers.Bottles.FAMILY_ID : Launchers.Lutris.FAMILY_ID,
                Launcher.InstallationTypes.SYSTEM, provider, category);
            var collections = bind_storage (storage, { first, second });
            var files = new Gee.TreeMap<string, string> ();
            var dll = dxvk ? "dxgi.dll" : "d3d12.dll";
            files.set ("x64/" + dll, "64-bit DLL fixture");
            files.set ((dxvk ? "x32/" : "x86/") + dll, "32-bit DLL fixture");
            files.set ("LICENSE", "license fixture");
            if (!dxvk)
                files.set ("setup_vkd3d_proton.sh", "#!/bin/sh\nexit 0\n");
            var archive = write_storage_archive (provider_root, "shared.zip", tag, files);
            var first_path = Path.build_filename (collections[0].root, tag);
            var second_path = Path.build_filename (collections[1].root, tag);
            var first_job = new FixtureJob (first, first_path, archive, false, false, InstallJob.Mode.VERSIONED, 0, "", tag);
            var second_job = new FixtureJob (second, second_path, archive, false, false, InstallJob.Mode.VERSIONED,
                0, "sha256:" + file_sha256 (archive), tag);
            assert ((yield first_job.install ()) == ReturnCode.RUNNER_INSTALLED);
            assert (FileUtils.unlink (archive_cache_path (Globals.CACHE_PATH, first_job)) == 0);
            second_job.fail_download = true;
            assert ((yield second_job.install ()) == ReturnCode.RUNNER_INSTALLED);
            assert (second_job.download_calls == 0 && second_job.extraction_calls == 0);
            var pool = shared_fixture_target (first_path);
            assert (Path.get_basename (pool).has_prefix ("pp1-dll-") && shared_fixture_target (second_path) == pool);
            assert (ToolStorageFiles.link_target (Path.build_filename (first_path, "x64")) == Path.build_filename (pool, "x64"));
            assert (Utils.Filesystem.get_file_content (Path.build_filename (second_path, "x64", dll)) == "64-bit DLL fixture");

            files.set ("x64/local.conf", "launcher-local state");
            var private_archive = write_storage_archive (provider_root, "private.zip", "v2.1", files);
            var private_path = Path.build_filename (collections[1].root, "v2.1");
            var private_job = new FixtureJob (second, private_path, private_archive, false, false, InstallJob.Mode.VERSIONED, 0, "", "v2.1");
            assert ((yield private_job.install ()) == ReturnCode.RUNNER_INSTALLED);
            assert (shared_fixture_target (private_path) == "");
            assert ((yield first_job.remove (false)) == ReturnCode.RUNNER_REMOVED && FileUtils.test (pool, FileTest.IS_DIR));
            assert ((yield second_job.remove (false)) == ReturnCode.RUNNER_REMOVED && !FileUtils.test (pool, FileTest.EXISTS));
        }
    }

    private async void test_legacy_storage_move (string root) throws Error {
        var storage = storage_fixture (root);
        var tool = storage_runner (Path.build_filename (root, "launcher"), "launcher");
        var alias = storage_runner (Path.build_filename (root, "launcher"), "launcher-alias");
        var collections = bind_storage (storage, { tool, alias });
        assert (collections.size == 1);
        var collection = collections[0];
        assert (collection.layout == Path.build_filename ("proton", "launcher-system"));
        var drive = Path.build_filename (root, "sdcard");
        ToolStorageFiles.mkdir (drive);
        storage.set_preferred_folder (drive);
        var version = Path.build_filename (collection.root, "GE-Proton9-12");
        ToolStorageFiles.mkdir (version);
        FileUtils.set_contents (Path.build_filename (version, "compatibilitytool.vdf"), STORAGE_MANIFEST);
        var legacy = new Utils.Metadata () { runner_endpoint = tool.endpoint, runner_title = tool.title, tag = "GE-Proton9-12" };
        assert (legacy.save (version));
        var executable = Path.build_filename (version, "proton");
        FileUtils.set_contents (executable, "#!/bin/sh
exit 0");
        assert (Posix.chmod (executable, 0751) == 0);
        assert (Posix.symlink ("proton", Path.build_filename (version, "binary")) == 0);
        var foreign = Path.build_filename (collection.root, "Unknown runner");
        ToolStorageFiles.mkdir (foreign);
        // Cross the batch threshold on a private move, including rollback.
        for (int i = 0; i < 256; i++)
            FileUtils.set_contents (Path.build_filename (foreign, i.to_string ()), "file-%d".printf (i));
        var external = Path.build_filename (root, "external");
        FileUtils.set_contents (external, "user payload");
        assert (Posix.symlink (external, Path.build_filename (collection.root, "User link")) == 0);

        // A newly selected preference cannot alter an existing collection.
        storage.ensure_collection (collection);
        assert (!FileUtils.test (collection.root, FileTest.IS_SYMLINK));
        var review = yield storage.review (collections, drive);
        assert (review.size == 1 && review[0].eligible && review[0].mixed);
        var item = review[0];
        try {
            yield storage.relocate (item, false, false, InstallationService.instance);
            assert_not_reached ();
        } catch (IOError.BUSY e) {
        }
        var denied = new ToolStorage (Path.build_filename (root, "appdata"), (target, executable) => {
            throw new IOError.PERMISSION_DENIED ("fixture launcher denies the destination");
        });
        try {
            yield denied.relocate (item, true, false, InstallationService.instance);
            assert_not_reached ();
        } catch (IOError.PERMISSION_DENIED e) {
        }
        assert (storage.collection_error (collection) == null);
        assert (!FileUtils.test (collection.root, FileTest.IS_SYMLINK));
        assert (!FileUtils.test (item.destination, FileTest.EXISTS));

        yield storage.relocate (item, true, false, InstallationService.instance);
        assert (ToolStorageFiles.link_target (collection.root) == item.destination);
        assert (FileUtils.test (foreign, FileTest.IS_DIR));
        for (int i = 0; i < 256; i++)
            assert (Utils.Filesystem.get_file_content (Path.build_filename (foreign, i.to_string ())) == "file-%d".printf (i));
        assert (ToolStorageFiles.link_target (Path.build_filename (collection.root, "User link")) == external);
        assert (ToolStorageFiles.link_target (Path.build_filename (version, "binary")) == "proton");
        assert (ToolStorageFiles.digest (Path.build_filename (version, "compatibilitytool.vdf")) ==
            Checksum.compute_for_string (ChecksumType.SHA256, STORAGE_MANIFEST));
        Posix.Stat info;
        assert (Posix.stat (executable, out info) == 0 && (info.st_mode & 0777) == 0751);
        assert (!storage.banner_dismissed ());
        storage.dismiss_banner ();
        assert (storage_fixture (root).banner_dismissed ());
    }

    private async void test_storage_interruption (string root) throws Error {
        var storage = storage_fixture (root);
        var tool = storage_runner (Path.build_filename (root, "launcher"), "launcher");
        var collections = bind_storage (storage, { tool });
        var collection = collections[0];
        var drive = Path.build_filename (root, "sdcard");
        ToolStorageFiles.mkdir (drive);
        storage.set_preferred_folder (drive);
        var version = Path.build_filename (collection.root, "GE-Proton9-12");
        ToolStorageFiles.mkdir (version);
        FileUtils.set_contents (Path.build_filename (version, "compatibilitytool.vdf"), STORAGE_MANIFEST);
        var legacy = new Utils.Metadata () { runner_endpoint = tool.endpoint, runner_title = tool.title, tag = "GE-Proton9-12" };
        assert (legacy.save (version));
        for (var phase = 0; phase < 2; phase++) {
            var review = yield storage.review (collections, drive);
            assert (review.size == 1);
            var item = review[0];
            var after_switch = phase == 1;
            var interruption = after_switch ? ToolStorage.MovePhase.SWITCHED : ToolStorage.MovePhase.PREPARED;
            storage.checkpoint = (move_phase) => {
                if (move_phase == interruption)
                    throw new IOError.CANCELLED ("fixture power loss");
            };
            try {
                yield storage.relocate (item, false, false, InstallationService.instance);
                assert_not_reached ();
            } catch (IOError.CANCELLED e) {
            }
            assert (FileUtils.test (version, FileTest.IS_DIR));
            assert (FileUtils.test (collection.root, FileTest.IS_SYMLINK) == after_switch);
            var reader = storage_runner (Path.get_dirname (collection.root), "launcher");
            var launchers = new Gee.ArrayList<Launcher> ();
            launchers.add (reader.group.launcher);
            var read_only_storage = storage_fixture (root);
            var reader_collections = yield Launcher.initialize_tool_storage (launchers, read_only_storage, false);
            assert (reader_collections.size == 1 && read_only_storage.collection_error (reader_collections[0]) != null);
            assert (FileUtils.test (item.destination, FileTest.IS_DIR));
            assert (FileUtils.test (collection.root, FileTest.IS_SYMLINK) == after_switch);
            if (!after_switch) {
                var marker = Path.build_filename (item.destination, ".protonplus-collection");
                var saved = marker + ".saved";
                assert (FileUtils.rename (marker, saved) == 0);
                yield storage_fixture (root).recover_interrupted (collections);
                assert (storage.collection_error (collection) != null);
                assert (FileUtils.rename (saved, marker) == 0);
            }
            yield storage_fixture (root).recover_interrupted (collections);
            assert (storage.collection_error (collection) == null);
            assert (FileUtils.test (item.destination, FileTest.IS_DIR) == after_switch);
            no_entries (Path.get_dirname (collection.root), ".protonplus-switch-");
        }
        storage.checkpoint = null;
    }

    private async void test_storage_recovery (string root) throws Error {
        var storage = storage_fixture (root);
        var tool = storage_runner (Path.build_filename (root, "launcher"), "launcher");
        var collections = bind_storage (storage, { tool });
        var collection = collections[0];
        var drive = Path.build_filename (root, "sdcard");
        var offline = drive + "-offline";
        ToolStorageFiles.mkdir (drive);
        storage.set_preferred_folder (drive);
        var location = Path.build_filename (collection.root, "Recorded build");
        var job = new FixtureJob (tool, location, fixture_archive_named (root, "direct-manifest-runner.zip.base64"));
        assert ((yield job.install ()) == ReturnCode.RUNNER_INSTALLED);
        var target = ToolStorageFiles.link_target (collection.root);
        var expected_key = Utils.VDF.CompatibilityToolLoader.try_from_paths (location, location)?.internal_title;
        assert (expected_key != null);
        assert (FileUtils.rename (drive, offline) == 0);
        assert ((yield job.remove (false)) == ReturnCode.STORAGE_UNAVAILABLE);
        assert (ToolStorageFiles.link_target (collection.root) == target);
        assert (FileUtils.rename (offline, drive) == 0);
        assert (storage.collection_error (collection) == null);
        assert (FileUtils.rename (drive, offline) == 0);

        storage.set_preferred_folder (null);
        var review = yield storage.review (collections, storage.default_folder);
        assert (review.size == 1 && review[0].unavailable);
        yield storage.relocate (review[0], false, true, InstallationService.instance);
        assert (ToolStorageFiles.link_target (collection.root) ==
            Path.build_filename (storage.default_folder, "proton", "launcher-system"));
        var names = yield storage.reinstall (collection, InstallationService.instance, new Cancellable (), false);
        assert (names.length == 1 && names[0] == "Recorded build");

        var restore = new FixtureJob (tool, location, fixture_archive_named (root, "wrapped-manifest-runner.zip.base64"));
        restore.recovery_steam_key = (!) expected_key;
        assert ((yield restore.install ()) == ReturnCode.RUNNER_INSTALLED);
        assert (Utils.VDF.CompatibilityToolLoader.try_from_paths (location, location)?.internal_title == expected_key);
        assert (FileUtils.test (Path.build_filename (offline, "proton", "launcher-system", "Recorded build"), FileTest.IS_DIR));

        assert (FileUtils.unlink (collection.root) == 0);
        assert (Posix.symlink (target, collection.root) == 0);
        review = yield storage.review (collections, storage.default_folder);
        assert (review.size == 1 && review[0].conflict != null && !review[0].unavailable);
        assert (ToolStorageFiles.link_target (collection.root) == target);
    }

    private async void test_cancel_move (string root) throws Error {
        var storage = storage_fixture (root);
        var tool = storage_runner (Path.build_filename (root, "launcher"), "launcher");
        var collections = bind_storage (storage, { tool });
        var source = collections[0].root;
        var build = Path.build_filename (source, SHARED_TAG);
        write_shared_fixture (tool, build);
        var drive = Path.build_filename (root, "drive");
        ToolStorageFiles.mkdir (drive);
        storage.set_preferred_folder (drive);
        var review = yield storage.review (collections, drive, true);
        var item = review[0];
        var parent = Path.get_dirname (item.destination);
        var unrelated = Path.build_filename (parent, "unrelated");
        ToolStorageFiles.mkdir (unrelated);
        var original = ToolStorageFiles.digest (build + "/proton");
        foreach (var boundary in new ToolStorage.MovePhase[] {
            ToolStorage.MovePhase.COPIED, ToolStorage.MovePhase.PREPARED, ToolStorage.MovePhase.SWITCHED
        }) {
            var token = new ToolStorage.MoveBatch ();
            storage.checkpoint = (phase) => {
                if (phase == boundary)
                    token.cancel ();
            };
            try {
                yield storage.relocate (item, false, false, InstallationService.instance, null, null, token);
                assert (boundary == ToolStorage.MovePhase.SWITCHED);
            } catch (IOError.CANCELLED e) {
                assert (boundary != ToolStorage.MovePhase.SWITCHED);
            }
            storage.checkpoint = null;
            assert (token.is_cancelled ());
            var committed = boundary == ToolStorage.MovePhase.SWITCHED;
            assert (FileUtils.test (source, FileTest.IS_SYMLINK) == committed);
            assert (FileUtils.test (item.destination, FileTest.EXISTS) == committed);
            assert (ToolStorageFiles.digest (build + "/proton") == original);
            assert (FileUtils.test (unrelated, FileTest.IS_DIR));
            assert (storage.collection_error (item.collection) == null);
            no_entries (parent, ".protonplus-move-");
            no_entries (Path.get_dirname (source), ".protonplus-switch-");
        }
    }

    private async void test_storage_flatpak_preflight (string root) throws Error {
        var tool = storage_runner (Path.build_filename (root, "launcher"), "launcher",
            null, Launcher.InstallationTypes.FLATPAK);
        bool allowed = false;
        var probes = new Gee.ArrayList<string> ();
        var storage = new ToolStorage (Path.build_filename (root, "appdata"), (collection, executable) => {
            assert (FileUtils.test (executable, FileTest.IS_EXECUTABLE));
            probes.add (executable);
            if (!allowed)
                throw new IOError.PERMISSION_DENIED ("fixture Flatpak access denied");
        });
        var collections = bind_storage (storage, { tool });
        var source = collections[0].root;
        var build = Path.build_filename (source, SHARED_TAG);
        write_shared_fixture (tool, build);
        var drive = Path.build_filename (root, "drive");
        ToolStorageFiles.mkdir (drive);
        storage.set_preferred_folder (drive);
        var review = yield storage.review (collections, drive, true);
        assert (review.size == 1);
        var item = review[0];
        var parent = Path.get_dirname (item.destination);
        var phases = new Gee.ArrayList<ToolStorage.RelocationPhase> ();
        uint64 copied = 0, verified = 0;
        ToolStorage.RelocationProgress record_progress = (phase, processed, total) => {
            if (phases.is_empty || phases.last () != phase)
                phases.add (phase);
            if (phase == ToolStorage.RelocationPhase.COPYING) {
                assert (total > 0 && processed >= copied && processed <= total);
                copied = processed;
            } else if (phase == ToolStorage.RelocationPhase.VERIFYING) {
                assert (total == copied && processed >= verified && processed <= total);
                verified = processed;
            }
        };
        try {
            yield storage.relocate (item, false, false, InstallationService.instance, null, record_progress);
            assert_not_reached ();
        } catch (IOError.PERMISSION_DENIED e) {
        }
        assert (probes.size == 1 && Path.get_dirname (probes[0]) == parent && phases.is_empty);
        assert (!FileUtils.test (probes[0], FileTest.EXISTS) && !FileUtils.test (item.destination, FileTest.EXISTS));
        no_entries (parent, ".protonplus-move-");
        assert (storage.collection_error (item.collection) == null);
        assert (FileUtils.test (build, FileTest.IS_DIR) && !FileUtils.test (source, FileTest.IS_SYMLINK));

        allowed = true;
        yield storage.relocate (item, false, false, InstallationService.instance, null, record_progress);
        assert (probes.size == 3 && Path.get_dirname (probes[1]) == parent &&
            Path.get_dirname (probes[2]) == item.destination);
        assert (copied > 0 && verified == copied);
        assert (phases.size == 5 && phases[0] == ToolStorage.RelocationPhase.COPYING &&
            phases[1] == ToolStorage.RelocationPhase.VERIFYING && phases[2] == ToolStorage.RelocationPhase.CHECKING_SOURCE &&
            phases[3] == ToolStorage.RelocationPhase.SWITCHING && phases[4] == ToolStorage.RelocationPhase.COMMITTED);
        assert (ToolStorageFiles.link_target (source) == item.destination);
    }

    private async void test_storage_preview_recovery (string root) throws Error {
        var storage = storage_fixture (root);
        var parent = Path.build_filename (root, "launcher");
        ToolStorageFiles.mkdir (parent);
        var launcher = new Launcher ("Fixture", Launcher.InstallationTypes.SYSTEM, "", { parent }, "launcher");
        var group = new Group ("DXVK", "", "/dxvk", launcher, "dxvk");
        launcher.groups = { group };
        var definition = new ProviderRegistry ().get_by_id ("dxvk-doitsujin");
        assert (definition != null);
        var archive = fixture_archive_named (root, "direct-manifest-runner.zip.base64");
        var asset = new Models.Assets.Asset ("fixture.zip", "https://fixtures.invalid/nightly.zip");
        var nightly = new Release ("fixture-commit", "", "", asset, "", null, "12345", "fixture-commit",
            Release.Kind.GENERIC, "", true);
        nightly.variants.add (new Models.Variant ("standard", "Default", "", true, asset.download_url, null, asset));
        var stable_source = new FixtureLatestSource () {
            release = new Release ("v1", "", "", asset, "", null, "1", "v1")
        };
        var preview_source = new FixtureLatestSource () { release = nightly };
        var tool = new Models.Tools.ProviderTool.with_catalog (
            definition, stable_source, group, definition.get_install_layout ("default"), preview_source);
        group.tools = new Gee.LinkedList<Tool> ();
        group.tools.add (tool);
        var collections = bind_storage (storage, { tool });
        var collection = collections[0];
        var drive = Path.build_filename (root, "external");
        ToolStorageFiles.mkdir (drive);
        storage.set_preferred_folder (drive);
        var job = new FixtureJob.for_release (tool, nightly, archive);
        assert ((yield job.install ()) == ReturnCode.RUNNER_INSTALLED);
        assert (FileUtils.rename (drive, drive + "-offline") == 0);

        storage.set_preferred_folder (null);
        var review = yield storage.review (collections, storage.default_folder);
        assert (review.size == 1 && review[0].unavailable);
        yield storage.relocate (review[0], false, true, InstallationService.instance);
        var catalog = tool.release_catalog;
        assert (catalog.releases.is_empty && catalog.preview_catalog.releases.is_empty);
        var results = yield storage.reinstall (collection, InstallationService.instance, new Cancellable ());
        assert (results.length == 1 && FileUtils.test (job.install_location, FileTest.IS_DIR));
        assert (Utils.Metadata.load (job.install_location).release_id == "12345");
        assert (catalog.releases.is_empty && catalog.preview_catalog.releases.is_empty);
    }

    private async void test_storage_archive (string root) throws Error {
        var storage = storage_fixture (root);
        var first = storage_runner (Path.build_filename (root, "first"), "first");
        var second = storage_runner (Path.build_filename (root, "second"), "second");
        var collections = bind_storage (storage, { first, second });
        var first_path = Path.build_filename (collections[0].root, "First build");
        var second_path = Path.build_filename (collections[1].root, "Second build");
        var archive = fixture_archive (root);
        var a = new FixtureJob (first, first_path, archive);
        var b = new FixtureJob (second, second_path, archive);
        var lease = storage.lock (true);
        assert ((yield a.install ()) == ReturnCode.OPERATION_IN_PROGRESS);
        assert (a.download_calls == 0);
        lease.release ();
        assert ((yield a.install ()) == ReturnCode.RUNNER_INSTALLED);
        assert ((yield b.install ()) == ReturnCode.RUNNER_INSTALLED);
        assert (a.download_calls == 1 && b.download_calls == 0);
        var a_file = Path.build_filename (first_path, "marker.txt");
        var b_file = Path.build_filename (second_path, "marker.txt");
        assert (ToolStorageFiles.identity (a_file) != ToolStorageFiles.identity (b_file));
        string original;
        FileUtils.get_contents (a_file, out original);
        FileUtils.set_contents (b_file, "changed");
        string content;
        FileUtils.get_contents (a_file, out content);
        assert (content == original);
        assert (Utils.Metadata.load (first_path).tool_id == first.id);
        assert (Utils.Metadata.load (second_path).tool_id == second.id);
        assert ((yield b.remove (false)) == ReturnCode.RUNNER_REMOVED);
        assert (FileUtils.test (a_file, FileTest.IS_REGULAR));
    }

    private void test_storage_digest () {
        var root = temporary_directory ();
        try {
            var path = Path.build_filename (root, "binary");
            foreach (var size in new int[] { 0, 1, 131071, 131072, 131073, 350000 }) {
                var bytes = new uint8[size];
                for (int i = 0; i < size; i++)
                    bytes[i] = (uint8) (i * 17);
                FileUtils.set_data (path, bytes);
                assert (ToolStorageFiles.digest (path) == Checksum.compute_for_data (ChecksumType.SHA256, bytes));
            }
            var cancel = new Cancellable ();
            cancel.cancel ();
            try {
                ToolStorageFiles.digest (path, cancel);
                assert_not_reached ();
            } catch (IOError.CANCELLED e) {
            }
        } catch (Error e) {
            Test.message ("%s", e.message);
            assert_not_reached ();
        }
        assert (delete_directory (root));
    }

    private void test_clone_payload () {
        var root = temporary_directory ();
        try {
            var source = Path.build_filename (root, "source");
            var destination = Path.build_filename (root, "destination");
            ToolStorageFiles.mkdir (source);
            ToolStorageFiles.mkdir (destination);
            var original = Path.build_filename (source, "payload");
            var staged = Path.build_filename (destination, "payload");
            FileUtils.set_contents (original, "hello");
            FileUtils.set_contents (staged, "hello");
            assert (Posix.chmod (staged, 0751) == 0);
            assert (Posix.symlink ("payload", Path.build_filename (source, "link")) == 0);
            assert (Posix.symlink ("payload", Path.build_filename (destination, "link")) == 0);
            var before = ToolStorageFiles.identity (staged);
            int attempted = 0;
            ToolStorageFiles.deduplicate (source, destination, new Cancellable (), (output, input) => {
                attempted++;
                return false;
            });
            assert (attempted == 1 && ToolStorageFiles.identity (staged) == before);
            ToolStorageFiles.deduplicate (source, destination, new Cancellable (), (output, input) => {
                attempted++;
                // Inject success with the clone contract of independent bytes.
                uint8[] buffer = new uint8[5];
                return Posix.read (input, buffer, 5) == 5 && Posix.write (output, buffer, 5) == 5;
            });
            assert (attempted == 2 && ToolStorageFiles.identity (staged) != before);
            assert (ToolStorageFiles.identity (staged) != ToolStorageFiles.identity (original));
            var native_clone = false;
            ToolStorageFiles.deduplicate (source, destination, new Cancellable (), (output, input) => {
                native_clone = ToolStorageFiles.reflink (output, input);
                return native_clone;
            });
            Test.message ("Filesystem reflink support: %s", native_clone.to_string ());
            assert (ToolStorageFiles.link_target (Path.build_filename (destination, "link")) == "payload");
            Posix.Stat info;
            assert (Posix.stat (staged, out info) == 0 && (info.st_mode & 0777) == 0751);
            FileUtils.set_contents (staged, "other");
            assert (ToolStorageFiles.digest (original) == Checksum.compute_for_string (ChecksumType.SHA256, "hello"));
        } catch (Error e) {
            Test.message ("%s", e.message);
            assert_not_reached ();
        }
        assert (delete_directory (root));
    }

    private void test_storage_cross_process () {
        var root = temporary_directory ();
        try {
            var storage = storage_fixture (root);
            var lease = storage.lock (false);
            Environment.set_variable ("PROTONPLUS_TEST_STORAGE_LOCK", root, true);
            Test.trap_subprocess ("/tool-storage/subprocess/lock", 5 * TimeSpan.SECOND, 0);
            Test.trap_assert_passed ();
            Environment.unset_variable ("PROTONPLUS_TEST_STORAGE_LOCK");
            lease.release ();
            storage.lock (true).release ();
        } catch (Error e) {
            Test.message ("%s", e.message);
            assert_not_reached ();
        }
        assert (delete_directory (root));
    }

    private void storage_lock_subprocess () {
        if (!Test.subprocess ())
            return;
        var root = Environment.get_variable ("PROTONPLUS_TEST_STORAGE_LOCK");
        assert (root != null);
        try {
            storage_fixture ((!) root).lock (true);
            assert_not_reached ();
        } catch (IOError.BUSY e) {
        } catch (Error e) {
            assert_not_reached ();
        }
    }

    private string temporary_directory () {
        try { return DirUtils.make_tmp ("protonplus-installer-transaction-test-XXXXXX"); }
        catch (FileError e) { critical ("Could not create test directory: %s", e.message); assert_not_reached (); }
    }
    private string fixture_archive (string root) {
        return fixture_archive_named (root, "runner.zip.base64");
    }
    private string fixture_archive_named (string root, string fixture_name) {
        var encoded = ProtonPlus.Utils.Filesystem.get_file_content (
            Path.build_filename ("fixtures", "archives", fixture_name)
        ).strip ();
        var path = Path.build_filename (root, fixture_name.replace (".base64", ""));
        try { FileUtils.set_data (path, Base64.decode (encoded)); }
        catch (FileError e) { critical ("Could not write archive fixture: %s", e.message); assert_not_reached (); }
        return path;
    }
    private string nested_fixture_archive (string root) {
        var encoded = ProtonPlus.Utils.Filesystem.get_file_content (Path.build_filename ("fixtures", "archives", "nested-runner.zip.base64")).strip ();
        var path = Path.build_filename (root, "nested-runner.zip");
        try { FileUtils.set_data (path, Base64.decode (encoded)); }
        catch (FileError e) { critical ("Could not write nested archive fixture: %s", e.message); assert_not_reached (); }
        return path;
    }
    private Models.Tools.ProviderTool runner (
        string root,
        ArchiveInstallRequirement archive_install_requirement = ArchiveInstallRequirement.STANDARD,
        Launcher? target_launcher = null,
        ReleaseSource? release_source = null
    ) {
        assert (ProtonPlus.Utils.Filesystem.create_directory (root));
        Launcher launcher;
        if (target_launcher == null)
            launcher = new Launcher ("Test", Launcher.InstallationTypes.SYSTEM, "", { root });
        else
            launcher = (!) target_launcher;
        var group = new Group ("Test", "", "", launcher);
        ProviderDefinition? definition = new ProviderRegistry ().get_by_id ("proton-ge");
        if (archive_install_requirement == ArchiveInstallRequirement.NESTED_ARCHIVE) {
            definition = new ProviderDefinition (new ProviderConfig () {
                category = Category.PROTON,
                source_type = SourceType.GITHUB,
                provider_id = "nested-fixture",
                title = "Fixture Runner",
                description = "",
                endpoint = "https://example.test/releases",
                repository_url = "https://example.test/source",
                sort_priority = 1,
                variants = { new VariantDefinition ("standard", "default", "$release_name", true) },
                install_layouts = { InstallLayout.template ("default", "$release_name") },
                archive_install_requirement = archive_install_requirement
            });
        }
        assert (definition != null);
        var value = release_source == null ? ProviderCatalog.create_tool ((!) definition, group)
            : new Models.Tools.ProviderTool.with_catalog ((!) definition, release_source, group,
                definition.get_install_layout ("default"));
        assert (value != null);
        return (!) value;
    }
    private Models.Tools.ProviderTool runner_for_definition (
        string root, ProviderDefinition definition, ReleaseSource? source = null
    ) {
        assert (ProtonPlus.Utils.Filesystem.create_directory (root));
        var installation_type = Launcher.InstallationTypes.SYSTEM;
        var discovery = new SteamCompatibilityToolDiscovery (
            installation_type, false, Path.build_filename (root, "system-tools")
        );
        var launcher = new Models.Launchers.Steam (installation_type, null, discovery);
        launcher.directory = root;
        var group = new Group ("Test", "", "/compatibilitytools.d", launcher, "proton");
        var value = source == null
            ? ProviderCatalog.create_tool (definition, group)
            : new Models.Tools.ProviderTool.with_catalog (definition, source, group, definition.get_install_layout ("steam"));
        assert (value != null);
        group.tools = new Gee.LinkedList<Tool> ();
        group.tools.add ((!) value);
        return (!) value;
    }
    private ReturnCode install (FixtureJob job, bool replacement = false) {
        var loop = new MainLoop (); ReturnCode code = ReturnCode.FILESYSTEM_ERROR;
        if (replacement) job.install_replacement.begin ((obj, res) => { code = job.install_replacement.end (res); loop.quit (); });
        else job.install.begin ((obj, res) => { code = job.install.end (res); loop.quit (); });
        loop.run (); return code;
    }
    private ReturnCode install_for_update (FixtureJob job) {
        var loop = new MainLoop (); ReturnCode code = ReturnCode.FILESYSTEM_ERROR;
        ProtonPlus.Services.InstallationService.instance.install_for_update.begin (job, (obj, res) => {
            code = ProtonPlus.Services.InstallationService.instance.install_for_update.end (res);
            loop.quit ();
        });
        loop.run (); return code;
    }
    private ReturnCode remove (ProtonPlus.Services.InstallJob job) {
        var loop = new MainLoop (); ReturnCode code = ReturnCode.FILESYSTEM_ERROR;
        job.remove.begin (false, (obj, res) => { code = job.remove.end (res); loop.quit (); });
        loop.run (); return code;
    }
    private bool delete_directory (string path) {
        var loop = new MainLoop (); var deleted = false;
        ProtonPlus.Utils.Filesystem.delete_directory.begin (path, (obj, res) => { deleted = ProtonPlus.Utils.Filesystem.delete_directory.end (res); loop.quit (); });
        loop.run (); return deleted;
    }
    private void no_entries (string directory, string prefix) {
        try { var entries = Dir.open (directory); string? name; while ((name = entries.read_name ()) != null) assert (!name.has_prefix (prefix)); }
        catch (FileError e) { critical ("Could not inspect temporary directory: %s", e.message); assert_not_reached (); }
    }
    private void prepare (out string root, out string cache, out string tools, out string location) {
        root = temporary_directory (); cache = Path.build_filename (root, "cache"); tools = Path.build_filename (root, "tools"); location = Path.build_filename (tools, "Fixture Runner");
        Globals.CACHE_PATH = cache; assert (ProtonPlus.Utils.Filesystem.create_directory (cache));
        InstallationService.instance.configure_compatibility_process_guard (
            new CompatibilityProcessGuard (new EmptyCompatibilityProcessQuery ())
        );
    }
    private string archive_cache_path (string cache, InstallJob job) {
        return ArchiveWorkflowSupport.get_cache_archive_path (
            cache, job.tool.provider_id, job.release, job.selected_asset.download_url, ".zip");
    }
    private string file_sha256 (string path) {
        try {
            uint8[] contents;
            FileUtils.get_data (path, out contents);
            return Checksum.compute_for_data (ChecksumType.SHA256, contents);
        } catch (FileError e) {
            critical ("Could not checksum archive fixture: %s", e.message);
            assert_not_reached ();
        }
    }
    private void test_stages_promotes_and_writes_metadata () {
        string root, cache, tools, location; prepare (out root, out cache, out tools, out location);
        var target = runner (tools); var job = new FixtureJob (target, location, fixture_archive (root));
        assert (install (job) == ReturnCode.RUNNER_INSTALLED);
        assert (ProtonPlus.Utils.Filesystem.get_file_content (Path.build_filename (location, "marker.txt")) == "new runner\n");
        var metadata = ProtonPlus.Utils.Metadata.load (location);
        assert (metadata.tool_id == target.id); assert (metadata.release_id == "fixture-release-id"); assert (metadata.tag == "fixture-tag");
        assert (metadata.install_mode == "versioned");
        assert (job.is_finished && job.install_success);
        assert (ProtonPlus.Utils.DownloadManager.instance.active_downloads.size == 0);
        no_entries (cache, ".protonplus-install-"); no_entries (tools, ".protonplus-stage-"); assert (delete_directory (root));
    }
    private void test_canceled_download_cleans_workspace () {
        string root, cache, tools, location; prepare (out root, out cache, out tools, out location);
        var job = new FixtureJob (runner (tools), location, fixture_archive (root), true);
        assert (install (job) == ReturnCode.DOWNLOAD_FAILED); assert (job.canceled); assert (job.is_finished && !job.install_success); assert (job.state == ProtonPlus.Services.InstallJob.State.NOT_INSTALLED); assert (ProtonPlus.Utils.DownloadManager.instance.active_downloads.size == 0); assert (!FileUtils.test (location, FileTest.EXISTS)); no_entries (cache, ".protonplus-install-"); assert (delete_directory (root));
        foreach (var failure in ProtonPlus.Utils.DownloadManager.instance.recent_failures)
            assert (failure.release_title != job.displayed_title || failure.message != "Download canceled");
    }

    private bool retry_download (DownloadFailure failure) {
        var loop = new MainLoop ();
        var accepted = false;
        var service = InstallationService.instance;
        service.retry_download.begin (failure, (obj, result) => {
            accepted = service.retry_download.end (result);
            loop.quit ();
        });
        loop.run ();
        return accepted;
    }

    private void test_download_failure_retained_and_retried () {
        string root, cache, tools, location;
        prepare (out root, out cache, out tools, out location);
        var manager = ProtonPlus.Utils.DownloadManager.instance;
        var job = new FixtureJob (runner (tools), location, fixture_archive (root));
        job.fail_download = true;
        assert (install (job) == ReturnCode.DOWNLOAD_FAILED);
        assert (manager.active_downloads.is_empty);
        var failure = manager.recent_failures.first ();
        assert (failure.step == InstallJob.Step.DOWNLOADING);
        assert (failure.code == ReturnCode.DOWNLOAD_FAILED && !failure.is_update && failure.retry_supported);
        assert (failure.copy_details ().contains ("Fixture connection interrupted"));

        job.fail_download = false;
        assert (ProtonPlus.Utils.Filesystem.create_directory (location));
        assert (!retry_download (failure));
        assert (job.download_calls == 1);
        assert (delete_directory (location));
        assert (retry_download (failure));
        assert (job.download_calls == 2 && job.is_finished && job.install_success);
        assert (!manager.recent_failures.contains (failure));
        assert (failure.message == "Fixture connection interrupted");
        assert (FileUtils.test (Path.build_filename (location, "marker.txt"), FileTest.IS_REGULAR));
        assert (delete_directory (root));
    }
    private void test_failed_promotion_restores_previous_installation () {
        string root, cache, tools, location; prepare (out root, out cache, out tools, out location);
        assert (ProtonPlus.Utils.Filesystem.create_directory (location)); ProtonPlus.Utils.Filesystem.create_file (Path.build_filename (location, "marker.txt"), "previous runner\n");
        var job = new FixtureJob (runner (tools), location, fixture_archive (root), false, true);
        assert (install (job, true) == ReturnCode.FILESYSTEM_ERROR); assert (ProtonPlus.Utils.Filesystem.get_file_content (Path.build_filename (location, "marker.txt")) == "previous runner\n");
        assert (job.is_finished && !job.install_success); assert (ProtonPlus.Utils.DownloadManager.instance.active_downloads.size == 0); no_entries (tools, ".protonplus-previous-"); assert (delete_directory (root));
    }

    private void test_duplicate_is_rejected_before_workflow () {
        string root, cache, tools, location; prepare (out root, out cache, out tools, out location);
        var job = new FixtureJob (runner (tools), location, fixture_archive (root));
        var manager = ProtonPlus.Utils.DownloadManager.instance;
        manager.add_download (job);
        assert (install (job) == ReturnCode.OPERATION_IN_PROGRESS);
        assert (job.download_calls == 0);
        manager.remove_download (job);
        assert (delete_directory (root));
    }

    private void test_incompatible_variant_stops_before_download () {
        string root, cache, tools, location; prepare (out root, out cache, out tools, out location);
        var job = new FixtureJob (runner (tools), location, "not-used.zip");
        job.release.variants.add (new ProtonPlus.Models.Variant (
            "v3", "x86_64_v3", "", true, "https://fixtures.invalid/v3.zip",
            VariantCompatibility.for_x86_64_level (X86_64Level.V3)
        ));
        job.set_selected_variant ("x86_64_v3", null, "v3");
        var previous_capabilities = Globals.CPU_CAPABILITIES;
        Globals.CPU_CAPABILITIES = new CpuCapabilities (CpuArchitecture.X86_64, X86_64Level.V2);
        assert (install (job) == ReturnCode.INCOMPATIBLE_VARIANT);
        assert (job.download_calls == 0);
        assert (ProtonPlus.Utils.DownloadManager.instance.active_downloads.size == 0);
        assert (!FileUtils.test (location, FileTest.EXISTS));
        Globals.CPU_CAPABILITIES = previous_capabilities;
        assert (delete_directory (root));
    }

    private void test_aarch64_host_installs_x86_64_variant () {
        string root, cache, tools, location; prepare (out root, out cache, out tools, out location);
        var archive = fixture_archive (root);
        var job = new FixtureJob (runner (tools), location, archive);
        job.release.variants.add (new ProtonPlus.Models.Variant (
            "x86-64", "x86_64", "", false, "https://fixtures.invalid/runner.zip",
            VariantCompatibility.for_x86_64_level (X86_64Level.BASELINE)
        ));
        job.set_selected_variant ("x86_64", null, "x86-64");
        var previous_capabilities = Globals.CPU_CAPABILITIES;
        Globals.CPU_CAPABILITIES = new CpuCapabilities (CpuArchitecture.AARCH64);
        assert (install (job) == ReturnCode.RUNNER_INSTALLED);
        assert (job.download_calls == 1);
        assert (FileUtils.test (location, FileTest.IS_DIR));
        Globals.CPU_CAPABILITIES = previous_capabilities;
        assert (delete_directory (root));
    }

    private void test_x86_64_host_rejects_aarch64_variant () {
        string root, cache, tools, location; prepare (out root, out cache, out tools, out location);
        var job = new FixtureJob (runner (tools), location, "not-used.zip");
        job.release.variants.add (new ProtonPlus.Models.Variant (
            "aarch64", "aarch64", "", false, "https://fixtures.invalid/aarch64.zip",
            VariantCompatibility.for_architecture (CpuArchitecture.AARCH64)
        ));
        job.set_selected_variant ("aarch64", null, "aarch64");
        var previous_capabilities = Globals.CPU_CAPABILITIES;
        Globals.CPU_CAPABILITIES = new CpuCapabilities (CpuArchitecture.X86_64, X86_64Level.V4);
        assert (install (job) == ReturnCode.INCOMPATIBLE_VARIANT);
        assert (job.download_calls == 0);
        assert (!FileUtils.test (location, FileTest.EXISTS));
        Globals.CPU_CAPABILITIES = previous_capabilities;
        assert (delete_directory (root));
    }

    private void test_aarch64_host_defaults_to_native_variant () {
        string root, cache, tools, location; prepare (out root, out cache, out tools, out location);
        var archive = fixture_archive (root);
        var job = new FixtureJob (runner (tools), location, archive);
        job.release.variants.add (new ProtonPlus.Models.Variant (
            "x86-64", "x86_64", "", true, "https://fixtures.invalid/runner.zip",
            VariantCompatibility.for_x86_64_level (X86_64Level.BASELINE)
        ));
        job.release.variants.add (new ProtonPlus.Models.Variant (
            "aarch64", "aarch64", "", false, "https://fixtures.invalid/runner.zip",
            VariantCompatibility.for_aarch64_level (Aarch64Level.V8_1)
        ));
        var previous_capabilities = Globals.CPU_CAPABILITIES;
        Globals.CPU_CAPABILITIES = new CpuCapabilities (
            CpuArchitecture.AARCH64, X86_64Level.UNKNOWN, Aarch64Level.V8_1
        );
        assert (install (job) == ReturnCode.RUNNER_INSTALLED);
        assert (job.selected_variant_id == "aarch64");
        assert (job.download_calls == 1);
        Globals.CPU_CAPABILITIES = previous_capabilities;
        assert (delete_directory (root));
    }

    private void test_armv8_host_rejects_armv8_1_variant () {
        string root, cache, tools, location; prepare (out root, out cache, out tools, out location);
        var job = new FixtureJob (runner (tools), location, "not-used.zip");
        job.release.variants.add (new ProtonPlus.Models.Variant (
            "aarch64", "aarch64", "", false, "https://fixtures.invalid/aarch64.zip",
            VariantCompatibility.for_aarch64_level (Aarch64Level.V8_1)
        ));
        job.set_selected_variant ("aarch64", null, "aarch64");
        var previous_capabilities = Globals.CPU_CAPABILITIES;
        Globals.CPU_CAPABILITIES = new CpuCapabilities (CpuArchitecture.AARCH64);
        assert (install (job) == ReturnCode.INCOMPATIBLE_VARIANT);
        assert (job.download_calls == 0);
        assert (!FileUtils.test (location, FileTest.EXISTS));
        Globals.CPU_CAPABILITIES = previous_capabilities;
        assert (delete_directory (root));
    }

    private void test_current_provider_requirement_overrides_stale_release_cache () {
        string root, cache, tools, location; prepare (out root, out cache, out tools, out location);
        var job = new FixtureJob (runner (tools), location, "not-used.zip");
        job.release.variants.add (new ProtonPlus.Models.Variant (
            "aarch64", "aarch64", "", false, "https://fixtures.invalid/aarch64.zip",
            VariantCompatibility.for_architecture (CpuArchitecture.AARCH64)
        ));
        job.set_selected_variant ("aarch64", null, "aarch64");
        var previous_capabilities = Globals.CPU_CAPABILITIES;
        Globals.CPU_CAPABILITIES = new CpuCapabilities (CpuArchitecture.AARCH64);
        assert (install (job) == ReturnCode.INCOMPATIBLE_VARIANT);
        assert (job.download_calls == 0);
        assert (!FileUtils.test (location, FileTest.EXISTS));
        Globals.CPU_CAPABILITIES = previous_capabilities;
        assert (delete_directory (root));
    }

    private void test_incompatible_variant_stops_update_install () {
        string root, cache, tools, location; prepare (out root, out cache, out tools, out location);
        var job = new FixtureJob (runner (tools), location, "not-used.zip", false, false,
            ProtonPlus.Services.InstallJob.Mode.LATEST);
        job.release.variants.add (new ProtonPlus.Models.Variant (
            "v3", "x86_64_v3", "", false, "https://fixtures.invalid/v3.zip",
            VariantCompatibility.for_x86_64_level (X86_64Level.V3)
        ));
        job.set_selected_variant ("x86_64_v3", null, "v3");
        var previous_capabilities = Globals.CPU_CAPABILITIES;
        Globals.CPU_CAPABILITIES = new CpuCapabilities (CpuArchitecture.X86_64, X86_64Level.V2);
        assert (install_for_update (job) == ReturnCode.INCOMPATIBLE_VARIANT);
        assert (job.download_calls == 0);
        assert (ProtonPlus.Utils.DownloadManager.instance.active_downloads.size == 0);
        Globals.CPU_CAPABILITIES = previous_capabilities;
        assert (delete_directory (root));
    }

    private void test_records_completed_steam_workflow_and_persistence_failure () {
        string root, cache, tools, location; prepare (out root, out cache, out tools, out location);
        var recorder = new RecordingRestartChange ();
        InstallationService.instance.configure_steam_change_recorder (recorder);
        var launcher = new RestartTargetLauncher (root);
        var job = new FixtureJob (runner (tools, ArchiveInstallRequirement.STANDARD, launcher), location, fixture_archive (root));
        assert (install (job) == ReturnCode.RUNNER_INSTALLED);
        assert (recorder.calls == 1);
        assert (recorder.last_receipt.kind == SteamChangeKind.COMPATIBILITY_TOOL_INSTALLED);
        assert (recorder.last_receipt.resource_key == Filename.canonicalize (location, null));
        assert (job.has_steam_restart_record_result);

        var replacement = new FixtureJob (runner (Path.build_filename (root, "tools-two"), ArchiveInstallRequirement.STANDARD, launcher),
            Path.build_filename (root, "tools-two", "Fixture Runner"), fixture_archive (root));
        assert (install (replacement, true) == ReturnCode.RUNNER_INSTALLED);
        assert (recorder.calls == 2);
        assert (recorder.last_receipt.kind == SteamChangeKind.COMPATIBILITY_TOOL_UPDATED_OR_REPLACED);
        /* The workflow reports its completed update after install_for_update;
         * a duplicate internal callback must not create another receipt. */
        InstallationService.instance.record_completed_update (replacement);
        assert (recorder.calls == 2);

        assert (remove (replacement) == ReturnCode.RUNNER_REMOVED);
        assert (recorder.calls == 3);
        assert (recorder.last_receipt.kind == SteamChangeKind.COMPATIBILITY_TOOL_REMOVED);

        var no_op = new FixtureJob (runner (Path.build_filename (root, "tools-three"), ArchiveInstallRequirement.STANDARD, launcher),
            Path.build_filename (root, "tools-three", "Fixture Runner"), fixture_archive (root));
        assert (remove (no_op) == ReturnCode.RUNNER_REMOVED);
        assert (recorder.calls == 3);

        recorder.next_result = SteamRestartRecordResult.PERSISTENCE_FAILED;
        var persistence = new FixtureJob (runner (Path.build_filename (root, "tools-four"), ArchiveInstallRequirement.STANDARD, launcher),
            Path.build_filename (root, "tools-four", "Fixture Runner"), fixture_archive (root));
        assert (install (persistence) == ReturnCode.RUNNER_INSTALLED);
        assert (recorder.calls == 4);
        assert (persistence.steam_restart_warning != null);
        assert (FileUtils.test (persistence.install_location, FileTest.IS_DIR));

        recorder.next_result = SteamRestartRecordResult.ADDED;
        var cancel_cache = Path.build_filename (root, "cancel-cache");
        assert (ProtonPlus.Utils.Filesystem.create_directory (cancel_cache));
        Globals.CACHE_PATH = cancel_cache;
        var cancelled = new FixtureJob (runner (Path.build_filename (root, "tools-five"), ArchiveInstallRequirement.STANDARD, launcher),
            Path.build_filename (root, "tools-five", "Fixture Runner"), fixture_archive (root), true);
        assert (install (cancelled) != ReturnCode.RUNNER_INSTALLED);
        assert (cancelled.canceled);
        assert (recorder.calls == 4);

        var failed = new FixtureJob (runner (Path.build_filename (root, "tools-six"), ArchiveInstallRequirement.STANDARD, launcher),
            Path.build_filename (root, "tools-six", "Fixture Runner"), fixture_archive (root), false, true);
        assert (install (failed) == ReturnCode.FILESYSTEM_ERROR);
        assert (recorder.calls == 4);

        var incompatible = new FixtureJob (runner (Path.build_filename (root, "tools-seven"), ArchiveInstallRequirement.STANDARD, launcher),
            Path.build_filename (root, "tools-seven", "Fixture Runner"), "not-used.zip");
        incompatible.release.variants.add (new Models.Variant (
            "v3", "x86_64_v3", "", true, "https://fixtures.invalid/v3.zip",
            VariantCompatibility.for_x86_64_level (X86_64Level.V3)
        ));
        incompatible.set_selected_variant ("x86_64_v3", null, "v3");
        var original_capabilities = Globals.CPU_CAPABILITIES;
        Globals.CPU_CAPABILITIES = new CpuCapabilities (CpuArchitecture.X86_64, X86_64Level.V2);
        assert (install (incompatible) == ReturnCode.INCOMPATIBLE_VARIANT);
        Globals.CPU_CAPABILITIES = original_capabilities;
        assert (recorder.calls == 4);

        /* A later transaction may record independently after the per-job
         * duplicate guard has finished its operation. */
        recorder.next_result = SteamRestartRecordResult.PERSISTENCE_FAILED;
        var second_persistence = new FixtureJob (runner (Path.build_filename (root, "tools-eight"), ArchiveInstallRequirement.STANDARD, launcher),
            Path.build_filename (root, "tools-eight", "Fixture Runner"), fixture_archive (root));
        assert (install (second_persistence) == ReturnCode.RUNNER_INSTALLED);
        assert (recorder.calls == 5);
        assert (second_persistence.steam_restart_warning != null);
        InstallationService.reset_lifecycle_configuration_for_tests ();
        assert (delete_directory (root));
    }

    private CompatibilityProcessInspectionResult active_process_at (string location) {
        var argv = new Gee.ArrayList<string> ();
        var executable = Path.build_filename (location, "files", "bin", "wine64-preloader");
        argv.add (executable);
        argv.add ("/games/GAME.EXE");
        var processes = new Gee.ArrayList<CompatibilityProcessRecord> ();
        processes.add (new CompatibilityProcessRecord (4242, executable, argv));
        return CompatibilityProcessInspectionResult.clear (processes);
    }

    private void assert_final_install_rejection (bool unknown) {
        string root, cache, tools, location;
        prepare (out root, out cache, out tools, out location);
        assert (ProtonPlus.Utils.Filesystem.create_directory (location));
        ProtonPlus.Utils.Filesystem.create_file (
            Path.build_filename (location, "marker.txt"), "previous runner\n"
        );
        var launcher = new RestartTargetLauncher (root);
        var recorder = new RecordingRestartChange ();
        var query = new SequentialProcessQuery (
            CompatibilityProcessInspectionResult.clear (),
            unknown
                ? CompatibilityProcessInspectionResult.unknown ("fixture final inspection failure")
                : active_process_at (location)
        );
        InstallationService.instance.configure_compatibility_process_guard (
            new CompatibilityProcessGuard (query)
        );
        InstallationService.instance.configure_steam_change_recorder (recorder);
        var history_events = 0;
        var history_handler = ProtonPlus.Utils.DownloadManager.instance.download_finished.connect (
            (finished_job, success) => { history_events++; }
        );
        var job = new FixtureJob (
            runner (tools, ArchiveInstallRequirement.STANDARD, launcher),
            location,
            fixture_archive (root)
        );

        var expected = unknown ? ReturnCode.PROCESS_INSPECTION_FAILED : ReturnCode.RUNNERS_IN_USE;
        assert (install (job, true) == expected);
        assert (query.calls == 2);
        assert (job.download_calls == 1);
        assert (ProtonPlus.Utils.Filesystem.get_file_content (
            Path.build_filename (location, "marker.txt")
        ) == "previous runner\n");
        assert (history_events == 0);
        assert (recorder.calls == 0);
        assert (ProtonPlus.Utils.DownloadManager.instance.active_downloads.size == 0);
        no_entries (tools, ".protonplus-stage-");
        no_entries (tools, ".protonplus-previous-");
        no_entries (cache, ".protonplus-install-");

        ProtonPlus.Utils.DownloadManager.instance.disconnect (history_handler);
        InstallationService.reset_lifecycle_configuration_for_tests ();
        assert (delete_directory (root));
    }

    private void test_final_active_check_preserves_original_and_cleans_staging () {
        assert_final_install_rejection (false);
    }

    private void test_final_unknown_check_preserves_original_and_cleans_staging () {
        assert_final_install_rejection (true);
    }

    private void test_final_removal_check_preserves_original () {
        string root, cache, tools, location;
        prepare (out root, out cache, out tools, out location);
        assert (ProtonPlus.Utils.Filesystem.create_directory (location));
        ProtonPlus.Utils.Filesystem.create_file (
            Path.build_filename (location, "marker.txt"), "previous runner\n"
        );
        var launcher = new RestartTargetLauncher (root);
        var recorder = new RecordingRestartChange ();
        var query = new SequentialProcessQuery (
            CompatibilityProcessInspectionResult.clear (), active_process_at (location)
        );
        InstallationService.instance.configure_compatibility_process_guard (
            new CompatibilityProcessGuard (query)
        );
        InstallationService.instance.configure_steam_change_recorder (recorder);
        var job = new FixtureJob (
            runner (tools, ArchiveInstallRequirement.STANDARD, launcher),
            location,
            fixture_archive (root)
        );

        assert (remove (job) == ReturnCode.RUNNERS_IN_USE);
        assert (query.calls == 2);
        assert (FileUtils.test (location, FileTest.IS_DIR));
        assert (ProtonPlus.Utils.Filesystem.get_file_content (
            Path.build_filename (location, "marker.txt")
        ) == "previous runner\n");
        assert (recorder.calls == 0);

        InstallationService.reset_lifecycle_configuration_for_tests ();
        assert (delete_directory (root));
    }

    private void test_standard_removal_finalizes_common_lifecycle () {
        string root, cache, tools, location; prepare (out root, out cache, out tools, out location);
        assert (ProtonPlus.Utils.Filesystem.create_directory (location));
        var job = new FixtureJob (runner (tools), location, fixture_archive (root));
        assert (remove (job) == ReturnCode.RUNNER_REMOVED);
        assert (!FileUtils.test (location, FileTest.EXISTS));
        assert (job.state == ProtonPlus.Services.InstallJob.State.NOT_INSTALLED);
        assert (job.step == ProtonPlus.Services.InstallJob.Step.NOTHING);
        assert (ProtonPlus.Utils.DownloadManager.instance.active_downloads.size == 0);
        assert (delete_directory (root));
    }

    private void test_standard_finalization_uses_launcher_capabilities () {
        string root, cache, tools, location; prepare (out root, out cache, out tools, out location);
        var launcher = new RecordingLauncher ();
        var target = runner (tools, ArchiveInstallRequirement.STANDARD, launcher);
        var job = new ProtonPlus.Services.InstallJob (new Release (
            "Fixture Runner", "", "", new Models.Assets.Asset ("runner.zip", "https://fixtures.invalid/runner.zip"),
            "", 0, "fixture-release-id", "fixture-tag"
        ), target, ProtonPlus.Services.InstallJob.Mode.VERSIONED, location);
        var workflow = new ProtonPlus.Services.StandardArchiveWorkflow ();

        workflow.finalize_install_success (job);
        assert (launcher.registered_path == location);
        workflow.finalize_removal_success (job);
        assert (launcher.removed_path == location);
        assert (delete_directory (root));
    }

    private void test_operation_identity_prevents_duplicates () {
        var root = temporary_directory ();
        var target = runner (root);
        var release = new Release (
            "Same display title", "", "", new Models.Assets.Asset ("runner.zip", "https://fixtures.invalid/runner.zip"),
            "", 0, "release-one", "release-one"
        );
        release.variants.add (new ProtonPlus.Models.Variant ("default", "Default", "", true));
        release.variants.add (new ProtonPlus.Models.Variant ("alternate", "Alternate", "", false));

        var first = new ProtonPlus.Services.InstallJob (release, target);
        var same_target = new ProtonPlus.Services.InstallJob (release, target);
        var different_release = new ProtonPlus.Services.InstallJob (new Release (
            "Same display title", "", "", new Models.Assets.Asset ("runner.zip", "https://fixtures.invalid/runner.zip"),
            "", 0, "release-two", "release-two"
        ), target);
        different_release.release.variants.add (new ProtonPlus.Models.Variant ("default", "Default", "", true));
        var alternate = new ProtonPlus.Services.InstallJob (release, target);
        alternate.set_selected_variant ("Alternate", new Models.Assets.Asset ("alternate.zip", "https://fixtures.invalid/alternate.zip"));
        var latest_one = new ProtonPlus.Services.InstallJob (release, target, ProtonPlus.Services.InstallJob.Mode.LATEST);
        var latest_two = new ProtonPlus.Services.InstallJob (different_release.release, target, ProtonPlus.Services.InstallJob.Mode.LATEST);
        var steam_tinker_launch = new ProtonPlus.Services.InstallJob (release, target, ProtonPlus.Services.InstallJob.Mode.STEAM_TINKER_LAUNCH, null, root);
        var special_release = new Release (
            "Steam Tinker Launch", "", "", new Models.Assets.Asset ("stl.zip", "https://fixtures.invalid/stl.zip"),
            "", 0, "stl-release", "stl-release", Release.Kind.STEAM_TINKER_LAUNCH
        );
        var automatically_selected_stl = new ProtonPlus.Services.InstallJob (special_release, target, ProtonPlus.Services.InstallJob.Mode.VERSIONED, null, root);

        assert (first.steam_tinker_launch_context == null);
        assert (steam_tinker_launch.steam_tinker_launch_context != null);
        assert (automatically_selected_stl.steam_tinker_launch_context != null);
        assert (first.operation_id == same_target.operation_id);
        assert (first.operation_id != different_release.operation_id);
        assert (first.operation_id != alternate.operation_id);
        assert (latest_one.operation_id == latest_two.operation_id);
        assert (latest_one.operation_id != steam_tinker_launch.operation_id);

        var manager = ProtonPlus.Utils.DownloadManager.instance;
        assert (manager.active_downloads.size == 0);
        manager.add_download (first);
        manager.add_download (same_target);
        assert (manager.active_downloads.size == 1);
        assert (manager.is_downloading (same_target));
        assert (manager.get_active_download (same_target) == first);
        var other_directory = new InstallJob (first.release, first.tool, first.mode,
            Path.build_filename (root, "other-directory"));
        assert (other_directory.operation_id == first.operation_id);
        assert (!manager.is_downloading (other_directory));
        manager.add_download (other_directory);
        assert (manager.active_downloads.size == 2);
        manager.remove_download (other_directory);
        manager.remove_download (first);
        assert (manager.active_downloads.size == 0);

        assert (delete_directory (root));
    }

    private void test_nested_archive_requirement_extracts_nested_archive () {
        string root, cache, tools, location; prepare (out root, out cache, out tools, out location);
        var job = new FixtureJob (
            runner (tools, ArchiveInstallRequirement.NESTED_ARCHIVE), location, nested_fixture_archive (root)
        );
        assert (job.archive_install_requirement == ArchiveInstallRequirement.NESTED_ARCHIVE);
        assert (install (job) == ReturnCode.RUNNER_INSTALLED);
        assert (ProtonPlus.Utils.Filesystem.get_file_content (Path.build_filename (location, "marker.txt")) == "nested runner\n");
        assert (delete_directory (root));
    }

    private void test_nightly_flat_archives () {
        string root, cache, tools, unused_location;
        prepare (out root, out cache, out tools, out unused_location);
        var registry = new ProviderRegistry ();
        var commit = "c5a1e6355114b03cea7782f9eb14abd129e218e3";
        var launcher = new Launcher ("Lutris fixture", Launcher.InstallationTypes.SYSTEM, "", { tools }, "lutris");
        launcher.directory = tools;
        var stable_archive = fixture_archive (root);
        var archive_names = new string[] { "dxvk", "vkd3d-proton" };
        foreach (var name in archive_names) {
            var definition = registry.get_by_id (name == "dxvk" ? "dxvk-doitsujin" : name);
            var directory = "/runtime/" + (name == "dxvk" ? "dxvk" : "vkd3d");
            var group = new Group (name, "", directory, launcher);
            var tool = ProviderCatalog.create_tool (definition, group);
            group.tools = new Gee.LinkedList<Tool> ();
            group.tools.add (tool);
            var stable = provider_fixture_release (tool, "v2.0", name + "-stable");
            var stable_job = new FixtureJob.for_release (tool, stable, stable_archive, InstallJob.Mode.LATEST);
            assert (stable_job.archive_install_requirement == ArchiveInstallRequirement.STANDARD);
            assert (install (stable_job) == ReturnCode.RUNNER_INSTALLED);
            var archive = fixture_archive_named (root, name + "-nightly.zip.base64");
            var release = provider_fixture_release (tool, commit, name + "-run", true);
            var job = new FixtureJob.for_release (tool, release, archive);
            assert (job.archive_install_requirement == ArchiveInstallRequirement.FLAT_ARCHIVE);
            assert (install (job) == ReturnCode.RUNNER_INSTALLED);
            assert (job.install_location == Path.build_filename (tools, directory, name + "-nightly-" + commit));
            var dll = name == "dxvk" ? "d3d11.dll" : "d3d12.dll";
            var dir_32 = name == "dxvk" ? "x32" : "x86";
            foreach (var arch in new string[] { "x64", dir_32, "arm64x" })
                assert (FileUtils.test (Path.build_filename (job.install_location, arch, dll), FileTest.IS_REGULAR));
            var metadata = Utils.Metadata.load (job.install_location);
            assert (metadata.tag == commit && metadata.install_mode == "versioned");
            assert (metadata.provider_id == definition.provider_id && metadata.tool_id == tool.id);
            assert (Utils.Metadata.load (stable_job.install_location).install_mode == "latest");
            tool.release_catalog.preview_catalog.releases.add (release);
            group.refresh_installed_state ();
            var inventory = group.installed_tool_inventory;
            var installed = inventory.get_installation_for_path (job.install_location);
            assert (installed != null && inventory.find_installed_release (tool, installed) == release);
            assert (inventory.get_latest_installation (tool)?.path == stable_job.install_location);
            assert (Utils.Filesystem.get_file_content (Path.build_filename (job.install_location, "archive.zip")) ==
                    "workspace collision fixture");
        }
        assert (delete_directory (root));
    }

    private void test_invalid_download_is_not_cached () {
        string root, cache, tools, location;
        prepare (out root, out cache, out tools, out location);
        var invalid_archive = Path.build_filename (root, "invalid.zip");
        ProtonPlus.Utils.Filesystem.create_file (invalid_archive, "not an archive");
        var job = new FixtureJob (runner (tools), location, invalid_archive);
        var cache_path = archive_cache_path (cache, job);

        assert (install (job) == ReturnCode.EXTRACTION_FAILED);
        assert (job.download_calls == 1);
        assert (!FileUtils.test (cache_path, FileTest.EXISTS));
        assert (delete_directory (root));
    }

    private void test_extraction_failure_evicts_cached_archive () {
        string root, cache, tools, location;
        prepare (out root, out cache, out tools, out location);
        var fixture = fixture_archive (root);
        var first = new FixtureJob (runner (tools), location, fixture);
        var cache_path = archive_cache_path (cache, first);
        assert (ProtonPlus.Utils.Filesystem.create_directory (Path.get_dirname (cache_path)));
        ProtonPlus.Utils.Filesystem.create_file (cache_path, "truncated archive");

        assert (install (first) == ReturnCode.EXTRACTION_FAILED);
        assert (first.download_calls == 0);
        assert (!FileUtils.test (cache_path, FileTest.EXISTS));

        var retry = new FixtureJob (runner (Path.build_filename (root, "retry-tools")), location, fixture);
        assert (install (retry) == ReturnCode.RUNNER_INSTALLED);
        assert (retry.download_calls == 1);
        assert (FileUtils.test (cache_path, FileTest.IS_REGULAR));
        assert (delete_directory (root));
    }

    private void test_update_at_reused_url () {
        string root, cache, tools, location;
        prepare (out root, out cache, out tools, out location);
        var old_archive = fixture_archive (root);
        var replacement_dir = Path.build_filename (root, "replacement");
        assert (DirUtils.create (replacement_dir, 0700) == 0);
        var new_archive = Path.build_filename (replacement_dir, "runner.zip");
        assert (FileUtils.rename (fixture_archive_named (replacement_dir, "direct-manifest-runner.zip.base64"),
            new_archive) == 0);

        var source = new FixtureLatestSource ();
        var target = runner (tools, ArchiveInstallRequirement.STANDARD, null, source);
        var initial = new FixtureJob (target, location, old_archive, false, false,
            InstallJob.Mode.LATEST, 0, "", "v1", "old-release-id");
        assert (install (initial) == ReturnCode.RUNNER_INSTALLED);
        var marker = Path.build_filename (location, "marker.txt");
        assert (ProtonPlus.Utils.Filesystem.get_file_content (marker) == "new runner\n");

        var replacement = new FixtureJob (target, location, new_archive, false, false,
            InstallJob.Mode.LATEST, 0, "", "v1", "new-release-id");
        source.release = replacement.release;
        assert (replacement.selected_asset.download_url == initial.selected_asset.download_url);

        var loop = new MainLoop ();
        replacement.update.begin ((obj, response) => {
            assert (replacement.update.end (response) == ReturnCode.RUNNER_UPDATED);
            loop.quit ();
        });
        loop.run ();
        assert (replacement.download_calls == 1);
        assert (ProtonPlus.Utils.Filesystem.get_file_content (marker) == "direct runner\n");
        assert (ProtonPlus.Utils.Metadata.load (location).release_id == "new-release-id");
        assert (delete_directory (root));
    }

    private void contend_for_destination_subprocess () {
        var root = Environment.get_variable ("PROTONPLUS_TEST_RESERVATION_ROOT");
        assert (root != null);
        InstallationService.instance.configure_compatibility_process_guard (
            new CompatibilityProcessGuard (new EmptyCompatibilityProcessQuery ()));
        var alias = Path.build_filename (root, "alias");
        var source = new FixtureLatestSource ();
        var tool = runner (Path.build_filename (root, "tools"), ArchiveInstallRequirement.STANDARD, null, source);
        source.release = provider_fixture_release (tool, "v2", "reservation-v2");
        var path = Path.build_filename (alias, "Fixture Runner-aarch64");
        var job = new FixtureJob (tool, path, Path.build_filename (root, "runner.zip"),
            false, false, InstallJob.Mode.LATEST);
        assert (install (job) == ReturnCode.OPERATION_IN_PROGRESS);
        assert (install (job, true) == ReturnCode.OPERATION_IN_PROGRESS);
        assert (remove (job) == ReturnCode.OPERATION_IN_PROGRESS);
        var loop = new MainLoop ();
        job.update.begin ((obj, result) => {
            assert (job.update.end (result) == ReturnCode.OPERATION_IN_PROGRESS);
            loop.quit ();
        });
        loop.run ();

        var initial = new FixtureJob (tool, Path.build_filename (alias, "Fixture Runner"), "unused.zip");
        assert (remove (initial) == ReturnCode.OPERATION_IN_PROGRESS);
        var independent = new FixtureJob (tool, Path.build_filename (alias, "Independent Runner"), "unused.zip");
        assert (remove (independent) == ReturnCode.RUNNER_REMOVED);
        assert (!FileUtils.test (independent.install_location, FileTest.EXISTS));
    }

    private void test_cross_process_destination_reservation () {
        string root, cache, tools, location;
        prepare (out root, out cache, out tools, out location);
        var tool = runner (tools);
        assert (Posix.symlink (tools, Path.build_filename (root, "alias")) == 0);
        assert (DirUtils.create (Path.build_filename (tools, "Independent Runner"), 0700) == 0);
        var archive = fixture_archive (root);
        var asset = new Models.Assets.Asset ("runner.zip", "https://fixtures.invalid/runner.zip");
        var release = new Release ("Fixture Runner", "", "", asset, "");
        release.variants.add (new Models.Variant ("aarch64", "aarch64", "", false, asset.download_url,
            VariantCompatibility.for_aarch64_level (Aarch64Level.V8_1), asset));
        var previous_capabilities = Globals.CPU_CAPABILITIES;
        Globals.CPU_CAPABILITIES = new CpuCapabilities (
            CpuArchitecture.AARCH64, X86_64Level.UNKNOWN, Aarch64Level.V8_1
        );
        var job = new FixtureJob.for_release (tool, release, archive);
        assert (job.install_location == location);

        var manager = ProtonPlus.Utils.DownloadManager.instance;
        var subprocess_ran = false;
        var handler = manager.download_finished.connect ((finished, success) => {
            assert (finished == job && success);
            assert (job.install_location == location + "-aarch64");
            Test.trap_subprocess ("/installer-transaction/subprocess/contend-for-destination", 10000000,
                TestSubprocessFlags.DEFAULT);
            Test.trap_assert_passed ();
            subprocess_ran = true;
        });
        Environment.set_variable ("PROTONPLUS_TEST_RESERVATION_ROOT", root, true);
        assert (install (job) == ReturnCode.RUNNER_INSTALLED);
        Environment.unset_variable ("PROTONPLUS_TEST_RESERVATION_ROOT");
        manager.disconnect (handler);
        assert (subprocess_ran && FileUtils.test (job.install_location, FileTest.IS_DIR));
        assert (remove (job) == ReturnCode.RUNNER_REMOVED);
        Globals.CPU_CAPABILITIES = previous_capabilities;
        assert (delete_directory (root));
    }

    private void publish_archive_subprocess () {
        var root = Environment.get_variable ("PROTONPLUS_TEST_ARCHIVE_ROOT");
        assert (root != null);
        Globals.CACHE_PATH = Path.build_filename (root, "cache");
        InstallationService.instance.configure_compatibility_process_guard (
            new CompatibilityProcessGuard (new EmptyCompatibilityProcessQuery ())
        );
        var tools = Path.build_filename (root, "publisher-tools");
        var location = Path.build_filename (tools, "Fixture Runner");
        var fixture = Path.build_filename (root, "runner.zip");
        var job = new FixtureJob (
            runner (tools), location, fixture, false, false, InstallJob.Mode.VERSIONED, 0,
            "sha256:" + file_sha256 (fixture)
        );
        assert (install (job) == ReturnCode.RUNNER_INSTALLED);
        assert (job.download_calls == 1);
        assert (file_sha256 (archive_cache_path (Globals.CACHE_PATH, job)) ==
                file_sha256 (fixture));
        no_entries (tools, ".protonplus-stage-");
    }

    private void publish_in_other_process (string root) {
        Environment.set_variable ("PROTONPLUS_TEST_ARCHIVE_ROOT", root, true);
        Test.trap_subprocess ("/installer-transaction/subprocess/publish-archive", 10000000, TestSubprocessFlags.DEFAULT);
        Test.trap_assert_passed ();
        Environment.unset_variable ("PROTONPLUS_TEST_ARCHIVE_ROOT");
    }

    private void test_competing_cache_publishers () {
        string root, cache, tools, location;
        prepare (out root, out cache, out tools, out location);
        var winner = fixture_archive (root);
        var contender_dir = Path.build_filename (root, "contender");
        assert (ProtonPlus.Utils.Filesystem.create_directory (contender_dir));
        var contender = Path.build_filename (contender_dir, "runner.zip");
        var different_archive = fixture_archive_named (contender_dir, "direct-manifest-runner.zip.base64");
        assert (FileUtils.rename (different_archive, contender) == 0);
        assert (file_sha256 (contender) != file_sha256 (winner));

        var job = new FixtureJob (runner (tools), location, contender);
        var cache_path = archive_cache_path (cache, job);
        var raced = false;
        job.notify["step"].connect (() => {
            if (job.step == InstallJob.Step.MOVING && !raced) {
                raced = true;
                assert (!FileUtils.test (cache_path, FileTest.EXISTS));
                publish_in_other_process (root);
            }
        });
        assert (install (job) == ReturnCode.RUNNER_INSTALLED);
        assert (raced && job.download_calls == 1);
        assert (file_sha256 (cache_path) == file_sha256 (winner));

        var reader_tools = Path.build_filename (root, "reader-tools");
        var reader_location = Path.build_filename (reader_tools, "Fixture Runner");
        var reader = new FixtureJob (runner (reader_tools), reader_location, contender);
        reader.fail_download = true;
        assert (install (reader) == ReturnCode.RUNNER_INSTALLED);
        assert (reader.download_calls == 0);
        assert (ProtonPlus.Utils.Filesystem.get_file_content (
            Path.build_filename (reader_location, "marker.txt")
        ) == "new runner\n");
        assert (file_sha256 (cache_path) == file_sha256 (winner));
        no_entries (cache, ".protonplus-install-");
        no_entries (tools, ".protonplus-stage-");
        no_entries (reader_tools, ".protonplus-stage-");
        assert (delete_directory (root));
    }

    private void test_archive_cache_byte_limit () {
        string root, cache, tools, location;
        prepare (out root, out cache, out tools, out location);
        var fixture = fixture_archive (root);
        var job = new FixtureJob (runner (tools), location, fixture);
        var cache_path = archive_cache_path (cache, job);
        var directory = Path.get_dirname (cache_path);
        assert (ProtonPlus.Utils.Filesystem.create_directory (directory));

        var older = Path.build_filename (directory, Checksum.compute_for_string (ChecksumType.SHA256, "older") + ".zip");
        var newer = Path.build_filename (directory, Checksum.compute_for_string (ChecksumType.SHA256, "newer") + ".zip");
        var unrelated = Path.build_filename (directory, "unrelated.zip");
        assert (ProtonPlus.Utils.Filesystem.modify_file (unrelated, "keep"));
        ProtonPlus.Utils.Filesystem.create_file (older + ".lock");
        assert (FileUtils.test (older + ".lock", FileTest.IS_REGULAR));
        foreach (var path in new string[] { older, newer }) {
            var fd = Posix.open (path, Posix.O_CREAT | Posix.O_WRONLY, 0600);
            assert (fd >= 0);
            assert (Posix.ftruncate (fd, 5L * 1024 * 1024 * 1024) == 0);
            var timestamp = path == older ? 1000 : 2000;
            Posix.timespec[] times = { { timestamp, 0 }, { timestamp, 0 } };
            assert (Posix.futimens (fd, times) == 0);
            Posix.close (fd);
        }

        assert (install (job) == ReturnCode.RUNNER_INSTALLED);
        assert (!FileUtils.test (older, FileTest.EXISTS));
        assert (!FileUtils.test (older + ".lock", FileTest.EXISTS));
        assert (FileUtils.test (newer, FileTest.IS_REGULAR));
        assert (FileUtils.test (unrelated, FileTest.IS_REGULAR));
        assert (file_sha256 (cache_path) == file_sha256 (fixture));
        assert (delete_directory (root));
    }

    private void test_stale_cache_eviction () {
        string root, cache, tools, location;
        prepare (out root, out cache, out tools, out location);
        var fixture = fixture_archive (root);
        var job = new FixtureJob (runner (tools), location, fixture);
        var cache_path = archive_cache_path (cache, job);
        assert (ProtonPlus.Utils.Filesystem.create_directory (Path.get_dirname (cache_path)));
        ProtonPlus.Utils.Filesystem.create_file (cache_path, "truncated archive");

        var repaired = false;
        job.notify["step"].connect (() => {
            if (job.step == InstallJob.Step.EXTRACTING && !repaired) {
                repaired = true;
                publish_in_other_process (root);
            }
        });
        assert (install (job) == ReturnCode.EXTRACTION_FAILED);
        assert (repaired && job.download_calls == 0);
        assert (!FileUtils.test (location, FileTest.EXISTS));
        assert (file_sha256 (cache_path) == file_sha256 (fixture));
        no_entries (cache, ".protonplus-install-");
        no_entries (tools, ".protonplus-stage-");
        assert (delete_directory (root));
    }

    private void test_integrity_metadata_rejects_corrupt_cache () {
        string root, cache, tools, location;
        prepare (out root, out cache, out tools, out location);
        var fixture = fixture_archive (root);
        Posix.Stat fixture_stat;
        assert (Posix.stat (fixture, out fixture_stat) == 0);
        var job = new FixtureJob (
            runner (tools), location, fixture, false, false,
            ProtonPlus.Services.InstallJob.Mode.VERSIONED, fixture_stat.st_size,
            "sha256:%s".printf (file_sha256 (fixture))
        );
        var cache_path = archive_cache_path (cache, job);
        assert (ProtonPlus.Utils.Filesystem.create_directory (Path.get_dirname (cache_path)));
        ProtonPlus.Utils.Filesystem.create_file (cache_path, "short");

        assert (install (job) == ReturnCode.RUNNER_INSTALLED);
        assert (job.download_calls == 1);
        Posix.Stat cache_stat;
        assert (Posix.stat (cache_path, out cache_stat) == 0);
        assert (cache_stat.st_size == fixture_stat.st_size);
        assert (delete_directory (root));
    }

    private void test_digest_mismatch_rejects_download () {
        string root, cache, tools, location;
        prepare (out root, out cache, out tools, out location);
        var fixture = fixture_archive (root);
        var job = new FixtureJob (
            runner (tools), location, fixture, false, false,
            ProtonPlus.Services.InstallJob.Mode.VERSIONED, 0,
            "sha256:0000000000000000000000000000000000000000000000000000000000000000"
        );
        var cache_path = archive_cache_path (cache, job);

        assert (install (job) == ReturnCode.DOWNLOAD_FAILED);
        assert (job.error_message != null && job.error_message.contains (job.selected_asset.name) &&
            job.error_message.contains ("does not match its checksum"));
        assert (job.download_calls == 1);
        assert (!FileUtils.test (cache_path, FileTest.EXISTS));
        assert (delete_directory (root));
    }

    private void test_latest_rewrites_supported_compatibility_manifest_layouts () {
        foreach (var fixture_name in new string[] {
            "wrapped-manifest-runner.zip.base64", "direct-manifest-runner.zip.base64"
        }) {
            string root, cache, tools, location;
            prepare (out root, out cache, out tools, out location);
            var target = runner (tools);
            var job = new FixtureJob (
                target, location, fixture_archive_named (root, fixture_name), false, false,
                ProtonPlus.Services.InstallJob.Mode.LATEST
            );

            assert (install (job) == ReturnCode.RUNNER_INSTALLED);
            var content = ProtonPlus.Utils.Filesystem.get_file_content (
                Path.build_filename (location, "compatibilitytool.vdf")
            );
            assert (content.contains ("\"Proton-GE Latest\" // Internal name of this tool"));
            assert (content.contains ("\"display_name\" \"Proton-GE Latest\""));
            assert (!content.contains ("\"display_name\" \"Fixture Runner\""));
            assert (delete_directory (root));
        }
    }

    private void test_latest_variants_use_distinct_steam_keys () {
        string root, cache, tools, unused_location;
        prepare (out root, out cache, out tools, out unused_location);
        var definition = new ProviderRegistry ().get_by_id ("proton-cachyos");
        var target = runner_for_definition (tools, definition);
        var launcher = (Models.Launchers.Steam) target.group.launcher;
        var managed_root = launcher.get_primary_managed_tool_directory (target.group);
        var archive = fixture_archive_named (root, "wrapped-manifest-runner.zip.base64");
        var original_cpu = Globals.CPU_CAPABILITIES;
        Globals.CPU_CAPABILITIES = new CpuCapabilities (CpuArchitecture.X86_64, X86_64Level.V3);

        for (int index = 0; index < 2; index++) {
            var variant = target.variants[index];
            var location = Path.build_filename (managed_root, target.get_directory_name ("Proton-CachyOS Latest", variant));
            var job = new FixtureJob (target, location, archive, false, false, InstallJob.Mode.LATEST);
            job.release.variants.clear ();
            foreach (var configured in target.variants) {
                job.release.variants.add (new Models.Variant (
                    configured.id, configured.name, configured.format, configured.is_default,
                    job.release.asset.download_url, configured.compatibility, job.release.asset
                ));
            }
            job.set_selected_variant (variant.name, null, variant.id);
            assert (install (job) == ReturnCode.RUNNER_INSTALLED);
        }

        launcher.refresh_compatibility_tools ();
        var standard = launcher.find_compatibility_tool ("Proton-CachyOS Latest");
        var optimized = launcher.find_compatibility_tool ("protonplus-proton-cachyos-latest-x86-64-v3");
        assert (standard != null && optimized != null && standard.path != optimized.path);
        assert (optimized.display_title == "Proton-CachyOS Latest (x86_64_v3)");
        Globals.CPU_CAPABILITIES = original_cpu;
        assert (delete_directory (root));
    }

    private void test_versioned_install_preserves_compatibility_manifest () {
        string root, cache, tools, location;
        prepare (out root, out cache, out tools, out location);
        var job = new FixtureJob (
            runner (tools), location,
            fixture_archive_named (root, "wrapped-manifest-runner.zip.base64")
        );

        assert (install (job) == ReturnCode.RUNNER_INSTALLED);
        var content = ProtonPlus.Utils.Filesystem.get_file_content (
            Path.build_filename (location, "compatibilitytool.vdf")
        );
        assert (content.contains ("\"Fixture Runner\" // Internal name of this tool"));
        assert (content.contains ("\"display_name\" \"Fixture Runner\""));
        assert (!content.contains ("Proton-GE Latest"));
        assert (delete_directory (root));
    }

    private Release provider_fixture_release (Models.Tools.ProviderTool tool, string tag, string id, bool preview = false) {
        var asset = new Models.Assets.Asset ("runner.zip", "https://fixtures.invalid/" + id + ".zip");
        var release = new Release (tag, "", "", asset, "", null, id, tag, Release.Kind.GENERIC, "", preview);
        foreach (var variant in tool.variants)
            release.variants.add (new Models.Variant (variant.id, variant.name, variant.format, variant.is_default,
                variant.is_default ? asset.download_url : null, variant.compatibility, variant.is_default ? asset : null));
        return release;
    }

    private void test_preview_coexists_with_stable_latest () {
        string root, cache, tools, unused_location;
        prepare (out root, out cache, out tools, out unused_location);
        var definition = new ProviderRegistry ().get_by_id ("proton-cachyos");
        var source = new FixtureLatestSource ();
        var target = runner_for_definition (tools, definition, source);
        var launcher = (Models.Launchers.Steam) target.group.launcher;
        var managed_root = launcher.get_primary_managed_tool_directory (target.group);
        var archive = fixture_archive_named (root, "wrapped-manifest-runner.zip.base64");
        var original_cpu = Globals.CPU_CAPABILITIES;
        Globals.CPU_CAPABILITIES = new CpuCapabilities (CpuArchitecture.X86_64, X86_64Level.BASELINE);
        var preview = provider_fixture_release (target, "cachyos-11.0-20261201-nightly", "preview-id", true);
        var stable = provider_fixture_release (target, "cachyos-11.0-20261130", "stable-id");

        var invalid_latest = new FixtureJob.for_release (target, preview, archive, InstallJob.Mode.LATEST);
        assert (install (invalid_latest) == ReturnCode.INVALID_DATA && invalid_latest.download_calls == 0);
        var latest_job = new FixtureJob.for_release (target, stable, archive, InstallJob.Mode.LATEST);
        assert (install (latest_job) == ReturnCode.RUNNER_INSTALLED);
        var preview_job = new FixtureJob.for_release (target, preview, archive);
        assert (install (preview_job) == ReturnCode.RUNNER_INSTALLED);

        source.preview = preview;
        source.release = provider_fixture_release (target, "cachyos-11.0-20261201", "updated-stable-id");
        var loop = new MainLoop ();
        latest_job.update.begin ((obj, result) => {
            assert (latest_job.update.end (result) == ReturnCode.RUNNER_UPDATED);
            loop.quit ();
        });
        loop.run ();

        assert (latest_job.install_location == Path.build_filename (managed_root, "Proton-CachyOS Latest"));
        assert (preview_job.install_location == Path.build_filename (managed_root, preview.source_tag));
        var latest_metadata = Utils.Metadata.load (latest_job.install_location);
        var preview_metadata = Utils.Metadata.load (preview_job.install_location);
        assert (latest_metadata.install_mode == "latest" && latest_metadata.release_id == "updated-stable-id");
        assert (latest_metadata.tag == source.release.source_tag);
        assert (preview_metadata.install_mode == "versioned" && preview_metadata.release_id == preview.upstream_release_id);
        assert (preview_metadata.tag == preview.source_tag);

        launcher.refresh_compatibility_tools ();
        assert (launcher.find_compatibility_tool ("Proton-CachyOS Latest")?.path == latest_job.install_location);
        assert (launcher.find_compatibility_tool ("Fixture Runner")?.path == preview_job.install_location);
        target.group.refresh_installed_state ();
        var inventory = target.group.installed_tool_inventory;
        assert (inventory.get_installations_for_tool (target).size == 2);
        assert (inventory.get_latest_installation (target)?.path == latest_job.install_location);
        Globals.CPU_CAPABILITIES = original_cpu;
        assert (delete_directory (root));
    }

    private void test_rosemary_steam_registration () {
        string root, cache, tools, unused_location;
        prepare (out root, out cache, out tools, out unused_location);
        var definition = new ProviderRegistry ().get_by_id ("rosemary");
        var source = new FixtureLatestSource ();
        var target = runner_for_definition (tools, definition, source);
        var launcher = (Models.Launchers.Steam) target.group.launcher;
        var inventory = target.group.installed_tool_inventory;
        var tool_root = launcher.get_primary_managed_tool_directory (target.group);
        var manual = Path.build_filename (tool_root, "Rosemary");
        var latest_path = Path.build_filename (tool_root, "Rosemary Latest");
        foreach (var directory in new string[] { manual, latest_path }) {
            assert (ProtonPlus.Utils.Filesystem.create_directory (directory));
            ProtonPlus.Utils.Filesystem.create_file (
                Path.build_filename (directory, "compatibilitytool.vdf"),
                "\"compat_tools\" { \"Rosemary\" { \"display_name\" \"Rosemary (macOS)\" \"from_oslist\" \"macos\" } }"
            );
        }
        launcher.refresh_compatibility_tools ();
        assert (launcher.find_compatibility_tool ("Rosemary") != null);
        target.group.refresh_installed_state ();
        assert (target.resolved_installed_entry == null);
        assert (inventory.get_installations_for_tool (target).size == 0);

        var original_cpu = Globals.CPU_CAPABILITIES;
        Globals.CPU_CAPABILITIES = new CpuCapabilities (CpuArchitecture.X86_64, X86_64Level.BASELINE);
        var archive = fixture_archive_named (root, "rosemary.zip.base64");
        var latest = new FixtureJob (target, latest_path, archive, false, false, InstallJob.Mode.LATEST);
        assert (latest.state == InstallJob.State.NOT_INSTALLED);
        assert (install (latest, true) == ReturnCode.RUNNER_ALREADY_INSTALLED);
        assert (remove (latest) == ReturnCode.UNSUPPORTED_OPERATION);
        assert (delete_directory (latest_path));
        assert (install (latest) == ReturnCode.RUNNER_INSTALLED);

        foreach (var tag in new string[] { "v0.4.1", "v0.5.0" }) {
            var destination = Path.build_filename (tool_root, "Rosemary " + tag);
            var versioned = new FixtureJob (
                target, destination, archive, false, false, InstallJob.Mode.VERSIONED, 0, "", tag
            );
            assert (install (versioned) == ReturnCode.RUNNER_INSTALLED);
            var registered = launcher.find_compatibility_tool ("protonplus-rosemary-release-" + tag);
            assert (registered != null && registered.macos_only && registered.display_title == "Rosemary " + tag);
            assert (registered.runtime_kind == CompatibilityToolRuntimeKind.UNKNOWN);
            assert (FileUtils.test (Path.build_filename (destination, "rosemary-steam"), FileTest.IS_EXECUTABLE));
            assert (FileUtils.test (Path.build_filename (destination, "wrapper-link"), FileTest.IS_SYMLINK));
            var manifest = ProtonPlus.Utils.Filesystem.get_file_content (
                Path.build_filename (destination, "compatibilitytool.vdf")
            );
            assert (manifest.contains ("\"to_oslist\" \"linux\""));
        }

        var next = new FixtureJob (
            target, latest_path, archive, false, false, InstallJob.Mode.LATEST, 0, "", "v0.5.0"
        );
        source.release = next.release;
        var loop = new MainLoop ();
        latest.update.begin ((obj, res) => {
            assert (latest.update.end (res) == ReturnCode.RUNNER_UPDATED);
            loop.quit ();
        });
        loop.run ();
        launcher.refresh_compatibility_tools ();
        assert (launcher.find_compatibility_tool ("protonplus-rosemary-latest") != null);
        assert (launcher.find_compatibility_tool ("Rosemary") != null);
        target.group.refresh_installed_state ();
        assert (inventory.get_installations_for_tool (target).size == 3);
        assert (inventory.get_latest_installation (target)?.path == latest_path);
        assert (ProtonPlus.Utils.Metadata.load (latest_path).tag == "v0.5.0");
        assert (remove (latest) == ReturnCode.RUNNER_REMOVED);
        assert (launcher.find_compatibility_tool ("protonplus-rosemary-latest") == null);
        assert (FileUtils.test (manual, FileTest.IS_DIR));
        Globals.CPU_CAPABILITIES = original_cpu;
        assert (delete_directory (root));
    }

    private void test_rosemary_manifest_required () {
        string root, cache, tools, location;
        prepare (out root, out cache, out tools, out location);
        var definition = new ProviderRegistry ().get_by_id ("rosemary");
        var target = runner_for_definition (tools, definition);
        var original_cpu = Globals.CPU_CAPABILITIES;
        Globals.CPU_CAPABILITIES = new CpuCapabilities (CpuArchitecture.X86_64, X86_64Level.BASELINE);
        var job = new FixtureJob (target, location, fixture_archive (root));
        Test.expect_message (null, LogLevelFlags.LEVEL_WARNING, "*expected a regular compatibilitytool.vdf*");
        assert (install (job) == ReturnCode.INVALID_DATA);
        Test.assert_expected_messages ();
        assert (!FileUtils.test (location, FileTest.EXISTS));
        Globals.CPU_CAPABILITIES = original_cpu;
        assert (delete_directory (root));
    }

    private void test_latest_rejects_malformed_compatibility_manifest () {
        string root, cache, tools, location;
        prepare (out root, out cache, out tools, out location);
        var job = new FixtureJob (
            runner (tools), location,
            fixture_archive_named (root, "malformed-manifest-runner.zip.base64"), false, false,
            ProtonPlus.Services.InstallJob.Mode.LATEST
        );

        Test.expect_message (null, LogLevelFlags.LEVEL_WARNING, "*expected exactly one compat_tools entry*");
        assert (install (job) == ReturnCode.INVALID_DATA);
        Test.assert_expected_messages ();
        assert (job.error_message == "The compatibility tool manifest is invalid or incomplete");
        assert (!FileUtils.test (location, FileTest.EXISTS));
        no_entries (cache, ".protonplus-install-");
        no_entries (tools, ".protonplus-stage-");
        assert (delete_directory (root));
    }

    private void test_all_built_in_providers_use_latest_workflow () {
        var root = temporary_directory ();
        var cache = Path.build_filename (root, "cache");
        var tools = Path.build_filename (root, "tools");
        Globals.CACHE_PATH = cache;
        assert (ProtonPlus.Utils.Filesystem.create_directory (cache));
        assert (ProtonPlus.Utils.Filesystem.create_directory (tools));
        var wrapped_archive = fixture_archive_named (root, "wrapped-manifest-runner.zip.base64");
        var nested_archive = fixture_archive_named (root, "nested-wrapped-manifest-runner.zip.base64");
        var steam_archive = fixture_archive_named (root, "rosemary.zip.base64");
        var original_cpu = Globals.CPU_CAPABILITIES;
        Globals.CPU_CAPABILITIES = new CpuCapabilities (CpuArchitecture.X86_64, X86_64Level.BASELINE);

        foreach (var definition in new ProviderRegistry ().get_all ()) {
            var target_root = Path.build_filename (tools, definition.provider_id);
            var target = runner_for_definition (target_root, definition);
            var location = Path.build_filename (target_root, "Latest installation");
            var archive = definition.archive_install_requirement == ArchiveInstallRequirement.NESTED_ARCHIVE
                ? nested_archive : wrapped_archive;
            if (definition.managed_steam_manifest)
                archive = steam_archive;
            var job = new FixtureJob (
                target, location, archive, false, false,
                ProtonPlus.Services.InstallJob.Mode.LATEST
            );

            assert (install (job) == ReturnCode.RUNNER_INSTALLED);
            var content = ProtonPlus.Utils.Filesystem.get_file_content (
                Path.build_filename (location, "compatibilitytool.vdf")
            );
            assert (content.contains ("\"display_name\" \"%s Latest\"".printf (definition.title)));
            var metadata = ProtonPlus.Utils.Metadata.load (location);
            assert (metadata.provider_id == definition.provider_id);
            assert (metadata.tag == "fixture-tag");
        }

        no_entries (cache, ".protonplus-install-");
        Globals.CPU_CAPABILITIES = original_cpu;
        assert (delete_directory (root));
    }
}
