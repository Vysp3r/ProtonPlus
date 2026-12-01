namespace AppTests.ReleaseCatalogTest {
    using GLib;
    using ProtonPlus;
    using ProtonPlus.Models;
    using ProtonPlus.Models.Providers;
    using ProtonPlus.Providers.Sources;

    private class PreviewPageSource : Object, ReleaseSource {
        public string preview_fixture = "cachyos-nightly.json";
        public Gee.ArrayList<int> requests = new Gee.ArrayList<int> ();

        public async Models.Tools.ReleasePageResult fetch_page (
            ProviderDefinition definition, int requested_page, int limit
        ) {
            requests.add (requested_page);
            var filename = requested_page == 1 ? preview_fixture : "cachyos-stable.json";
            var body = Utils.Filesystem.get_file_content (Path.build_filename ("fixtures", "providers", "github", filename));
            assert (body != "");
            return new GitHubReleaseSource ().parse_response (definition, body, requested_page, requested_page == 1 ? 1 : limit);
        }
    }

    public void register_tests () {
        Test.add_func ("/release-catalog/latest-skips-preview-only-page", test_latest_skips_preview_only_page);
        Test.add_func ("/release-catalog/preview-cache-round-trip", test_preview_cache_round_trip);
        Test.add_func ("/release-catalog/cache-timestamp-fresh", test_cache_timestamp_fresh);
        Test.add_func ("/release-catalog/cache-timestamp-expired", test_cache_timestamp_expired);
        Test.add_func ("/release-catalog/cache-timestamp-invalid", test_cache_timestamp_invalid);
        Test.add_func ("/release-catalog/cache-timestamp-future", test_cache_timestamp_future);
    }

    private void test_latest_skips_preview_only_page () {
        var source = new PreviewPageSource ();
        var definition = new ProviderRegistry ().get_by_id ("proton-cachyos");
        var catalog = new ReleaseCatalog ("preview-fixture", "Fixture", definition, source);
        var loop = new MainLoop ();
        catalog.fetch_latest_eligible_release.begin ((obj, result) => {
            var lookup = catalog.fetch_latest_eligible_release.end (result);
            assert (lookup.succeeded && lookup.require_release ().source_tag == "cachyos-11.0-20261201-base");
            assert (!lookup.require_release ().is_preview);
            assert (source.requests.size == 2 && source.requests[0] == 1 && source.requests[1] == 2);
            assert (catalog.releases.is_empty && catalog.page == 1 && catalog.last_updated == "");
            loop.quit ();
        });
        loop.run ();
    }

    private void test_preview_cache_round_trip () {
        var loop = new MainLoop ();
        check_preview_cache.begin ((obj, result) => {
            check_preview_cache.end (result);
            loop.quit ();
        });
        loop.run ();
    }

    private async void check_preview_cache () {
        var old_cache_path = Globals.CACHE_PATH;
        try {
            Globals.CACHE_PATH = DirUtils.make_tmp ("protonplus-preview-cache-XXXXXX");
        } catch (FileError error) {
            assert_not_reached ();
        }

        var definition = new ProviderRegistry ().get_by_id ("proton-cachyos");
        var source = new PreviewPageSource ();
        var catalog = new ReleaseCatalog ("preview-fixture", "Fixture", definition, source);
        var loaded = yield catalog.load (false);
        assert (loaded.succeeded && loaded.releases.size == 2 && catalog.page == 3 && !catalog.has_more);
        assert (loaded.releases[0].is_preview && !loaded.releases[1].is_preview);
        assert (catalog.latest_stable_release () == loaded.releases[1]);

        var restored_catalog = new ReleaseCatalog ("preview-fixture", "Fixture", definition, source);
        var restored = yield restored_catalog.load (false);
        assert (source.requests.size == 2);
        assert (restored.succeeded && restored.releases.size == 2 && restored_catalog.page == 3);
        var preview = restored.releases[0];
        assert (preview.is_preview && !restored.releases[1].is_preview);
        assert (preview.source_tag == loaded.releases[0].source_tag);
        assert (preview.upstream_release_id == loaded.releases[0].upstream_release_id);
        assert (preview.variants[2].asset?.name == loaded.releases[0].variants[2].asset?.name);
        assert (preview.variants[2].compatibility.equals (loaded.releases[0].variants[2].compatibility));
        assert (restored_catalog.latest_stable_release () == restored.releases[1]);

        source.preview_fixture = "cachyos-nightly-republished.json";
        var refreshed = yield restored_catalog.refresh ();
        assert (refreshed.succeeded && source.requests.size == 4);
        assert (refreshed.releases[0].is_preview && refreshed.releases[0].upstream_release_id == "465356077");
        assert (restored_catalog.latest_stable_release () == refreshed.releases[1]);

        // Legacy CachyOS snapshots contain only stable releases and store
        // the old asset templates. Even a fresh snapshot must be refreshed.
        var legacy_json = loaded.releases[1].to_json ();
        var legacy_variants = legacy_json.get_array_member ("variants");
        for (var index = 0; index < legacy_variants.get_length (); index++) {
            var variant = legacy_variants.get_object_element (index);
            var format = variant.get_string_member ("format");
            variant.set_string_member ("format", format.replace ("$release_name", "$tag_name"));
        }
        var legacy_release = Release.from_json (legacy_json);
        assert (legacy_release != null && !legacy_release.is_preview);
        var legacy_releases = new Gee.LinkedList<Release> ();
        legacy_releases.add (legacy_release);
        var legacy_cache = new ReleaseCatalogCache ("legacy-preview-fixture", "Legacy Fixture");
        var fresh_timestamp = new DateTime.now_local ().format_iso8601 ();
        assert (yield legacy_cache.save (new ReleaseCatalogSnapshot (legacy_releases, 2, false, fresh_timestamp)));
        var legacy_catalog = new ReleaseCatalog ("legacy-preview-fixture", "Legacy Fixture", definition, source);
        var migrated = yield legacy_catalog.load (false);
        assert (migrated.succeeded && migrated.releases.size == 2 && source.requests.size == 6);
        assert (migrated.releases[0].is_preview && legacy_catalog.latest_stable_release () == migrated.releases[1]);
        assert (migrated.releases[1].upstream_release_id == legacy_release.upstream_release_id);
        assert (migrated.releases[1].asset.name == legacy_release.asset.name);

        assert (yield Utils.Filesystem.delete_directory (Globals.CACHE_PATH));
        Globals.CACHE_PATH = old_cache_path;
    }

    private DateTime fixed_now () {
        var now = new DateTime.from_iso8601 ("2026-08-30T12:00:00Z", null);
        assert (now != null);
        return (!) now;
    }

    private void test_cache_timestamp_fresh () {
        var now = fixed_now ();
        var updated = now.add_minutes (-59);
        assert (ReleaseCatalog.cache_timestamp_is_fresh (updated.format_iso8601 (), now));
    }

    private void test_cache_timestamp_expired () {
        var now = fixed_now ();
        var updated = now.add_hours (-1);
        assert (!ReleaseCatalog.cache_timestamp_is_fresh (updated.format_iso8601 (), now));
    }

    private void test_cache_timestamp_invalid () {
        var now = fixed_now ();
        assert (!ReleaseCatalog.cache_timestamp_is_fresh ("", now));
        assert (!ReleaseCatalog.cache_timestamp_is_fresh ("not-a-timestamp", now));
    }

    private void test_cache_timestamp_future () {
        var now = fixed_now ();
        var updated = now.add_minutes (1);
        assert (!ReleaseCatalog.cache_timestamp_is_fresh (updated.format_iso8601 (), now));
    }
}
