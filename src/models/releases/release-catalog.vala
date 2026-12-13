namespace ProtonPlus.Models {
    // Owns the complete remote browse state for exactly one Tool instance.
    // Provider adapters remain stateless: they normalize a requested page and
    // this class applies the result to the catalog and its persisted snapshot.
    public class ReleaseCatalog : Object {
        public const int RELEASE_PAGE_SIZE = 25;
        public const int64 CACHE_TTL = TimeSpan.HOUR;

        private const uint LOOKUP_DEADLINE_MS = 30000;
        private static Gee.HashMap<string, SharedLookup>? active_lookups;

        private class SharedLookup : Object {
            public Cancellable cancellable = new Cancellable ();
            public ReleaseLookupResult? result;
            public int consumers;
            public signal void completed ();
        }

        public class LatestLookupBatch : Object {
            internal Gee.HashMap<string, ReleaseLookupResult> results = new Gee.HashMap<string, ReleaseLookupResult> ();
        }

        public class LatestLookupRequest : Object {
            internal Cancellable? cancellable;
            internal LatestLookupBatch? batch;
            internal uint deadline_ms;

            public LatestLookupRequest (Cancellable? cancellable = null, LatestLookupBatch? batch = null, uint deadline_ms = 0) {
                this.cancellable = cancellable;
                this.batch = batch;
                this.deadline_ms = deadline_ms == 0 ? LOOKUP_DEADLINE_MS : deadline_ms;
            }
        }

        private class BrowseDeadline : Object {
            public Cancellable cancellable = new Cancellable ();
            private Source timeout;

            public BrowseDeadline () {
                timeout = new TimeoutSource (LOOKUP_DEADLINE_MS);
                var token = cancellable;
                timeout.set_callback (() => {
                    token.cancel ();
                    return Source.REMOVE;
                });
                timeout.attach (MainContext.ref_thread_default ());
            }

            public void finish () {
                timeout.destroy ();
            }
        }

        private Providers.ProviderDefinition? definition;
        private ProtonPlus.Providers.Sources.ReleaseSource? release_source;
        private ReleaseCatalogCache? cache;
        private Release? static_release;
        private Release? installed_update_release;
        private string? _last_version = null;

        public Gee.LinkedList<Release> releases { get; private set; default = new Gee.LinkedList<Release> (); }
        public ReleaseCatalog? preview_catalog { get; private set; }
        public int page { get; private set; default = 1; }
        public bool has_more { get; private set; default = false; }
        public string last_updated { get; private set; default = ""; }
        public bool loading { get; private set; default = false; }

        public signal void releases_changed ();

        public Release? latest_stable_release () {
            return first_stable_release (releases);
        }

        internal Release? latest_release_for_installation () {
            return installed_update_release ?? latest_stable_release ();
        }

        // A successful update can discover a release absent from the browse snapshot.
        internal void record_installed_update (Release release) {
            installed_update_release = release;
        }

        private static Release? first_stable_release (Gee.Iterable<Release> candidates) {
            foreach (var release in candidates)
                if (!release.is_preview)
                    return release;
            return null;
        }

        public ReleaseCatalog (
            string tool_id,
            string tool_title,
            Providers.ProviderDefinition definition,
            ProtonPlus.Providers.Sources.ReleaseSource release_source,
            ReleaseCatalog? preview_catalog = null
        ) {
            this.definition = definition;
            this.release_source = release_source;
            this.preview_catalog = preview_catalog;
            this.cache = new ReleaseCatalogCache (tool_id, tool_title);
        }

        public ReleaseCatalog.with_static_release (Release release) {
            this.static_release = release;
        }

        public string? last_version {
            owned get {
                if (_last_version != null && _last_version.length > 0)
                    return _last_version;
                var last_release = latest_stable_release ();
                if (last_release == null || last_release.title == null || last_release.title == "")
                    return "";

                string title = last_release.title;
                try {
                    var regex = new GLib.Regex ("(\\d+[\\d\\.\\-]+?)(?:-[sS][lL][rR]|-[hH][dD][rR])?$", GLib.RegexCompileFlags.OPTIMIZE);
                    GLib.MatchInfo match;
                    if (regex.match (title, 0, out match)) {
                        string version = match.fetch (1);
                        if (version.has_suffix ("-"))
                            version = version.substring (0, version.length - 1);
                        _last_version = version;
                        return version;
                    }
                } catch (GLib.RegexError e) {
                    warning ("Could not parse the release version: %s", e.message);
                }
                return title;
            }
        }

        internal delegate void CachedBrowseReady ();

        public async ReleaseCatalogResult load (bool force_refresh) {
            return yield load_first_page (force_refresh, false);
        }

        internal async ReleaseCatalogResult load_with_cached_snapshot (CachedBrowseReady cached_ready) {
            return yield load_first_page (false, false, cached_ready);
        }

        // Installed release details are useful even after the browse snapshot
        // expires. Reading them does not publish browse state or query upstream.
        internal async Gee.List<Release>? read_cached_releases () {
            if (cache == null || Globals.CACHE_PATH == null || Globals.CACHE_PATH == "")
                return null;
            var snapshot = yield cache.load_snapshot (false);
            if (preview_catalog == null)
                return snapshot?.releases;

            var previews = yield preview_catalog.read_cached_releases ();
            if (snapshot == null)
                return previews;

            if (previews != null)
                snapshot.releases.add_all (previews);
            return snapshot.releases;
        }

        internal Gee.Iterable<Release> all_loaded_releases () {
            if (preview_catalog == null || preview_catalog.releases.is_empty)
                return releases;

            var combined = new Gee.ArrayList<Release> ();
            combined.add_all (releases);
            combined.add_all (preview_catalog.releases);
            return combined;
        }

        internal async ReleaseCatalogResult sync (ReleaseCatalog? refreshed_catalog) {
            if (refreshed_catalog == null || definition == null || refreshed_catalog.definition != definition)
                return yield load_first_page (true, true);

            yield begin_browse_request ();
            try {
                // Launcher targets have separate cache keys but share the release
                // page when they use the same provider definition.
                apply_snapshot (new ReleaseCatalogSnapshot (
                    refreshed_catalog.releases, refreshed_catalog.page, refreshed_catalog.has_more, refreshed_catalog.last_updated
                ));
                if (!yield save_snapshot ())
                    return ReleaseCatalogResult.failure (ReturnCode.FILESYSTEM_ERROR, releases);
                return ReleaseCatalogResult.success (releases);
            } finally {
                loading = false;
            }
        }

        private async ReleaseCatalogResult load_first_page (bool force_refresh, bool require_cache,
            CachedBrowseReady? cached_ready = null) {
            if (static_release != null) {
                if (releases.size == 0)
                    replace_releases (single_release (static_release));
                return ReleaseCatalogResult.success (releases);
            }

            yield begin_browse_request ();
            BrowseDeadline? deadline = null;
            try {
                if (!force_refresh && browse_snapshot_is_fresh ())
                    return ReleaseCatalogResult.success (releases);

                if (!force_refresh && releases.size == 0 && cache != null) {
                    var snapshot = yield cache.load ();
                    if (snapshot != null && cached_releases_match_definition (snapshot.releases)) {
                        apply_snapshot (snapshot);
                        if (browse_snapshot_is_fresh ())
                            return ReleaseCatalogResult.success (releases);
                    }
                }

                if (!force_refresh && last_updated != "" && !releases.is_empty && cached_ready != null)
                    cached_ready ();
                var previous_update = installed_update_release;
                deadline = new BrowseDeadline ();
                var page_result = yield fetch_initial_browse_pages (deadline.cancellable);
                if (deadline.cancellable.is_cancelled ())
                    return ReleaseCatalogResult.failure (ReturnCode.RELEASE_LOOKUP_TIMED_OUT, releases);
                if (!page_result.succeeded)
                    return ReleaseCatalogResult.failure (page_result.code, releases);
                var release_page = page_result.require_page ();

                // A successful empty preview feed may mean its artifacts
                // expired. Other refreshes can retain the previous snapshot.
                if (release_page.releases.is_empty && !releases.is_empty && !require_cache &&
                    definition?.preview_only != true)
                    return ReleaseCatalogResult.success (releases);

                if (installed_update_release == previous_update)
                    installed_update_release = null;
                apply_snapshot (new ReleaseCatalogSnapshot (
                    release_page.releases, release_page.next_page, release_page.has_more,
                    new DateTime.now_local ().format_iso8601 ()
                ));
                var saved = yield save_snapshot ();
                if (require_cache && !saved)
                    return ReleaseCatalogResult.failure (ReturnCode.FILESYSTEM_ERROR, releases);
                return ReleaseCatalogResult.success (releases);
            } finally {
                deadline?.finish ();
                loading = false;
            }
        }

        private async Tools.ReleasePageResult fetch_initial_browse_pages (Cancellable cancellable) {
            var result = yield fetch_page (1, cancellable);
            if (cancellable.is_cancelled ())
                return Tools.ReleasePageResult.failure (ReturnCode.RELEASE_LOOKUP_CANCELLED);
            if (!result.succeeded || definition == null || !definition.supports_previews || definition.preview_only ||
                preview_catalog != null)
                return result;

            // Include the first stable release so Browse can show Latest even
            // when the upstream starts with one or more pages of previews.
            var first_page = result.require_page ();
            var combined = first_page.releases;
            var cursor = first_page;
            while (cursor.has_more && first_stable_release (cursor.releases) == null) {
                result = yield fetch_page (cursor.next_page, cancellable);
                if (cancellable.is_cancelled ())
                    return Tools.ReleasePageResult.failure (ReturnCode.RELEASE_LOOKUP_CANCELLED);
                if (!result.succeeded)
                    return result;
                cursor = result.require_page ();
                combined.add_all (cursor.releases);
            }
            return Tools.ReleasePageResult.success (new Tools.ReleasePage (
                combined, cursor.next_page, cursor.has_more
            ));
        }

        public async ReleaseCatalogResult refresh () {
            return yield load (true);
        }

        public async ReleaseCatalogResult load_more () {
            return yield load_next_pages (null);
        }

        public async ReleaseCatalogResult load_more_in_channel (bool preview) {
            return yield load_next_pages (preview);
        }

        private async ReleaseCatalogResult load_next_pages (bool? preview) {
            var added = new Gee.LinkedList<Release> ();
            if (static_release != null)
                return ReleaseCatalogResult.success (added);

            yield begin_browse_request ();
            var deadline = new BrowseDeadline ();
            try {
                if (!has_more)
                    return ReleaseCatalogResult.success (added);

                var next_page = page;
                var more = has_more;
                bool matched = false;
                // Keep both channels in one snapshot. Publish the cursor and
                // rows together after reaching the requested channel or end.
                do {
                    var result = yield fetch_page (next_page, deadline.cancellable);
                    if (deadline.cancellable.is_cancelled ())
                        return ReleaseCatalogResult.failure (ReturnCode.RELEASE_LOOKUP_TIMED_OUT, releases);
                    if (!result.succeeded)
                        return ReleaseCatalogResult.failure (result.code, releases);
                    var fetched = result.require_page ();

                    added.add_all (fetched.releases);
                    next_page = fetched.next_page;
                    more = fetched.has_more;
                    matched = preview == null ||
                        fetched.releases.any_match ((release) => release.is_preview == preview);
                } while (more && !matched);

                releases.add_all (added);
                page = next_page;
                has_more = more;
                _last_version = null;
                releases_changed ();
                yield save_snapshot ();
                return ReleaseCatalogResult.success (added);
            } finally {
                deadline.finish ();
                loading = false;
            }
        }

        // A return to the same tool can overlap an earlier browse request.
        // Read or advance the cursor only after that request has finished saving.
        private async void begin_browse_request () {
            while (loading) {
                SourceFunc resume = begin_browse_request.callback;
                var handler = notify["loading"].connect (() => {
                    if (!loading && resume != null)
                        Idle.add ((owned) resume);
                });
                yield;
                disconnect (handler);
            }
            loading = true;
        }

        // Update discovery begins at upstream page one and leaves the browse
        // cursor and persisted snapshot untouched.
        public async ReleaseLookupResult fetch_latest_eligible_release () {
            return yield fetch_latest_for_update ();
        }

        public async ReleaseLookupResult fetch_latest_for_update (LatestLookupRequest? request = null) {
            // The request owns cancellation so the async task can return a
            // structured result even after its consumer's token is canceled.
            var cancellable = request?.cancellable;
            var batch = request?.batch;
            if (cancellable?.is_cancelled () == true)
                return ReleaseLookupResult.failure (ReturnCode.RELEASE_LOOKUP_CANCELLED);
            if (definition?.preview_only == true)
                return ReleaseLookupResult.empty ();
            if (static_release != null)
                return ReleaseLookupResult.found (static_release);
            if (definition == null || release_source == null)
                return ReleaseLookupResult.failure (ReturnCode.INVALID_CONFIGURATION);

            var feed = lookup_feed_key ();
            var previous = batch != null ? batch.results.get (feed) : null;
            if (previous != null)
                return previous;
            var context = MainContext.ref_thread_default ();
            var active_key = "%p:%s".printf (context, feed);
            if (active_lookups == null)
                active_lookups = new Gee.HashMap<string, SharedLookup> ();
            var shared = active_lookups.get (active_key);
            var initial = shared == null;
            if (shared == null) {
                shared = new SharedLookup ();
                active_lookups.set (active_key, shared);
            }
            shared.consumers++;

            SourceFunc? resume = fetch_latest_for_update.callback;
            SourceFunc wake = () => {
                if (resume != null) {
                    var dispatch = new IdleSource ();
                    dispatch.set_callback ((owned) resume);
                    dispatch.attach (context);
                }
                return Source.REMOVE;
            };
            var completed_handler = shared.completed.connect (() => { wake (); });
            var cancel_source = new CancellableSource (cancellable);
            cancel_source.set_callback (() => wake ());
            cancel_source.attach (context);
            var timed_out = false;
            var deadline = new TimeoutSource (request != null ? request.deadline_ms : LOOKUP_DEADLINE_MS);
            deadline.set_callback (() => {
                timed_out = true;
                return wake ();
            });
            deadline.attach (context);
            if (initial)
                run_shared_lookup.begin (shared);
            else if (shared.result != null)
                wake ();
            yield;

            cancel_source.destroy ();
            deadline.destroy ();
            shared.disconnect (completed_handler);
            shared.consumers--;
            if (shared.consumers == 0) {
                active_lookups.unset (active_key);
                if (shared.result == null)
                    shared.cancellable.cancel ();
            }
            if (cancellable?.is_cancelled () == true)
                return ReleaseLookupResult.failure (ReturnCode.RELEASE_LOOKUP_CANCELLED);
            var result = timed_out || shared.result == null
                ? ReleaseLookupResult.failure (ReturnCode.RELEASE_LOOKUP_TIMED_OUT) : (!) shared.result;
            if (batch != null && result.succeeded)
                batch.results.set (feed, result);
            return result;
        }

        private string lookup_feed_key () {
            // Definitions are shared across launcher targets. Stateless built-in
            // adapters are interchangeable, injected sources have their own identity.
            var type = release_source.get_type ();
            if (type == typeof (ProtonPlus.Providers.Sources.GitHubReleaseSource) ||
                type == typeof (ProtonPlus.Providers.Sources.GitHubActionsReleaseSource) ||
                type == typeof (ProtonPlus.Providers.Sources.GitLabReleaseSource) ||
                type == typeof (ProtonPlus.Providers.Sources.ForgejoReleaseSource) ||
                type == typeof (ProtonPlus.Providers.Sources.TinkerGameReleaseSource))
                return "%p:%s".printf (definition, type.name ());
            return "%p:%p".printf (definition, release_source);
        }

        private async void run_shared_lookup (SharedLookup shared) {
            var timeout = new TimeoutSource (LOOKUP_DEADLINE_MS);
            timeout.set_callback (() => {
                finish_shared_lookup (shared, ReleaseLookupResult.failure (ReturnCode.RELEASE_LOOKUP_TIMED_OUT));
                shared.cancellable.cancel ();
                return Source.REMOVE;
            });
            timeout.attach (MainContext.ref_thread_default ());
            var result = yield discover_latest (shared.cancellable);
            timeout.destroy ();
            if (shared.result == null)
                finish_shared_lookup (shared, shared.cancellable.is_cancelled ()
                    ? ReleaseLookupResult.failure (ReturnCode.RELEASE_LOOKUP_CANCELLED) : result);
        }

        private static void finish_shared_lookup (SharedLookup shared, ReleaseLookupResult result) {
            shared.result = result;
            shared.completed ();
        }

        private async ReleaseLookupResult discover_latest (Cancellable cancellable) {
            var requested_page = 1;
            while (true) {
                var page_result = yield fetch_page (requested_page, cancellable);
                if (cancellable.is_cancelled ())
                    return ReleaseLookupResult.failure (ReturnCode.RELEASE_LOOKUP_CANCELLED);
                if (!page_result.succeeded)
                    return ReleaseLookupResult.failure (page_result.code);
                var release_page = page_result.require_page ();
                var stable = first_stable_release (release_page.releases);
                if (stable != null)
                    return ReleaseLookupResult.found (stable);
                if (!release_page.has_more)
                    return ReleaseLookupResult.empty ();
                requested_page = release_page.next_page;
            }
        }

        internal async ReleaseLookupResult fetch_release_by_tag (string tag, Cancellable cancellable) {
            var github = release_source as ProtonPlus.Providers.Sources.GitHubReleaseSource;
            if (github == null)
                return ReleaseLookupResult.failure (ReturnCode.UNSUPPORTED_OPERATION);
            return yield github.fetch_tag (definition, tag, cancellable);
        }

        internal async ReleaseLookupResult find_recorded_release (string tag, string id, Cancellable cancellable) {
            if (cancellable.is_cancelled ())
                return ReleaseLookupResult.failure (ReturnCode.RELEASE_LOOKUP_CANCELLED);
            if (static_release != null)
                return recorded_release_matches (static_release, tag, id)
                    ? ReleaseLookupResult.found (static_release) : ReleaseLookupResult.empty ();
            foreach (var release in all_loaded_releases ())
                if (recorded_release_matches (release, tag, id))
                    return ReleaseLookupResult.found (release);

            var main = yield find_upstream_recorded_release (tag, id, cancellable);
            if (main.has_release || preview_catalog == null || cancellable.is_cancelled ())
                return main;
            var preview = yield preview_catalog.find_upstream_recorded_release (tag, id, cancellable);
            return preview.has_release || main.succeeded || cancellable.is_cancelled () ? preview : main;
        }

        private async ReleaseLookupResult find_upstream_recorded_release (string tag, string id, Cancellable cancellable) {
            if (tag != "" && release_source is ProtonPlus.Providers.Sources.GitHubReleaseSource) {
                var lookup = yield fetch_release_by_tag (tag, cancellable);
                if (lookup.has_release && recorded_release_matches (lookup.require_release (), tag, id))
                    return lookup;
            }

            // Sources such as GitHub Actions do not have a release-by-tag
            // endpoint. Look up the exact identity without changing browse state.
            var requested_page = 1;
            while (!cancellable.is_cancelled ()) {
                var result = yield fetch_page (requested_page, cancellable);
                if (!result.succeeded)
                    return ReleaseLookupResult.failure (result.code);
                var found = result.require_page ();
                foreach (var release in found.releases)
                    if (recorded_release_matches (release, tag, id))
                        return ReleaseLookupResult.found (release);
                if (!found.has_more || found.next_page <= requested_page)
                    break;
                requested_page = found.next_page;
            }
            return cancellable.is_cancelled () ? ReleaseLookupResult.failure (ReturnCode.RELEASE_LOOKUP_CANCELLED)
                : ReleaseLookupResult.empty ();
        }

        private static bool recorded_release_matches (Release release, string tag, string id) {
            return (tag != "" || id != "") && (tag == "" || release.source_tag == tag) &&
                (id == "" || release.upstream_release_id == id);
        }

        public static bool cache_timestamp_is_fresh (string last_updated, DateTime now) {
            if (last_updated == "")
                return false;

            var updated = new DateTime.from_iso8601 (last_updated, null);
            if (updated == null)
                return false;

            var age = now.difference (updated);
            return age >= 0 && age < CACHE_TTL;
        }

        private bool browse_snapshot_is_fresh () {
            return cache_timestamp_is_fresh (last_updated, new DateTime.now_local ()) &&
                (definition == null || !definition.supports_previews || definition.preview_only ||
                 preview_catalog != null || !has_more || latest_stable_release () != null);
        }

        private async Tools.ReleasePageResult fetch_page (int requested_page, Cancellable cancellable) {
            if (definition == null || release_source == null)
                return Tools.ReleasePageResult.failure (ReturnCode.INVALID_CONFIGURATION);
            if (cancellable.is_cancelled ())
                return Tools.ReleasePageResult.failure (ReturnCode.RELEASE_LOOKUP_CANCELLED);
            var result = yield release_source.fetch_page ((!) definition, requested_page, RELEASE_PAGE_SIZE, cancellable);
            if (cancellable.is_cancelled ())
                return Tools.ReleasePageResult.failure (ReturnCode.RELEASE_LOOKUP_CANCELLED);
            if (result.succeeded) {
                var fetched = result.require_page ();
                if (fetched.has_more && fetched.next_page <= requested_page)
                    return Tools.ReleasePageResult.failure (ReturnCode.INVALID_DATA);
            }
            return result;
        }

        private void apply_snapshot (ReleaseCatalogSnapshot snapshot) {
            page = snapshot.page;
            has_more = snapshot.has_more;
            last_updated = snapshot.last_updated;
            replace_releases (snapshot.releases);
        }

        private async bool save_snapshot () {
            if (cache == null)
                return true;
            return yield cache.save (new ReleaseCatalogSnapshot (releases, page, has_more, last_updated));
        }

        private void replace_releases (Gee.Iterable<Release> values) {
            var replacement = new Gee.LinkedList<Release> ();
            foreach (var release in values)
                replacement.add (release);
            releases = replacement;
            _last_version = null;
            releases_changed ();
        }

        private Gee.LinkedList<Release> single_release (Release release) {
            var values = new Gee.LinkedList<Release> ();
            values.add (release);
            return values;
        }

        private bool cached_releases_match_definition (Gee.LinkedList<Release> cached_releases) {
            if (definition == null)
                return false;

            var configured_variants = definition.get_variants ();
            if (configured_variants.length == 0)
                return true;

            foreach (var cached_release in cached_releases) {
                var release_title = cached_release.source_tag != ""
                    ? cached_release.source_tag : cached_release.title;
                if (!ProtonPlus.Providers.Sources.CatalogReleaseBuilder.is_eligible (
                    (!) definition, release_title
                ))
                    return false;

                if ((cached_release.is_preview && (!definition.supports_previews || preview_catalog != null)) ||
                    (!cached_release.is_preview && definition.preview_only))
                    return false;
                var asset_release_name = ProtonPlus.Providers.Sources.CatalogReleaseBuilder.asset_release_name (
                    definition, cached_release.title, cached_release.description, cached_release.is_preview
                );
                if (asset_release_name == null)
                    return false;

                if (definition.has_release_variant_sets) {
                    if (!cached_release_matches_variant_set (cached_release, asset_release_name))
                        return false;
                    continue;
                }

                if (cached_release.variants.size != configured_variants.length)
                    return false;

                for (var index = 0; index < configured_variants.length; index++) {
                    var configured_variant = configured_variants[index];
                    var cached_variant = cached_release.variants.get (index);
                    if (cached_variant.name != configured_variant.name ||
                        cached_variant.format != configured_variant.format ||
                        cached_variant.is_default != configured_variant.is_default ||
                        !cached_variant.compatibility.equals (configured_variant.compatibility))
                        return false;
                }

                foreach (var cached_variant in cached_release.variants) {
                    if (cached_variant.is_default &&
                        (cached_variant.download_url == null || cached_variant.download_url == ""))
                        return false;
                    if (cached_variant.is_default &&
                        cached_release.asset.download_url != cached_variant.download_url)
                        return false;
                    if (cached_variant.is_default && !definition.single_archive_releases &&
                        !ProtonPlus.Providers.Sources.CatalogReleaseBuilder.default_variant_matches_asset (
                            definition,
                            asset_release_name,
                            cached_release.source_tag,
                            cached_release.asset
                        ))
                        return false;
                }

                for (var left_index = 0; left_index < cached_release.variants.size - 1; left_index++) {
                    var left = cached_release.variants.get (left_index);
                    if (left.download_url == null || left.download_url == "")
                        continue;
                    for (var right_index = left_index + 1; right_index < cached_release.variants.size; right_index++) {
                        var right = cached_release.variants.get (right_index);
                        if (right.download_url == null || right.download_url == "")
                            continue;
                        if (left.format != right.format && left.download_url == right.download_url)
                            return false;
                    }
                }
            }
            return true;
        }

        private bool cached_release_matches_variant_set (Release release, string asset_release_name) {
            // Matched immutable assets are sufficient to replay composition.
            // Old collapsed caches lack the new names/formats/complete set and
            // are refreshed instead of guessing archives they did not retain.
            var assets = new Gee.LinkedList<Assets.Asset> ();
            assets.add (release.asset);
            var urls = new Gee.HashSet<string> ();
            urls.add (release.asset.download_url);
            foreach (var variant in release.variants) {
                if (variant.asset != null && urls.add (variant.asset.download_url))
                    assets.add (variant.asset);
            }
            var expected = ProtonPlus.Providers.Sources.CatalogReleaseBuilder.create_variants (
                (!) definition, asset_release_name,
                release.source_tag != "" ? release.source_tag : release.title, assets
            );
            if (expected.size != release.variants.size)
                return false;
            for (var index = 0; index < expected.size; index++) {
                var left = expected[index];
                var right = release.variants[index];
                if (left.id != right.id || left.name != right.name || left.format != right.format ||
                    left.is_default != right.is_default || left.download_url != right.download_url ||
                    !left.compatibility.equals (right.compatibility))
                    return false;
            }
            var primary = ProtonPlus.Providers.Sources.CatalogReleaseBuilder.select_default_asset (
                assets, expected, true
            );
            return primary != null && primary.download_url == release.asset.download_url;
        }
    }
}
