namespace ProtonPlus.Providers.Sources {
    using Gee;

    internal class GitHubCompatibleReleaseParser : Object {
        public static Models.Tools.ReleasePageResult parse (
            Models.Providers.ProviderDefinition definition,
            string response_body,
            int requested_page,
            int limit
        ) {
            var root_array = ReleaseSourceSupport.parse_array (response_body);
            if (root_array == null)
                return Models.Tools.ReleasePageResult.failure (ReturnCode.INVALID_DATA);

            var releases = new LinkedList<Models.Release> ();
            for (var index = 0; index < root_array.get_length (); index++) {
                var object = root_array.get_object_element (index);
                if (object == null)
                    continue;

                var release = parse_release (definition, object);
                if (release != null)
                    releases.add (release);
            }

            return Models.Tools.ReleasePageResult.success (
                new Models.Tools.ReleasePage (releases, requested_page + 1, root_array.get_length () == limit)
            );
        }

        internal static Models.Release? parse_release (
            Models.Providers.ProviderDefinition definition,
            Json.Object object,
            bool allow_available_variant = false
        ) {
            var is_preview = object.get_boolean_member_with_default ("prerelease", false);
            if (object.get_boolean_member_with_default ("draft", false) ||
                (is_preview && (!definition.supports_previews || definition.preview_feed != null)) ||
                (!is_preview && definition.preview_only))
                return null;

            var tag_name = object.get_string_member_with_default ("tag_name", "");
            if (!CatalogReleaseBuilder.is_eligible (definition, tag_name))
                return null;

            var assets = parse_assets (object);
            if (assets.size == 0)
                return null;

            var description = object.get_string_member_with_default ("body", "").strip ();
            var asset_release_name = CatalogReleaseBuilder.asset_release_name (definition, tag_name, description, is_preview);
            if (asset_release_name == null)
                return null;

            var variants = CatalogReleaseBuilder.create_variants (
                definition, asset_release_name, tag_name, assets
            );
            var primary_asset = CatalogReleaseBuilder.select_default_asset (
                assets, variants, allow_available_variant || definition.has_release_variant_sets
            );
            if (primary_asset == null)
                return null;

            var release = new Models.Release (
                tag_name,
                description,
                ReleaseSourceSupport.get_iso8601_date (object, "created_at"),
                primary_asset,
                object.get_string_member_with_default ("html_url", ""),
                primary_asset.download_size,
                object.has_member ("id") && object.get_int_member ("id") > 0 ? object.get_int_member ("id").to_string () : "",
                tag_name,
                Models.Release.Kind.GENERIC,
                "",
                is_preview
            );
            ReleaseSourceSupport.add_variants (release, variants);
            return release;
        }

        private static LinkedList<Models.Assets.Asset> parse_assets (Json.Object release) {
            var assets = new LinkedList<Models.Assets.Asset> ();
            var array = release.get_array_member ("assets");
            if (array == null)
                return assets;

            for (var index = 0; index < array.get_length (); index++) {
                var object = array.get_object_element (index);
                if (object == null)
                    continue;
                var name = object.get_string_member_with_default ("name", "");
                var download_url = object.get_string_member_with_default ("browser_download_url", "");
                if (name == "" || download_url == "" || !Utils.ArchiveHelper.is_archive_name (name))
                    continue;

                assets.add (new Models.Assets.Asset (
                    name,
                    download_url,
                    object.has_member ("size") ? object.get_int_member ("size") : 0,
                    object.get_string_member_with_default ("digest", "")
                ));
            }
            return assets;
        }
    }
}
