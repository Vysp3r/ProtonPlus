namespace ProtonPlus.Providers.Sources {
    using Gee;

    // Shared catalog policies stay independent of individual source adapters.
    public class CatalogReleaseBuilder : Object {
        public static bool is_eligible (
            Models.Providers.ProviderDefinition definition,
            string release_title
        ) {
            if (definition.asset_filters.length > 0) {
                foreach (var filter in definition.asset_filters) {
                    if (!release_title.contains (filter))
                        return false;
                }
                return true;
            }

            foreach (var exclusion in definition.asset_exclusions) {
                if (release_title.contains (exclusion))
                    return false;
            }

            return true;
        }

        internal static string? asset_release_name (
            Models.Providers.ProviderDefinition definition,
            string release_name,
            string description,
            bool is_preview
        ) {
            if (!is_preview || definition.preview_version_pattern == "")
                return release_name;

            try {
                var pattern = new Regex (definition.preview_version_pattern, RegexCompileFlags.MULTILINE);
                MatchInfo match;
                if (pattern.match (description, 0, out match))
                    return match.fetch (1);
            } catch (RegexError error) {
                warning ("Invalid preview version pattern for %s: %s", definition.provider_id, error.message);
            }
            return null;
        }

        public static LinkedList<Models.Variant> create_variants (
            Models.Providers.ProviderDefinition definition,
            string release_name,
            string tag_name,
            LinkedList<Models.Assets.Asset> assets
        ) {
            foreach (var set in definition.get_release_variant_sets ()) {
                var configured = set.get_variants ();
                foreach (var variant in configured) {
                    if (find_variant_asset (variant, definition.title, release_name, tag_name, assets) != null)
                        return build_variants (definition, configured, release_name, tag_name, assets);
                }
            }
            return build_variants (definition, definition.get_fallback_variants (), release_name, tag_name, assets);
        }

        private static LinkedList<Models.Variant> build_variants (
            Models.Providers.ProviderDefinition definition,
            Models.Providers.VariantDefinition[] configured,
            string release_name,
            string tag_name,
            LinkedList<Models.Assets.Asset> assets
        ) {
            var variants = new LinkedList<Models.Variant> ();

            foreach (var definition_variant in configured) {
                var selected_asset = find_variant_asset (
                    definition_variant, definition.title, release_name, tag_name, assets
                );
                string? download_url = selected_asset?.download_url;

                if (download_url == null && definition_variant.is_default &&
                    definition.single_archive_releases && assets.size == 1) {
                    selected_asset = assets.first ();
                    if (selected_asset != null)
                        download_url = selected_asset.download_url;
                }

                variants.add (new Models.Variant (
                    definition_variant.id,
                    definition_variant.name,
                    definition_variant.format,
                    definition_variant.is_default,
                    download_url,
                    definition_variant.compatibility,
                    selected_asset
                ));
            }

            return variants;
        }

        public static Models.Assets.Asset? select_default_asset (
            LinkedList<Models.Assets.Asset> assets,
            LinkedList<Models.Variant> variants,
            bool allow_available_variant = false
        ) {
            foreach (var variant in variants) {
                if (!variant.is_default || variant.download_url == null || variant.download_url == "")
                    continue;

                foreach (var asset in assets) {
                    if (asset.download_url == variant.download_url)
                        return asset;
                }
            }

            // A packaging generation may temporarily publish only its
            // non-default archive. Keep it browsable without changing its
            // persisted installation slot or default flag.
            if (allow_available_variant)
                foreach (var variant in variants)
                    if (variant.asset != null)
                        return variant.asset;
            return null;
        }

        public static bool default_variant_matches_asset (
            Models.Providers.ProviderDefinition definition,
            string release_name,
            string tag_name,
            Models.Assets.Asset asset
        ) {
            foreach (var variant in definition.get_variants ()) {
                if (!variant.is_default)
                    continue;

                foreach (var format in variant.get_asset_formats ()) {
                    var expected_name = render_asset_format (
                        format, definition.title, release_name, tag_name
                    );
                    if (variant_matches_asset (expected_name, asset.name))
                        return true;
                }
                return false;
            }

            return false;
        }

        private static Models.Assets.Asset? find_variant_asset (
            Models.Providers.VariantDefinition variant,
            string title,
            string release_name,
            string tag_name,
            LinkedList<Models.Assets.Asset> assets
        ) {
            // Prefer the canonical format even if an older alias appears first
            // in the upstream asset list.
            foreach (var format in variant.get_asset_formats ()) {
                var expected_name = render_asset_format (
                    format, title, release_name, tag_name
                );
                foreach (var asset in assets) {
                    if (variant_matches_asset (expected_name, asset.name))
                        return asset;
                }
            }
            return null;
        }

        private static string render_asset_format (
            string format,
            string title,
            string release_name,
            string tag_name
        ) {
            return Models.Providers.ProviderTemplate.render (
                format, title, release_name, tag_name
            );
        }

        private static bool variant_matches_asset (string expected_asset_name, string asset_name) {
            return asset_name == expected_asset_name ||
                Utils.ArchiveHelper.strip_archive_extension (asset_name) == expected_asset_name;
        }
    }
}
