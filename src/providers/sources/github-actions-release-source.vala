namespace ProtonPlus.Providers.Sources {
    using Gee;

    public class GitHubActionsReleaseSource : Object, ReleaseSource {
        private const int RECENT_RUN_LIMIT = 5;
        public async Models.Tools.ReleasePageResult fetch_page (
            Models.Providers.ProviderDefinition definition,
            int requested_page,
            int limit, Cancellable? cancellable = null
        ) {
            if (definition.preview_only)
                return yield fetch_preview_page (definition, requested_page, limit, cancellable);

            var releases = new LinkedList<Models.Release> ();
            var current_page = requested_page;
            var reached_end = false;

            while (releases.size == 0 && !reached_end) {
                var response = yield request_page (definition.endpoint, current_page, limit, cancellable);
                if (cancellable?.is_cancelled () == true)
                    return Models.Tools.ReleasePageResult.failure (ReturnCode.RELEASE_LOOKUP_CANCELLED);
                if (response.code != ReturnCode.VALID_REQUEST)
                    return Models.Tools.ReleasePageResult.failure (response.code);

                var page_result = parse_response (definition, response.body, current_page, limit);
                if (!page_result.succeeded)
                    return page_result;
                var page = page_result.require_page ();

                releases.add_all (page.releases);
                reached_end = !page.has_more;
                current_page = page.next_page;
            }

            return Models.Tools.ReleasePageResult.success (
                new Models.Tools.ReleasePage (releases, current_page, !reached_end)
            );
        }

        private async Models.Tools.ReleasePageResult fetch_preview_page (
            Models.Providers.ProviderDefinition definition, int requested_page, int limit, Cancellable? cancellable
        ) {
            var releases = new LinkedList<Models.Release> ();
            if (requested_page == 1) {
                var endpoint = "%s?branch=%s&event=push&status=success".printf (
                    definition.endpoint, Uri.escape_string (definition.actions_branch, null, false)
                );
                var response = yield request_page (endpoint, 1, int.min (limit, RECENT_RUN_LIMIT), cancellable);
                if (cancellable?.is_cancelled () == true)
                    return Models.Tools.ReleasePageResult.failure (ReturnCode.RELEASE_LOOKUP_CANCELLED);
                if (response.code != ReturnCode.VALID_REQUEST)
                    return Models.Tools.ReleasePageResult.failure (response.code);

                var candidates = parse_response (definition, response.body ?? "", 1, RECENT_RUN_LIMIT);
                if (!candidates.succeeded)
                    return candidates;

                var seen = new HashSet<string> ();
                foreach (var candidate in candidates.require_page ().releases) {
                    if (seen.contains (candidate.source_tag))
                        continue;
                    var artifacts = yield request_artifacts (candidate.artifacts_url, cancellable);
                    if (cancellable?.is_cancelled () == true)
                        return Models.Tools.ReleasePageResult.failure (ReturnCode.RELEASE_LOOKUP_CANCELLED);
                    if (artifacts.status_code == 404)
                        continue;
                    if (artifacts.code != ReturnCode.VALID_REQUEST)
                        return Models.Tools.ReleasePageResult.failure (artifacts.code);

                    var published = parse_artifact (artifacts.body ?? "", candidate.asset);
                    if (published == null)
                        continue;

                    var release = new Models.Release (
                        candidate.title, candidate.description, candidate.release_date, published, candidate.page_url,
                        null, candidate.upstream_release_id, candidate.source_tag, candidate.kind, candidate.artifacts_url, true
                    );
                    ReleaseSourceSupport.add_variants (release, build_variants (definition, release.title, published));
                    releases.add (release);
                    seen.add (release.source_tag);
                }
            }
            return Models.Tools.ReleasePageResult.success (
                new Models.Tools.ReleasePage (releases, requested_page + 1, false)
            );
        }

        private static Models.Assets.Asset? parse_artifact (string body, Models.Assets.Asset candidate) {
            var artifacts = parse_array_member (body, "artifacts");
            if (artifacts == null)
                return null;

            var expected_name = Utils.ArchiveHelper.strip_archive_extension (candidate.name);
            var minimum_expiry = new DateTime.now_utc ().add (Models.ReleaseCatalog.CACHE_TTL);
            for (var index = 0; index < artifacts.get_length (); index++) {
                var artifact = artifacts.get_object_element (index);
                if (artifact == null || artifact.get_string_member_with_default ("name", "") != expected_name ||
                    artifact.get_boolean_member_with_default ("expired", true))
                    continue;

                var size = artifact.get_int_member_with_default ("size_in_bytes", 0);
                var digest = artifact.get_string_member_with_default ("digest", "");
                var expiry = new DateTime.from_iso8601 (artifact.get_string_member_with_default ("expires_at", ""), null);
                if (size <= 0 || expiry == null || expiry.compare (minimum_expiry) <= 0 ||
                    !Regex.match_simple ("^sha256:[0-9a-f]{64}$", digest, RegexCompileFlags.DOLLAR_ENDONLY))
                    continue;
                return new Models.Assets.Asset (candidate.name, candidate.download_url, size, digest);
            }
            return null;
        }

        private static Json.Array? parse_array_member (string body, string member) {
            try {
                var node = Json.from_string (body);
                if (node != null && node.get_node_type () == Json.NodeType.OBJECT)
                    return node.get_object ().get_array_member (member);
            } catch (Error error) {}
            return null;
        }

        private static LinkedList<Models.Variant> build_variants (
            Models.Providers.ProviderDefinition definition, string name, Models.Assets.Asset asset
        ) {
            var assets = new LinkedList<Models.Assets.Asset> ();
            assets.add (asset);
            return CatalogReleaseBuilder.create_variants (definition, name, name, assets);
        }

        public Models.Tools.ReleasePageResult parse_response (
            Models.Providers.ProviderDefinition definition,
            string response_body,
            int requested_page,
            int limit
        ) {
            var runs = parse_array_member (response_body, "workflow_runs");
            if (runs == null) {
                return Models.Tools.ReleasePageResult.failure (ReturnCode.INVALID_DATA);
            }

            var releases = new LinkedList<Models.Release> ();
            for (var index = 0; index < runs.get_length (); index++) {
                var run = runs.get_object_element (index);
                if (run == null || run.get_string_member_with_default ("status", "") != "completed" ||
                    run.get_string_member_with_default ("conclusion", "") != "success")
                    continue;

                var id = run.get_int_member_with_default ("id", 0);
                var name = run.has_member ("run_number") ? run.get_int_member ("run_number").to_string () : "";
                var tag = "";
                var artifacts_url = run.get_string_member_with_default ("artifacts_url", "");
                var download_url = definition.url_template.replace ("{id}", id.to_string ());
                if (definition.preview_only) {
                    tag = run.get_string_member_with_default ("head_sha", "");
                    if (id <= 0 || run.get_string_member_with_default ("head_branch", "") != definition.actions_branch ||
                        run.get_string_member_with_default ("event", "") != "push" ||
                        !Regex.match_simple ("^[0-9a-f]{40}$", tag, RegexCompileFlags.DOLLAR_ENDONLY))
                        continue;
                    name = tag;
                    download_url = download_url.replace ("{sha}", tag);
                    // Derive the authenticated endpoint from the provider's trusted API URL.
                    var repo_endpoint = definition.endpoint.split ("/actions/workflows/", 2)[0];
                    artifacts_url = "%s/actions/runs/%s/artifacts".printf (repo_endpoint, id.to_string ());
                }

                if (!CatalogReleaseBuilder.is_eligible (definition, name))
                    continue;

                var asset = Models.Assets.Asset.from_download_url (download_url);
                var variants = build_variants (definition, name, asset);
                var assets = new LinkedList<Models.Assets.Asset> ();
                assets.add (asset);
                var primary_asset = CatalogReleaseBuilder.select_default_asset (
                    assets, variants, definition.has_release_variant_sets
                );
                if (primary_asset == null)
                    continue;
                var release = new Models.Release (
                    name,
                    "",
                    ReleaseSourceSupport.get_iso8601_date (run, "created_at"),
                    primary_asset,
                    run.get_string_member_with_default ("html_url", ""),
                    primary_asset.download_size,
                    id > 0 ? id.to_string () : "",
                    tag,
                    Models.Release.Kind.GITHUB_ACTION,
                    artifacts_url,
                    definition.preview_only
                );
                ReleaseSourceSupport.add_variants (release, variants);
                releases.add (release);
            }

            return Models.Tools.ReleasePageResult.success (
                new Models.Tools.ReleasePage (releases, requested_page + 1, runs.get_length () == limit)
            );
        }

        // Kept protected so the source's cross-page filtering can be tested
        // without a network request; production still owns HTTP here.
        protected virtual async Utils.Web.Response request_page (string endpoint, int page, int limit, Cancellable? cancellable = null) {
            return yield Utils.Web.get_request (
                "%s%sper_page=%i&page=%i".printf (endpoint, endpoint.contains ("?") ? "&" : "?", limit, page),
                Utils.Web.GetRequestType.GITHUB, cancellable
            );
        }

        protected virtual async Utils.Web.Response request_artifacts (string endpoint, Cancellable? cancellable = null) {
            return yield Utils.Web.get_request (endpoint, Utils.Web.GetRequestType.GITHUB, cancellable);
        }
    }
}
