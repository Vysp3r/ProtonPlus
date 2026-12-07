namespace AppTests.ProviderSourceTest {
    using GLib;
    using ProtonPlus;
    using ProtonPlus.Models.Providers;
    using ProtonPlus.Providers.Sources;

    public void register_tests () {
        Test.add_func ("/providers/github/canonical-release-page", test_github_release_page);
        Test.add_func ("/providers/github/cachyos-nightly-assets", test_cachyos_nightly_assets);
        Test.add_func ("/providers/github/cachyos-preview-drafts", test_cachyos_preview_drafts);
        Test.add_func ("/providers/github/proton-anime-variants", test_proton_anime_variants);
        Test.add_func ("/providers/github/proton-hevc-binary-asset", test_proton_hevc_binary_asset);
        Test.add_func ("/providers/github/we-proton-binary-asset", test_we_proton_binary_asset);
        Test.add_func ("/providers/github/rosemary-steam-assets", test_rosemary_steam_assets);
        Test.add_func ("/providers/github-compatible/sarek-release-variants", test_sarek_release_variants);
        Test.add_func ("/providers/gitlab/canonical-release-page", test_gitlab_release_page);
        Test.add_func ("/providers/forgejo/canonical-release-page", test_forgejo_release_page);
        Test.add_func ("/providers/github-actions/nightly-artifact-selection", test_nightly_artifact_selection);
        Test.add_func ("/providers/github-actions/canonical-release-page", test_github_actions_release_page);
        Test.add_func ("/providers/github-actions/definition-filters", test_github_actions_definition_filters);
        Test.add_func ("/providers/github/definition-filters", test_github_definition_filters);
        Test.add_func ("/providers/github/incomplete-assets", test_github_incomplete_assets);
        Test.add_func ("/providers/forgejo/incomplete-assets", test_forgejo_incomplete_assets);
        Test.add_func ("/providers/gitlab/incomplete-assets", test_gitlab_incomplete_assets);
        Test.add_func ("/providers/github-compatible/default-variant-assets", test_github_compatible_default_variant_assets);
        Test.add_func ("/providers/default-asset/fail-closed", test_missing_default_asset_fails_closed);
        Test.add_func ("/providers/single-archive/fallback", test_single_archive_fallback);
        Test.add_func ("/providers/github/alternate-variant-format", test_github_alternate_variant_format);
        Test.add_func ("/providers/github-compatible/stable-release-policy", test_github_compatible_stable_release_policy);
        Test.add_func ("/providers/github-compatible/validation-and-skipped-releases", test_github_compatible_validation_and_skipped_releases);
        Test.add_func ("/providers/invalid-response-codes", test_invalid_response_codes);
        Test.add_func ("/providers/empty-pages", test_empty_pages);
    }

    private string fixture (string provider, string name) {
        var content = ProtonPlus.Utils.Filesystem.get_file_content (
            Path.build_filename ("fixtures", "providers", provider, name)
        );
        assert (content != "");
        return content;
    }

    private ProviderDefinition definition (SourceType source_type) {
        var template = source_type == SourceType.GITHUB_ACTIONS ?
            "https://example.test/artifacts/{id}/fixture-action.zip?signature=example" : "";
        return new ProviderDefinition (new ProviderConfig () {
            category = Category.PROTON,
            source_type = source_type,
            provider_id = "fixture-%s".printf (ProviderDefinition.source_id_for (source_type)),
            title = "Fixture provider",
            description = "",
            endpoint = "https://example.test/releases",
            repository_url = "https://example.test/source",
            sort_priority = 1,
            variants = { new VariantDefinition ("standard", "default", "$release_name", true) },
            install_layouts = { InstallLayout.template ("default", "$release_name") },
            url_template = template,
            single_archive_releases = true
        });
    }

    private ProviderDefinition policy_definition (SourceType source_type) {
        return new ProviderDefinition (new ProviderConfig () {
            category = Category.PROTON,
            source_type = source_type,
            provider_id = "fixture-%s-policy".printf (ProviderDefinition.source_id_for (source_type)),
            title = "Fixture provider",
            description = "",
            endpoint = "https://example.test/releases",
            repository_url = "https://example.test/source",
            sort_priority = 1,
            variants = {
                new VariantDefinition ("default", "default", "$release_name-default", true),
                new VariantDefinition ("first", "first", "$release_name-first", false)
            },
            install_layouts = { InstallLayout.template ("default", "$release_name") }
        });
    }

    private void test_github_release_page () {
        var result = new GitHubReleaseSource ().parse_response (
            definition (SourceType.GITHUB), fixture ("github", "release.json"), 1, 25
        );
        assert (result.succeeded);
        assert (result.code == ReturnCode.RELEASES_LOADED);
        assert (result.page != null);
        var page = result.require_page ();
        assert (page.releases.size == 1);
        var release = page.releases[0];
        assert (release.upstream_release_id == "1001");
        assert (release.source_tag == "GE-Proton10-1");
        assert (release.asset.name == "GE-Proton10-1.tar.gz");
        assert (release.asset.download_url == "https://github.com/example/project/releases/download/GE-Proton10-1/GE-Proton10-1.tar.gz");
        assert (release.asset.download_size == 42);
        assert (release.asset.digest == "sha256:github");
        assert (release.download_size == 42);
        assert (release.variants[0].resolved_asset ().digest == "sha256:github");
        assert (page.next_page == 2);
        assert (!page.has_more);
    }

    private void test_cachyos_nightly_assets () {
        var definition = new ProviderRegistry ().get_by_id ("proton-cachyos");
        var source = new GitHubReleaseSource ();
        var page = source.parse_response (definition, fixture ("github", "cachyos-nightly.json"), 1, 1).require_page ();
        assert (page.has_more && page.next_page == 2 && page.releases.size == 1);
        var release = page.releases[0];
        assert (release.is_preview);
        // The earlier snapshot uses the archived release page and assets with a fixture ID.
        assert (release.upstream_release_id == "10001");
        assert (release.source_tag == "cachyos-11.0-20261201-nightly" && release.title == release.source_tag);
        var stem = "proton-cachyos-11.0-20261201-base-234-g3ea84ffd";
        assert (release.asset.name == stem + "-x86_64.tar.xz");
        assert (release.variants.size == 3);
        string[] suffixes = { "-x86_64.tar.xz", "-x86_64_v3.tar.xz", "-arm64.tar.xz" };
        var configured = definition.get_variants ();
        for (var index = 0; index < configured.length; index++) {
            var variant = release.variants[index];
            assert (variant.id == configured[index].id && variant.compatibility.equals (configured[index].compatibility));
            assert (variant.asset?.name == stem + suffixes[index]);
            assert (variant.download_url?.has_suffix ("/" + release.source_tag + "/" + stem + suffixes[index]) == true);
        }

        // Upstream republished this tag with a different release ID and build.
        var republished = source.parse_response (
            definition, fixture ("github", "cachyos-nightly-republished.json"), 1, 25
        ).require_page ().releases[0];
        assert (republished.source_tag == release.source_tag && republished.upstream_release_id == "465356077");
        assert (republished.asset.name == "proton-cachyos-11.0-20261201-base-236-g8ad9f9f7-x86_64.tar.xz");
        assert (republished.asset.download_size == 353076672);
    }

    private void test_cachyos_preview_drafts () {
        var definition = new ProviderRegistry ().get_by_id ("proton-cachyos");
        var source = new GitHubReleaseSource ();
        // Keep the draft's metadata and assets otherwise eligible.
        var draft = fixture ("github", "cachyos-nightly.json").replace ("\"draft\": false", "\"draft\": true");
        var page = source.parse_response (definition, draft, 1, 1).require_page ();
        assert (page.releases.is_empty && page.has_more && page.next_page == 2);
        var missing_version = draft.replace ("\"draft\": true", "\"draft\": false").replace ("Version:", "Notes:");
        assert (source.parse_response (definition, missing_version, 1, 25).require_page ().releases.is_empty);
    }

    private void test_proton_anime_variants () {
        var definition = new ProviderRegistry ().get_by_id ("proton-anime");
        var releases = new GitHubReleaseSource ().parse_response (
            definition, fixture ("github", "proton-anime.json"), 1, 25
        ).require_page ().releases;
        assert (releases.size == 2);

        var x86 = new Models.CpuCapabilities (Models.CpuArchitecture.X86_64, Models.X86_64Level.BASELINE);
        var arm = new Models.CpuCapabilities (
            Models.CpuArchitecture.AARCH64, Models.X86_64Level.UNKNOWN, Models.Aarch64Level.V8_1
        );
        var latest = releases[0];
        assert (latest.title == "Anime-Proton11-7" && latest.variants.size == 2);
        var x86_variants = Models.VariantSelector.available_variants (latest, x86);
        assert (x86_variants.size == 1 && x86_variants[0].id == "x86-64");
        assert (latest.asset.name == "Anime-Proton11-7.tar.gz");
        assert (x86_variants[0].download_url == latest.asset.download_url);
        var arm_variant = Models.VariantSelector.resolve_installation_variant (latest, null, null, arm).variant;
        assert (arm_variant != null && arm_variant.id == "arm64");
        assert (arm_variant.asset.name == "Anime-Proton11-7-arm64.tar.gz");
        assert (arm_variant.asset.download_size == 650734891);

        var previous = releases[1];
        assert (previous.asset.name == "Anime-Proton11-6.tar.gz" && previous.variants.size == 2);
        assert (Models.VariantSelector.available_variants (previous, x86).size == 1);
        assert (previous.variants[1].id == "arm64" && previous.variants[1].asset == null);
        var previous_arm = Models.VariantSelector.resolve_installation_variant (previous, "arm64", null, arm);
        assert (previous_arm.variant == null);
    }

    private void test_rosemary_steam_assets () {
        var definition = new ProviderRegistry ().get_by_id ("rosemary");
        var releases = new GitHubReleaseSource ().parse_response (
            definition, fixture ("github", "rosemary.json"), 1, 25
        ).require_page ().releases;
        assert (releases.size == 2);
        assert (releases[0].asset.name == "rosemary-steam-tool-0.5.0-x86_64.tar.zst");
        assert (releases[1].asset.name == "rosemary-steam-tool-0.4.1-x86_64.tar.gz");
        assert (releases[0].variants.size == 1);

        var arm = new Models.CpuCapabilities (
            Models.CpuArchitecture.AARCH64, Models.X86_64Level.UNKNOWN, Models.Aarch64Level.V8_1
        );
        var compatibility = releases[0].variants[0].compatibility;
        assert (!compatibility.is_compatible_with (arm));
        var restored = Models.VariantCompatibility.from_json (compatibility.to_json ());
        assert (restored.equals (compatibility));
        assert (!restored.is_compatible_with (arm));
    }

    private void test_proton_hevc_binary_asset () {
        var definition = new ProviderRegistry ().get_by_id ("proton-hevc");
        var source = new GitHubReleaseSource ();
        var content = fixture ("github", "proton-hevc.json");
        var releases = source.parse_response (definition, content, 1, 25).require_page ().releases;
        assert (releases.size == 1);
        var release = releases[0];
        assert (release.title == "Proton-HEVC-11.0-2-r1");
        assert (release.asset.name == "Proton-HEVC-11.0-2-r1.tar.gz");
        assert (release.asset.download_size == 491029209);
        assert (release.variants.size == 1 && release.variants[0].download_url == release.asset.download_url);

        try {
            var root = Json.from_string (content);
            root.get_array ().get_object_element (0).get_array_member ("assets").remove_element (1);
            var source_only = source.parse_response (definition, Json.to_string (root, false), 1, 25);
            assert (source_only.require_page ().releases.is_empty);
        } catch (Error e) {
            assert_not_reached ();
        }
    }

    private void test_we_proton_binary_asset () {
        var definition = new ProviderRegistry ().get_by_id ("we-proton");
        var source = new GitHubReleaseSource ();
        var content = fixture ("github", "we-proton.json");
        var releases = source.parse_response (definition, content, 1, 25).require_page ().releases;
        assert (releases.size == 1);
        var release = releases[0];
        assert (release.source_tag == "we-proton-ge11-14-33");
        assert (release.asset.name == "we-proton-ge11-14-33.tar.xz");
        assert (release.asset.download_size == 392398168);
        assert (release.variants.size == 1 && release.variants[0].id == "x86-64");
        assert (release.variants[0].download_url == release.asset.download_url);

        try {
            var root = Json.from_string (content);
            root.get_array ().get_object_element (0).get_array_member ("assets").remove_element (2);
            var source_only = source.parse_response (definition, Json.to_string (root, false), 1, 25);
            assert (source_only.require_page ().releases.is_empty);
        } catch (Error e) {
            assert_not_reached ();
        }
    }

    private void test_sarek_release_variants () {
        var definition = new ProviderRegistry ().get_by_id ("dxvk-sarek");
        var content = fixture ("github", "sarek.json");
        var results = new Models.Tools.ReleasePageResult[] {
            new GitHubReleaseSource ().parse_response (definition, content, 1, 25),
            new ForgejoReleaseSource ().parse_response (definition, content, 1, 25)
        };
        foreach (var result in results) {
            var releases = result.require_page ().releases;
            assert (releases.size == 5);
            for (var index = 0; index < 3; index++) {
                var release = releases[index];
                assert (release.variants.size == 1);
                assert (release.variants[0].name == "Default");
                assert (release.variants[0].id == "standard");
                assert (release.variants[0].asset.digest == "sha256:fixture-%i-0".printf (index));
                assert (release.asset.download_url == release.variants[0].download_url);
            }
            assert (releases[3].variants.size == 1 && releases[3].variants[0].name == "dyasync");
            var legacy = releases[4];
            assert (legacy.variants.size == 2);
            assert (legacy.asset.name == "dxvk-sarek-async-v1.11.0.tar.gz");
            assert (legacy.variants[0].name == "Async" && legacy.variants[1].name == "Standard");
            assert (legacy.variants[1].asset.download_size == 42);
            assert (legacy.variants[1].asset.digest == "sha256:fixture-4-0");
            var roundtrip = Models.Release.from_json (legacy.to_json ());
            assert (roundtrip != null && roundtrip.variants.size == 2);
            assert (roundtrip.variants[1].id == "non-async");
        }

        // A partially published generation remains usable without inventing
        // the absent Async archive or changing Standard's installation slot.
        try {
            var root = Json.from_string (content);
            root.get_array ().get_object_element (4).get_array_member ("assets").remove_element (1);
            var partial = new GitHubReleaseSource ().parse_response (
                definition, Json.to_string (root, false), 1, 25
            ).require_page ().releases[4];
            assert (partial.variants.size == 2 && partial.variants[0].download_url == null);
            assert (partial.asset.name == "dxvk-sarek-v1.11.0.tar.gz");
            var available = Models.VariantSelector.available_variants (partial, new Models.CpuCapabilities (Models.CpuArchitecture.X86_64));
            assert (available.size == 1 && available[0].id == "non-async");
        } catch (Error e) {
            assert_not_reached ();
        }
    }

    private void test_gitlab_release_page () {
        var content = fixture ("gitlab", "release.json").replace ("ProtonPlus.flatpak", "ProtonPlus.tar.gz");
        var result = new GitLabReleaseSource ().parse_response (
            definition (SourceType.GITLAB), content, 3, 25
        );
        assert (result.succeeded);
        var page = result.require_page ();
        assert (page.releases.size == 1);
        var release = page.releases[0];
        assert (release.upstream_release_id == "3001");
        assert (release.source_tag == "v0.6.0");
        assert (release.asset.name == "ProtonPlus.tar.gz");
        assert (release.asset.download_url == "https://gitlab.com/example/project/-/releases/v0.6.0/downloads/ProtonPlus.tar.gz");
        assert (release.asset.download_size == 84);
        assert (release.asset.digest == "sha256:gitlab");
        assert (release.page_url == "https://gitlab.com/example/project/-/releases/v0.6.0");
        assert (page.next_page == 4);
    }

    private void test_forgejo_release_page () {
        var result = new ForgejoReleaseSource ().parse_response (
            definition (SourceType.FORGEJO), fixture ("forgejo", "release.json"), 1, 25
        );
        assert (result.succeeded);
        var page = result.require_page ();
        assert (page.releases.size == 1);
        var release = page.releases[0];
        assert (release.upstream_release_id == "4001");
        assert (release.source_tag == "GE-Proton8-26");
        assert (release.asset.name == "Wine-GE-Proton8-26.tar.xz");
        assert (release.asset.download_url == "https://codeberg.org/example/project/releases/download/GE-Proton8-26/Wine-GE-Proton8-26.tar.xz");
        assert (release.asset.download_size == 126);
        assert (release.asset.digest == "sha256:forgejo");
        assert (release.download_size == 126);
    }

    private class NightlyFixtureSource : GitHubActionsReleaseSource {
        public string asset_prefix;
        public string endpoint;
        public string id;
        public int artifact_requests = 0;
        public bool artifacts_available = true;

        protected override async Utils.Web.Response request_page (string url, int page, int limit, Cancellable? cancellable = null) {
            assert (page == 1 && limit == 5);
            assert (url == endpoint + "?branch=master&event=push&status=success");
            return new Utils.Web.Response () {
                code = ReturnCode.VALID_REQUEST,
                body = fixture ("github-actions", asset_prefix + "-nightly-runs.json")
            };
        }

        protected override async Utils.Web.Response request_artifacts (string url, Cancellable? cancellable = null) {
            artifact_requests++;
            var prefix = endpoint.split ("/actions/workflows/", 2)[0] + "/actions/runs/";
            if (url == prefix + id + "/artifacts") {
                var expiry = new DateTime.now_utc ().add_days (1).format_iso8601 ();
                return new Utils.Web.Response () {
                    code = ReturnCode.VALID_REQUEST,
                    body = artifacts_available
                        ? fixture ("github-actions", asset_prefix + "-nightly-artifacts.json").replace ("@EXPIRES@", expiry)
                        : "{\"artifacts\":[]}"
                };
            }

            var expired_run = (int64.parse (id) - 5).to_string ();
            var duplicate_run = (int64.parse (id) - 4).to_string ();
            assert (url == prefix + expired_run + "/artifacts" ||
                    (!artifacts_available && url == prefix + duplicate_run + "/artifacts"));
            var expired_asset = asset_prefix + "-master-" + string.nfill (40, 'd');
            var response_body = "{\"artifacts\":[{\"name\":\"%s\",\"expired\":true}]}".printf (expired_asset);
            return new Utils.Web.Response () {
                code = ReturnCode.VALID_REQUEST,
                body = response_body
            };
        }
    }

    private class StableComponentSource : Object, ReleaseSource {
        public int requests = 0;

        public async Models.Tools.ReleasePageResult fetch_page (
            ProviderDefinition definition, int requested_page, int limit, Cancellable? cancellable = null
        ) {
            requests++;
            var release = new Models.Release ("v2.0", "", "", new Models.Assets.Asset (
                "fixture.tar.gz", "https://fixtures.invalid/stable.tar.gz"
            ), "", null, "1", "v2.0");
            var releases = new Gee.LinkedList<Models.Release> ();
            releases.add (release);
            return Models.Tools.ReleasePageResult.success (new Models.Tools.ReleasePage (releases, 2, false));
        }
    }

    private async void check_nightly_artifact (
        string prefix, string provider_id, string run_id, string commit, int64 size, string digest
    ) {
        var definition = new ProviderRegistry ().get_by_id (provider_id);
        assert (definition.preview_feed != null && definition.supports_previews);
        var registry = new ProviderRegistry ();
        assert (registry.get_by_id (prefix + "-nightly") == null);
        var source = new NightlyFixtureSource () {
            asset_prefix = prefix,
            endpoint = definition.preview_feed.endpoint,
            id = run_id
        };
        var stable_source = new StableComponentSource ();
        var launcher = new Models.Launcher ("Lutris fixture", Models.Launcher.InstallationTypes.SYSTEM, "", {}, "lutris");
        var group = new Models.Group ("Fixture", "", "", launcher);
        var tool = new Models.Tools.ProviderTool.with_catalog (
            definition, stable_source, group, definition.get_install_layout ("default"), source
        );
        var catalog = tool.release_catalog;
        var latest = yield catalog.fetch_latest_eligible_release ();
        assert (latest.succeeded && latest.require_release ().source_tag == "v2.0");
        assert (stable_source.requests == 1 && source.artifact_requests == 0);
        var preview_latest = yield catalog.preview_catalog.fetch_latest_eligible_release ();
        assert (preview_latest.succeeded && !preview_latest.has_release && source.artifact_requests == 0);
        var result = yield catalog.preview_catalog.load (true);
        assert (result.succeeded && stable_source.requests == 1 && source.artifact_requests == 2);
        assert (catalog.releases.is_empty && catalog.preview_catalog.releases.size == 1);
        var restored = new Models.Tools.ProviderTool.with_catalog (
            definition, stable_source, group, definition.get_install_layout ("default"), source
        );
        var cached = yield restored.release_catalog.preview_catalog.load (false);
        assert (cached.succeeded && cached.releases.size == 1 && cached.releases[0].is_preview);
        assert (source.artifact_requests == 2 && stable_source.requests == 1);
        assert (result.releases.size == 1 && !catalog.preview_catalog.has_more);
        var release = result.releases[0];
        var asset_name = "%s-master-%s.zip".printf (prefix, commit);
        assert (release.title == commit && release.source_tag == commit && release.is_preview);
        assert (release.upstream_release_id == run_id && release.variants.size == 1);
        assert (release.asset.name == asset_name && release.asset.download_size == size);
        assert (release.asset.digest == "sha256:" + digest && release.variants[0].resolved_asset () == release.asset);
        assert (release.asset.download_url.has_suffix ("/actions/runs/" + run_id + "/" + asset_name));

        source.artifacts_available = false;
        var refreshed = yield restored.release_catalog.preview_catalog.refresh ();
        assert (refreshed.succeeded && refreshed.releases.is_empty && stable_source.requests == 1);
    }

    private async void check_nightly_artifacts () {
        var previous_cache = Globals.CACHE_PATH;
        try {
            Globals.CACHE_PATH = DirUtils.make_tmp ("protonplus-nightly-preview-test-XXXXXX");
        } catch (FileError error) {
            assert_not_reached ();
        }
        yield check_nightly_artifact ("dxvk", "dxvk-doitsujin", "46725140979",
            "c5a1e6355114b03cea7782f9eb14abd129e218e3", 51497064,
            "abe103ed9fcf69208fcf2787315a7e4db0e2f2c438f7b6a8c89694caac2dd185");
        yield check_nightly_artifact ("vkd3d-proton", "vkd3d-proton", "46696452454",
            "55a2e43b6048304aa3f4ef0f8b71c46762a926b6", 9965188,
            "34b245b3e9991889e163e532a790247ef95b7b47d54d6e6131920a5f1fd2e60a");
        assert (yield Utils.Filesystem.delete_directory (Globals.CACHE_PATH));
        Globals.CACHE_PATH = previous_cache;
    }

    private void test_nightly_artifact_selection () {
        var loop = new MainLoop ();
        check_nightly_artifacts.begin ((obj, result) => {
            check_nightly_artifacts.end (result);
            loop.quit ();
        });
        loop.run ();
    }

    private void test_github_actions_release_page () {
        var definition = new ProviderRegistry ().get_by_id ("proton-tkg");
        assert (definition != null);
        var result = new GitHubActionsReleaseSource ().parse_response (
            (!) definition, fixture ("github-actions", "run.json"), 1, 25
        );
        assert (result.succeeded);
        var page = result.require_page ();
        assert (page.releases.size == 1);
        var release = page.releases[0];
        assert (release.kind == ProtonPlus.Models.Release.Kind.GITHUB_ACTION);
        assert (release.upstream_release_id == "5001");
        assert (release.asset.name == "proton-tkg-build.zip");
        assert (release.asset.download_url == "https://nightly.link/Frogging-Family/wine-tkg-git/actions/runs/5001/proton-tkg-build.zip");
        assert (release.asset.download_size == 0);
        assert (release.artifacts_url == "https://api.github.com/repos/example/project/actions/runs/5001/artifacts");
        assert (release.variants.size == 1);
        assert (release.variants[0].id == "standard");
        assert (release.variants[0].name == "default");
        assert (release.variants[0].is_default);
        assert (release.variants[0].download_url == release.asset.download_url);
    }

    private void test_github_actions_definition_filters () {
        var filtered = new ProviderDefinition (new ProviderConfig () {
            category = Category.PROTON,
            source_type = SourceType.GITHUB_ACTIONS,
            provider_id = "filtered-actions",
            title = "Fixture provider",
            description = "",
            endpoint = "https://example.test/releases",
            repository_url = "https://example.test/source",
            sort_priority = 1,
            variants = { new VariantDefinition ("standard", "default", "$release_name", true) },
            install_layouts = { InstallLayout.template ("default", "$release_name") },
            asset_filters = { "73" },
            url_template = "https://example.test/artifacts/{id}/fixture-action.zip?signature=example",
            single_archive_releases = true
        });
        var filtered_result = new GitHubActionsReleaseSource ().parse_response (
            filtered, fixture ("github-actions", "run.json"), 1, 25
        );
        assert (filtered_result.succeeded && filtered_result.require_page ().releases.size == 1);

        var excluded = new ProviderDefinition (new ProviderConfig () {
            category = Category.PROTON,
            source_type = SourceType.GITHUB_ACTIONS,
            provider_id = "excluded-actions",
            title = "Fixture provider",
            description = "",
            endpoint = "https://example.test/releases",
            repository_url = "https://example.test/source",
            sort_priority = 1,
            variants = { new VariantDefinition ("standard", "default", "$release_name", true) },
            install_layouts = { InstallLayout.template ("default", "$release_name") },
            asset_exclusions = { "73" },
            url_template = "https://example.test/artifacts/{id}/fixture-action.zip?signature=example",
            single_archive_releases = true
        });
        var excluded_result = new GitHubActionsReleaseSource ().parse_response (
            excluded, fixture ("github-actions", "run.json"), 1, 25
        );
        assert (excluded_result.succeeded && excluded_result.require_page ().releases.size == 0);
    }

    private void test_github_definition_filters () {
        var filtered = new ProviderDefinition (new ProviderConfig () {
            category = Category.WINE,
            source_type = SourceType.GITHUB,
            provider_id = "filtered",
            title = "Filtered",
            description = "",
            endpoint = "https://example.test/releases",
            repository_url = "https://example.test/source",
            sort_priority = 1,
            variants = { new VariantDefinition ("standard", "default", "$release_name", true) },
            install_layouts = { InstallLayout.template ("default", "$release_name") },
            asset_filters = { "proton" }
        });
        var filtered_result = new GitHubReleaseSource ().parse_response (filtered, fixture ("github", "release.json"), 1, 25);
        assert (filtered_result.succeeded && filtered_result.require_page ().releases.size == 0);

        var excluded = new ProviderDefinition (new ProviderConfig () {
            category = Category.WINE,
            source_type = SourceType.GITHUB,
            provider_id = "excluded",
            title = "Excluded",
            description = "",
            endpoint = "https://example.test/releases",
            repository_url = "https://example.test/source",
            sort_priority = 1,
            variants = { new VariantDefinition ("standard", "default", "$release_name", true) },
            install_layouts = { InstallLayout.template ("default", "$release_name") },
            asset_exclusions = { "GE-Proton" }
        });
        var excluded_result = new GitHubReleaseSource ().parse_response (excluded, fixture ("github", "release.json"), 1, 25);
        assert (excluded_result.succeeded && excluded_result.require_page ().releases.size == 0);
    }

    private void test_github_incomplete_assets () {
        var result = new GitHubReleaseSource ().parse_response (
            policy_definition (SourceType.GITHUB), fixture ("github", "incomplete-assets.json"), 1, 25
        );
        assert (result.succeeded);
        var page = result.require_page ();
        assert (page.releases.size == 1);
        var release = page.releases[0];
        assert (release.source_tag == "v-mixed");
        assert (release.asset.name == "v-mixed-default.tar.gz");
        assert (release.asset.download_url == "https://example.test/github/v-mixed-default.tar.gz");
        assert (release.asset.download_url != "");
        assert (release.variants[0].is_default);
        assert (release.variants[0].download_url == "https://example.test/github/v-mixed-default.tar.gz");
        assert (release.variants[0].download_url != "");

        var fallback_result = new GitHubReleaseSource ().parse_response (
            definition (SourceType.GITHUB), fixture ("github", "incomplete-assets.json"), 1, 25
        );
        assert (fallback_result.succeeded);
        assert (fallback_result.require_page ().releases.size == 0);
    }

    private void test_forgejo_incomplete_assets () {
        var result = new ForgejoReleaseSource ().parse_response (
            policy_definition (SourceType.FORGEJO), fixture ("forgejo", "incomplete-assets.json"), 1, 25
        );
        assert (result.succeeded);
        var page = result.require_page ();
        assert (page.releases.size == 1);
        var release = page.releases[0];
        assert (release.source_tag == "v-mixed");
        assert (release.asset.name == "v-mixed-default.tar.gz");
        assert (release.asset.download_url == "https://example.test/forgejo/v-mixed-default.tar.gz");
        assert (release.asset.download_url != "");
        assert (release.variants[0].is_default);
        assert (release.variants[0].download_url == release.asset.download_url);
        assert (release.variants[0].download_url != "");

        var fallback_result = new ForgejoReleaseSource ().parse_response (
            definition (SourceType.FORGEJO), fixture ("forgejo", "incomplete-assets.json"), 1, 25
        );
        assert (fallback_result.succeeded);
        assert (fallback_result.require_page ().releases.size == 0);
    }

    private void test_gitlab_incomplete_assets () {
        var result = new GitLabReleaseSource ().parse_response (
            policy_definition (SourceType.GITLAB), fixture ("gitlab", "incomplete-assets.json"), 1, 25
        );
        assert (result.succeeded);
        var page = result.require_page ();
        assert (page.releases.size == 1);
        var release = page.releases[0];
        assert (release.source_tag == "v-mixed");
        assert (release.asset.name == "v-mixed-default.tar.gz");
        assert (release.asset.download_url == "https://example.test/gitlab/v-mixed-default.tar.gz");
        assert (release.asset.download_url != "");
        assert (release.variants[0].is_default);
        assert (release.variants[0].download_url == release.asset.download_url);
        assert (release.variants[0].download_url != "");

        var fallback_result = new GitLabReleaseSource ().parse_response (
            definition (SourceType.GITLAB), fixture ("gitlab", "incomplete-assets.json"), 1, 25
        );
        assert (fallback_result.succeeded);
        assert (fallback_result.require_page ().releases.size == 0);
    }

    private void test_github_compatible_default_variant_assets () {
        var response = "[{\"id\":42,\"tag_name\":\"v1\",\"body\":\"notes\",\"html_url\":\"https://example.test/v1\",\"created_at\":\"2026-07-25T12:34:56Z\",\"assets\":[{\"name\":\"v1-first.tar.gz\",\"browser_download_url\":\"https://example.test/v1-first.tar.gz\",\"size\":10},{\"name\":\"v1-default.tar.gz\",\"browser_download_url\":\"https://example.test/v1-default.tar.gz\",\"size\":20}]}]";
        var github_result = new GitHubReleaseSource ().parse_response (
            policy_definition (SourceType.GITHUB), response, 1, 25
        );
        var forgejo_result = new ForgejoReleaseSource ().parse_response (
            policy_definition (SourceType.FORGEJO), response, 1, 25
        );

        assert (github_result.succeeded && forgejo_result.succeeded);
        var github = github_result.require_page ().releases[0];
        var forgejo = forgejo_result.require_page ().releases[0];
        assert (github.upstream_release_id == "42" && github.source_tag == "v1");
        assert (github.asset.name == "v1-default.tar.gz" && github.download_size == 20);
        assert (forgejo.asset.name == "v1-default.tar.gz" && forgejo.download_size == 20);
        assert (github.variants[0].download_url == "https://example.test/v1-default.tar.gz");
        assert (forgejo.variants[0].download_url == "https://example.test/v1-default.tar.gz");
    }

    private void test_missing_default_asset_fails_closed () {
        var github_response = "[{\"id\":42,\"tag_name\":\"v1\",\"assets\":[{\"name\":\"v1-first.tar.gz\",\"browser_download_url\":\"https://example.test/v1-first.tar.gz\"}]}]";
        var github_result = new GitHubReleaseSource ().parse_response (
            policy_definition (SourceType.GITHUB), github_response, 1, 25
        );
        var forgejo_result = new ForgejoReleaseSource ().parse_response (
            policy_definition (SourceType.FORGEJO), github_response, 1, 25
        );
        assert (github_result.succeeded && forgejo_result.succeeded);
        assert (github_result.require_page ().releases.size == 0);
        assert (forgejo_result.require_page ().releases.size == 0);

        var gitlab_response = "[{\"id\":42,\"tag_name\":\"v1\",\"_links\":{},\"assets\":{\"links\":[{\"name\":\"v1-first.tar.gz\",\"direct_asset_url\":\"https://example.test/v1-first.tar.gz\"}]}}]";
        var gitlab_result = new GitLabReleaseSource ().parse_response (
            policy_definition (SourceType.GITLAB), gitlab_response, 1, 25
        );
        assert (gitlab_result.succeeded);
        assert (gitlab_result.require_page ().releases.size == 0);
    }

    private void test_single_archive_fallback () {
        var github_response = "[{\"id\":42,\"tag_name\":\"v1\",\"assets\":[{\"name\":\"renamed.tar.gz\",\"browser_download_url\":\"https://example.test/renamed.tar.gz\"}]}]";
        var result = new GitHubReleaseSource ().parse_response (
            definition (SourceType.GITHUB), github_response, 1, 25
        );
        assert (result.succeeded);
        assert (result.require_page ().releases.size == 1);
        var release = result.require_page ().releases[0];
        assert (release.asset.name == "renamed.tar.gz");
        assert (release.variants[0].download_url == release.asset.download_url);
    }

    private void test_github_alternate_variant_format () {
        var alternate_definition = new ProviderDefinition (new ProviderConfig () {
            category = Category.PROTON,
            source_type = SourceType.GITHUB,
            provider_id = "alternate-format",
            title = "Alternate format",
            description = "",
            endpoint = "https://example.test/releases",
            repository_url = "https://example.test/source",
            sort_priority = 1,
            variants = {
                new VariantDefinition (
                    "x86", "x86", "$release_name-x86_64", true,
                    null, { "$release_name" }
                )
            },
            install_layouts = { InstallLayout.template ("default", "$release_name") }
        });

        var base_response = "[{\"id\":42,\"tag_name\":\"v1\",\"assets\":[{\"name\":\"v1.tar.gz\",\"browser_download_url\":\"https://example.test/v1.tar.gz\"}]}]";
        var base_result = new GitHubReleaseSource ().parse_response (
            alternate_definition, base_response, 1, 25
        );
        assert (base_result.succeeded);
        assert (base_result.require_page ().releases.size == 1);
        assert (base_result.require_page ().releases[0].variants[0].download_url == "https://example.test/v1.tar.gz");

        var suffixed_response = "[{\"id\":43,\"tag_name\":\"v2\",\"assets\":[{\"name\":\"v2-x86_64.tar.gz\",\"browser_download_url\":\"https://example.test/v2-x86_64.tar.gz\"}]}]";
        var suffixed_result = new GitHubReleaseSource ().parse_response (
            alternate_definition, suffixed_response, 1, 25
        );
        assert (suffixed_result.succeeded);
        assert (suffixed_result.require_page ().releases.size == 1);
        assert (suffixed_result.require_page ().releases[0].variants[0].download_url == "https://example.test/v2-x86_64.tar.gz");

        var both_response = "[{\"id\":44,\"tag_name\":\"v3\",\"assets\":[{\"name\":\"v3.tar.gz\",\"browser_download_url\":\"https://example.test/v3.tar.gz\"},{\"name\":\"v3-x86_64.tar.gz\",\"browser_download_url\":\"https://example.test/v3-x86_64.tar.gz\"}]}]";
        var both_result = new GitHubReleaseSource ().parse_response (
            alternate_definition, both_response, 1, 25
        );
        assert (both_result.succeeded);
        assert (both_result.require_page ().releases.size == 1);
        assert (both_result.require_page ().releases[0].asset.name == "v3-x86_64.tar.gz");
    }

    private void test_github_compatible_stable_release_policy () {
        var response = fixture ("github", "release-policy.json");
        var github_result = new GitHubReleaseSource ().parse_response (
            definition (SourceType.GITHUB), response, 1, 25
        );
        var forgejo_result = new ForgejoReleaseSource ().parse_response (
            definition (SourceType.FORGEJO), response, 1, 25
        );

        assert (github_result.succeeded && forgejo_result.succeeded);
        var github = github_result.require_page ();
        var forgejo = forgejo_result.require_page ();
        assert (github.releases.size == 1 && forgejo.releases.size == 1);
        assert (github.releases[0].source_tag == "GE-Proton10-1");
        assert (forgejo.releases[0].source_tag == "GE-Proton10-1");
    }

    private void test_github_compatible_validation_and_skipped_releases () {
        var invalid = new GitHubReleaseSource ().parse_response (
            definition (SourceType.GITHUB), fixture ("github", "invalid.json"), 1, 25
        );
        assert (!invalid.succeeded && invalid.code == ReturnCode.INVALID_DATA && invalid.page == null);

        var wrong_root = new ForgejoReleaseSource ().parse_response (
            definition (SourceType.FORGEJO), "{}", 1, 25
        );
        assert (!wrong_root.succeeded && wrong_root.code == ReturnCode.INVALID_DATA && wrong_root.page == null);

        var gitlab_missing_assets = new GitLabReleaseSource ().parse_response (
            definition (SourceType.GITLAB), fixture ("gitlab", "missing-fields.json"), 1, 25
        );
        assert (gitlab_missing_assets.succeeded && gitlab_missing_assets.require_page ().releases.size == 0);

        var skipped = new GitHubReleaseSource ().parse_response (
            definition (SourceType.GITHUB),
            "[{\"tag_name\":\"v1\",\"assets\":[]},{\"tag_name\":\"v2\",\"assets\":[{\"name\":\"notes.txt\",\"browser_download_url\":\"https://example.test/notes.txt\",\"size\":1}]}]",
            7,
            2
        );
        assert (skipped.succeeded);
        var page = skipped.require_page ();
        assert (page.releases.size == 0 && page.next_page == 8 && page.has_more);
    }

    private void test_invalid_response_codes () {
        var github = new GitHubReleaseSource ().parse_response (definition (SourceType.GITHUB), "{}", 1, 25);
        assert (!github.succeeded && github.code == ReturnCode.INVALID_DATA && github.page == null);
        var gitlab = new GitLabReleaseSource ().parse_response (definition (SourceType.GITLAB), "not json", 1, 25);
        assert (!gitlab.succeeded && gitlab.code == ReturnCode.INVALID_DATA && gitlab.page == null);
        var forgejo = new ForgejoReleaseSource ().parse_response (definition (SourceType.FORGEJO), "{}", 1, 25);
        assert (!forgejo.succeeded && forgejo.code == ReturnCode.INVALID_DATA && forgejo.page == null);
        var actions = new GitHubActionsReleaseSource ().parse_response (definition (SourceType.GITHUB_ACTIONS), "[]", 1, 25);
        assert (!actions.succeeded && actions.code == ReturnCode.INVALID_DATA && actions.page == null);
    }

    private void test_empty_pages () {
        var github_result = new GitHubReleaseSource ().parse_response (definition (SourceType.GITHUB), "[]", 8, 25);
        assert (github_result.succeeded);
        var github = github_result.require_page ();
        assert (github.releases.size == 0);
        assert (github.next_page == 9);
        assert (!github.has_more);

        var forgejo_result = new ForgejoReleaseSource ().parse_response (definition (SourceType.FORGEJO), "[]", 8, 25);
        assert (forgejo_result.succeeded);
        var forgejo = forgejo_result.require_page ();
        assert (forgejo.releases.size == 0);
        assert (forgejo.next_page == 9);
        assert (!forgejo.has_more);

        var actions_result = new GitHubActionsReleaseSource ().parse_response (
            definition (SourceType.GITHUB_ACTIONS), "{\"workflow_runs\":[]}", 8, 25
        );
        assert (actions_result.succeeded);
        var actions = actions_result.require_page ();
        assert (actions.releases.size == 0);
        assert (actions.next_page == 9);
        assert (!actions.has_more);
    }
}
