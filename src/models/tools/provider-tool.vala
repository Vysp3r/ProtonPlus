namespace ProtonPlus.Models.Tools {
    public class ProviderTool : Tool {
        // ProviderTool owns tool identity, local variant configuration, and naming;
        // ReleaseCatalog owns all remote browsing state and source access.
        public ProtonPlus.Models.Providers.ProviderDefinition definition { get; construct; }
        public string endpoint {
            owned get { return definition.endpoint; }
        }
        public ProtonPlus.Models.Providers.ArchiveInstallRequirement archive_install_requirement { get; private set; }
        internal ProtonPlus.Models.Providers.InstallLayout install_layout { get; private set; }
        public string tag {
            owned get { return definition.tag; }
        }
        public Gee.LinkedList<Variant> variants { get; private set; default = new Gee.LinkedList<Variant> (); }

        public const int RELEASE_PAGE_SIZE = ReleaseCatalog.RELEASE_PAGE_SIZE;

        public ProviderTool.with_catalog (
            ProtonPlus.Models.Providers.ProviderDefinition definition,
            ProtonPlus.Providers.Sources.ReleaseSource release_source,
            Group group,
            ProtonPlus.Models.Providers.InstallLayout install_layout,
            ProtonPlus.Providers.Sources.ReleaseSource? preview_source = null
        ) {
            Object (group: group, definition: definition);
            this.install_layout = install_layout;
            this.title = definition.title;
            this.description = Utils.safe_translate (definition.description);
            this.repository_url = definition.repository_url;
            this.legacy = definition.legacy;
            this.niche = definition.niche;
            this.sort_priority = definition.sort_priority;
            this.archive_install_requirement = definition.archive_install_requirement;
            this.set_identity (definition.provider_id, definition.source_id);
            ReleaseCatalog? preview_catalog = null;
            var feed = definition.preview_feed;
            if (feed != null) {
                var source = preview_source ?? ProtonPlus.Providers.Sources.ReleaseSourceRegistry.create (feed.source_type);
                if (source != null)
                    preview_catalog = new ReleaseCatalog (id + "/preview", title + " Preview", feed, source);
            }
            this.initialize_release_catalog (new ReleaseCatalog (id, title, definition, release_source, preview_catalog));

            foreach (var configured_variant in definition.get_variants ()) {
                this.variants.add (new Variant (
                    configured_variant.id,
                    configured_variant.name,
                    configured_variant.format,
                    configured_variant.is_default,
                    null,
                    configured_variant.compatibility
                ));
            }
        }

        public ProtonPlus.Models.Providers.ArchiveInstallRequirement archive_requirement_for_release (Release release) {
            var feed = definition.preview_feed;
            return release.is_preview && feed != null ? feed.archive_install_requirement : archive_install_requirement;
        }

        public string get_directory_name (string release_name, Variant? variant = null, bool preview = false) {
            var layout = preview ? definition.preview_feed?.get_install_layout (group.launcher.tool_target_family_id) : null;
            var name = release_name.contains ("Latest")
                ? release_name : (layout ?? install_layout).render (title, release_name);
            if (variant == null || variant.is_default)
                return name;

            // Persisted directory spelling must agree between installation
            // and legacy inventory discovery. Keep that rule in one place.
            return "%s-%s".printf (name, variant.name.replace (" ", "_").replace ("/", "_"));
        }

    }
}
