namespace ProtonPlus.Models {
    /// Provider-neutral remote release metadata.  Installation state belongs to
    /// Services.InstallJob; keeping this object free of a target context makes
    /// browse results, update discovery, and cache entries interchangeable.
    public class Release : Object {
        public enum Kind {
            GENERIC,
            GITHUB_ACTION,
            STEAM_TINKER_LAUNCH,
            TINKER_GAME,
        }

        public string title { get; private set; }
        public string description { get; private set; }
        public string release_date { get; private set; }
        public Assets.Asset asset { get; private set; }
        public string page_url { get; private set; }
        // Upstream values are opaque and must never be inferred from title.
        public string upstream_release_id { get; private set; default = ""; }
        public string source_tag { get; private set; default = ""; }
        public bool is_preview { get; private set; default = false; }
        // Retained for callers that consume Release metadata.  Asset is the
        // sole in-memory owner, so this value cannot diverge from its asset.
        public int64 download_size { get { return asset.download_size; } }
        public Kind kind { get; private set; default = Kind.GENERIC; }
        // This is remote-provider metadata, not an installation concern.
        public string artifacts_url { get; private set; default = ""; }
        // A collection is deliberately retained for per-target variant asset
        // selection.  It contains catalog data only.
        public Gee.LinkedList<Variant> variants { get; private set; }

        public Release (
            string title,
            string description,
            string release_date,
            Assets.Asset asset,
            string page_url,
            int64? download_size = null,
            string upstream_release_id = "",
            string source_tag = "",
            Kind kind = Kind.GENERIC,
            string artifacts_url = "",
            bool is_preview = false
        ) {
            this.title = title;
            this.description = description;
            this.release_date = release_date;
            // The positional size argument is retained for cached releases
            // and older call sites.  Copying the complete immutable asset
            // keeps Asset as the single authoritative in-memory owner.
            this.asset = download_size != null
                ? new Assets.Asset (asset.name, asset.download_url, (!) download_size, asset.digest)
                : asset;
            this.page_url = page_url;
            this.upstream_release_id = upstream_release_id;
            this.source_tag = source_tag;
            this.kind = kind;
            this.artifacts_url = artifacts_url;
            this.is_preview = is_preview;
            this.variants = new Gee.LinkedList<Variant> ();
        }

        public Json.Object to_json () {
            var obj = new Json.Object ();
            obj.set_string_member ("kind", kind_to_string (kind));
            obj.set_string_member ("title", title);
            obj.set_string_member ("description", description);
            obj.set_string_member ("release_date", release_date);
            obj.set_object_member ("asset", asset.to_json ());
            obj.set_string_member ("page_url", page_url);
            obj.set_string_member ("upstream_release_id", upstream_release_id);
            obj.set_string_member ("source_tag", source_tag);
            if (is_preview)
                obj.set_boolean_member ("preview", true);
            obj.set_int_member ("download_size", download_size);
            if (artifacts_url != "")
                obj.set_string_member ("artifacts_url", artifacts_url);

            var variants_array = new Json.Array ();
            foreach (var variant in variants) {
                var variant_obj = new Json.Object ();
                variant_obj.set_string_member ("id", variant.id);
                variant_obj.set_string_member ("name", variant.name);
                variant_obj.set_string_member ("format", variant.format);
                variant_obj.set_boolean_member ("default", variant.is_default);
                variant_obj.set_string_member ("download_url", variant.download_url ?? "");
                if (variant.asset != null)
                    variant_obj.set_object_member ("asset", variant.asset.to_json (true));
                variant_obj.set_object_member ("compatibility", variant.compatibility.to_json ());
                variants_array.add_object_element (variant_obj);
            }
            obj.set_array_member ("variants", variants_array);
            return obj;
        }

        public static Release? from_json (Json.Object? obj) {
            if (obj == null || !obj.has_member ("kind") || !obj.has_member ("title") || !obj.has_member ("asset"))
                return null;

            var asset_node = obj.get_member ("asset");
            if (asset_node == null || asset_node.get_node_type () != Json.NodeType.OBJECT)
                return null;

            var asset = Assets.Asset.from_json (asset_node.get_object ());
            if (asset == null)
                return null;

            var title = obj.get_string_member_with_default ("title", "");
            var source_tag = obj.get_string_member_with_default ("source_tag", "");
            var upstream_release_id = obj.get_string_member_with_default ("upstream_release_id", "");
            var kind_string = obj.get_string_member_with_default ("kind", "");
            if (title == "" || (upstream_release_id == "" && source_tag == ""))
                return null;

            // Older cache entries may contain the former virtual Latest row.
            // It is a target projection now, so never restore it as catalog data.
            if (kind_string == "latest")
                return null;

            int64? cached_download_size = null;
            if (obj.has_member ("download_size"))
                cached_download_size = obj.get_int_member ("download_size");
            var release = new Release (
                title,
                obj.get_string_member_with_default ("description", ""),
                obj.get_string_member_with_default ("release_date", ""),
                asset,
                obj.get_string_member_with_default ("page_url", ""),
                cached_download_size,
                upstream_release_id,
                source_tag,
                kind_from_string (kind_string),
                obj.get_string_member_with_default ("artifacts_url", ""),
                obj.get_boolean_member_with_default ("preview", false)
            );

            var variants_array = obj.get_array_member ("variants");
            if (variants_array != null) {
                for (var i = 0; i < variants_array.get_length (); i++) {
                    var variant_obj = variants_array.get_object_element (i);
                    if (variant_obj == null)
                        continue;

                    var name = variant_obj.get_string_member_with_default ("name", "");
                    if (name == "")
                        continue;
                    Assets.Asset? variant_asset = null;
                    var variant_asset_node = variant_obj.get_member ("asset");
                    if (variant_asset_node != null && variant_asset_node.get_node_type () == Json.NodeType.OBJECT)
                        variant_asset = Assets.Asset.from_json (variant_asset_node.get_object ());
                    var variant_download_url = variant_obj.get_string_member_with_default ("download_url", "");
                    if (variant_download_url == "" && variant_asset != null)
                        variant_download_url = variant_asset.download_url;
                    release.variants.add (new Variant (
                        variant_obj.get_string_member_with_default ("id", ""),
                        name,
                        variant_obj.get_string_member_with_default ("format", ""),
                        variant_obj.has_member ("default") && variant_obj.get_boolean_member ("default"),
                        variant_download_url,
                        compatibility_from_json (variant_obj),
                        variant_asset
                    ));
                }
            }
            return release;
        }

        public static string kind_to_string (Kind kind) {
            switch (kind) {
            case Kind.TINKER_GAME:
                return "tinkergame";
            case Kind.GITHUB_ACTION:
                return "github-action";
            case Kind.STEAM_TINKER_LAUNCH:
                return "steam-tinker-launch";
            default:
                return "generic";
            }
        }

        public static Kind kind_from_string (string kind) {
            switch (kind) {
            case "tinkergame":
                return Kind.TINKER_GAME;
            case "github-action":
                return Kind.GITHUB_ACTION;
            case "steam-tinker-launch":
                return Kind.STEAM_TINKER_LAUNCH;
            default:
                return Kind.GENERIC;
            }
        }

        private static VariantCompatibility compatibility_from_json (Json.Object variant_obj) {
            if (!variant_obj.has_member ("compatibility"))
                return VariantCompatibility.unspecified ();

            var node = variant_obj.get_member ("compatibility");
            if (node == null || node.get_node_type () != Json.NodeType.OBJECT)
                return VariantCompatibility.unspecified ();
            return VariantCompatibility.from_json (node.get_object ());
        }
    }
}
