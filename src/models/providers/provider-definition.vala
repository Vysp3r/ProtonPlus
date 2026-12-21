namespace ProtonPlus.Models.Providers {
    using Gee;

    public enum Category {
        DXVK,
        VKD3D,
        PROTON,
        WINE,
    }

    public enum SourceType {
        GITHUB,
        GITHUB_ACTIONS,
        GITLAB,
        FORGEJO,
    }

    // A small, closed archive-shape capability. It belongs in provider
    // configuration because it describes the artifact a standard job will
    // receive, rather than the remote host that supplied it.
    public enum ArchiveInstallRequirement {
        STANDARD,
        NESTED_ARCHIVE,
        FLAT_ARCHIVE,
    }

    public enum SharedPayloadLayout {
        PRIVATE,
        LEGACY_GE_PROTON,
        PROTON,
        TRANSLATION_LIBRARIES,
    }

    // These values are configuration, not per-release state.  A tool creates
    // its own Models.Variant instances so no target can mutate another tool.
    public class VariantDefinition : Object {
        public string id { get; private set; }
        public string name { get; private set; }
        public string format { get; private set; }
        public bool is_default { get; private set; }
        public VariantCompatibility compatibility { get; private set; }
        private string[] alternate_format_values;

        public string[] alternate_formats {
            owned get { return alternate_format_values; }
        }

        public VariantDefinition (
            string id,
            string name,
            string format,
            bool is_default,
            VariantCompatibility? compatibility = null,
            string[]? alternate_formats = null
        ) {
            this.id = id;
            this.name = name;
            this.format = format;
            this.is_default = is_default;
            this.compatibility = compatibility != null ? compatibility.copy () : VariantCompatibility.unspecified ();
            this.alternate_format_values = alternate_formats ?? new string[0];
        }

        public string[] get_asset_formats () {
            var formats = new string[alternate_format_values.length + 1];
            formats[0] = format;
            for (var index = 0; index < alternate_format_values.length; index++)
                formats[index + 1] = alternate_format_values[index];
            return formats;
        }
    }

    // Ordered packaging generations. The first set with a named asset match
    // describes the release; unmatched entries remain complete catalog data.
    public class ReleaseVariantSet : Object {
        private VariantDefinition[] variants;

        public ReleaseVariantSet (VariantDefinition[] variants) {
            this.variants = variants;
        }

        public VariantDefinition[] get_variants () {
            return variants;
        }
    }

    private enum InstallLayoutKind {
        TEMPLATE,
        LOWERCASE,
        REPLACE,
        CONDITIONAL,
    }

    // This is deliberately a small closed value object rather than a rule
    // hierarchy. Provider definitions are static configuration, so controlled
    // construction makes incomplete layout rules impossible in normal use.
    public class InstallLayout : Object {
        public string launcher_family_id { get; private set; }
        private InstallLayoutKind kind;
        private string layout_template;
        private string search;
        private string replacement;
        private string marker;
        private string true_template;
        private string false_template;

        private InstallLayout (
            string launcher_family_id,
            InstallLayoutKind kind,
            string template,
            string search,
            string replacement,
            string marker,
            string true_template,
            string false_template
        ) {
            switch (kind) {
            case InstallLayoutKind.TEMPLATE:
            case InstallLayoutKind.LOWERCASE:
                assert (template != "");
                break;
            case InstallLayoutKind.REPLACE:
                assert (template != "");
                assert (search != "");
                assert (replacement != "");
                break;
            case InstallLayoutKind.CONDITIONAL:
                assert (marker != "");
                assert (true_template != "");
                assert (false_template != "");
                break;
            default:
                assert_not_reached ();
            }

            this.launcher_family_id = launcher_family_id;
            this.kind = kind;
            this.layout_template = template;
            this.search = search;
            this.replacement = replacement;
            this.marker = marker;
            this.true_template = true_template;
            this.false_template = false_template;
        }

        public static InstallLayout template (string launcher_family_id, string template) {
            return new InstallLayout (
                launcher_family_id, InstallLayoutKind.TEMPLATE, template, "", "", "", "", ""
            );
        }

        public static InstallLayout lowercase (string launcher_family_id, string template) {
            return new InstallLayout (
                launcher_family_id, InstallLayoutKind.LOWERCASE, template, "", "", "", "", ""
            );
        }

        public static InstallLayout replace (
            string launcher_family_id,
            string template,
            string search,
            string replacement
        ) {
            return new InstallLayout (
                launcher_family_id, InstallLayoutKind.REPLACE, template, search, replacement, "", "", ""
            );
        }

        public static InstallLayout conditional (
            string launcher_family_id,
            string marker,
            string true_template,
            string false_template
        ) {
            return new InstallLayout (
                launcher_family_id, InstallLayoutKind.CONDITIONAL, "", "", "", marker, true_template, false_template
            );
        }

        internal InstallLayout copy () {
            return new InstallLayout (
                launcher_family_id, kind, layout_template, search, replacement, marker, true_template, false_template
            );
        }

        public string render (string title, string release_name) {
            switch (kind) {
            case InstallLayoutKind.TEMPLATE:
                return ProviderTemplate.render (layout_template, title, release_name);
            case InstallLayoutKind.LOWERCASE:
                return ProviderTemplate.render (layout_template, title, release_name).ascii_down ();
            case InstallLayoutKind.REPLACE:
                return ProviderTemplate.render (layout_template, title, release_name).replace (search, replacement);
            case InstallLayoutKind.CONDITIONAL:
                var selected_template = release_name.contains (marker) ? true_template : false_template;
                return ProviderTemplate.render (selected_template, title, release_name);
            default:
                assert_not_reached ();
            }
        }
    }

    // Provider strings intentionally only substitute the fixed placeholders
    // used by provider definitions. This is shared by layout and asset names,
    // not a general-purpose template engine.
    public class ProviderTemplate : Object {
        public static string render (
            string template,
            string title,
            string release_name,
            string? tag_name = null
        ) {
            var release_version = release_name.has_prefix ("v") ? release_name.substring (1) : release_name;
            var rendered = template.replace ("$title", title)
                                   .replace ("$release_version", release_version)
                                   .replace ("$release_name", release_name);
            if (tag_name == null)
                return rendered;

            return rendered.replace ("$tag_name", tag_name);
        }
    }

    // Named input for a definition. ProviderDefinition takes a defensive
    // snapshot, so later edits to this configuration cannot change live tools.
    public class ProviderConfig : Object {
        public Category category = Category.DXVK;
        public SourceType source_type = SourceType.GITHUB;
        public string provider_id = "";
        public string title = "";
        public string description = "";
        public string endpoint = "";
        public string repository_url = "";
        public int sort_priority = 0;
        public VariantDefinition[] variants = {};
        public ReleaseVariantSet[] release_variant_sets = {};
        public InstallLayout[] install_layouts = {};
        public string[] asset_filters = {};
        public string[] asset_exclusions = {};
        public string tag = "";
        public bool legacy = false;
        public bool niche = false;
        public string[] supported_launcher_ids = {};
        public bool managed_steam_manifest = false;
        public string url_template = "";
        public string actions_branch = "";
        public ArchiveInstallRequirement archive_install_requirement = ArchiveInstallRequirement.STANDARD;
        public SharedPayloadLayout shared_payload_layout = SharedPayloadLayout.PRIVATE;
        public bool single_archive_releases = false;
        public bool supports_previews = false;
        public bool preview_only = false;
        public ProviderDefinition? preview_feed = null;
        // Optional release-notes pattern whose first capture gives the archive version.
        public string preview_version_pattern = "";
        public string[] legacy_endpoints = {};
        public string[] legacy_titles = {};
    }

    // A definition deliberately contains no request or JSON behavior.  It is
    // safe to share as immutable configuration between catalog tool instances.
    public class ProviderDefinition : Object {
        public Category category { get; private set; }
        public SourceType source_type { get; private set; }
        public string provider_id { get; private set; }
        public string title { get; private set; }
        // Descriptions and user-visible tags are translated after composition.
        // Mark their definition literals with N_() so gettext can extract them.
        public string description { get; private set; }
        public string endpoint { get; private set; }
        public string repository_url { get; private set; }
        public int sort_priority { get; private set; }
        public bool legacy { get; private set; }
        public bool niche { get; private set; }
        public bool managed_steam_manifest { get; private set; }
        private string[] supported_launcher_ids;
        public string tag { get; private set; }
        private VariantDefinition[] variants;
        private ReleaseVariantSet[] release_variant_sets;
        public bool has_release_variant_sets { get { return release_variant_sets.length > 0; } }
        private InstallLayout[] install_layouts;
        // These historically filter release titles, despite their older asset
        // names.  Keep the configuration and matching semantics unchanged.
        private string[] asset_filter_values;
        private string[] asset_exclusion_values;
        private string[] legacy_endpoint_values;
        private string[] legacy_title_values;
        public string url_template { get; private set; }
        public string actions_branch { get; private set; }
        public ArchiveInstallRequirement archive_install_requirement { get; private set; }
        public SharedPayloadLayout shared_payload_layout { get; private set; }
        public bool single_archive_releases { get; private set; }
        public bool supports_previews { get; private set; }
        public bool preview_only { get; private set; }
        public ProviderDefinition? preview_feed { get; private set; }
        public string preview_version_pattern { get; private set; }

        public string[] asset_filters {
            owned get { return asset_filter_values; }
        }

        public string[] asset_exclusions {
            owned get { return asset_exclusion_values; }
        }

        public string[] legacy_endpoints {
            owned get { return legacy_endpoint_values; }
        }

        public string[] legacy_titles {
            owned get { return legacy_title_values; }
        }

        public string source_id {
            owned get { return source_id_for (source_type); }
        }

        public ProviderDefinition (ProviderConfig config) {
            this.category = config.category;
            this.source_type = config.source_type;
            this.provider_id = config.provider_id;
            this.title = config.title;
            this.description = config.description;
            this.endpoint = config.endpoint;
            this.repository_url = config.repository_url;
            this.sort_priority = config.sort_priority;
            this.variants = config.variants;
            this.release_variant_sets = copy_variant_sets (config.release_variant_sets);
            this.install_layouts = copy_install_layouts (config.install_layouts);
            this.asset_filter_values = config.asset_filters ?? new string[0];
            this.asset_exclusion_values = config.asset_exclusions ?? new string[0];
            this.tag = config.tag;
            this.legacy = config.legacy;
            this.niche = config.niche;
            this.supported_launcher_ids = config.supported_launcher_ids;
            this.managed_steam_manifest = config.managed_steam_manifest;
            this.url_template = config.url_template;
            this.actions_branch = config.actions_branch;
            this.archive_install_requirement = config.archive_install_requirement;
            this.shared_payload_layout = config.shared_payload_layout;
            this.single_archive_releases = config.single_archive_releases;
            this.preview_feed = config.preview_feed;
            this.supports_previews = config.supports_previews || config.preview_only || preview_feed != null;
            this.preview_only = config.preview_only;
            this.preview_version_pattern = config.preview_version_pattern;
            this.legacy_endpoint_values = config.legacy_endpoints ?? new string[0];
            this.legacy_title_values = config.legacy_titles ?? new string[0];
        }

        internal static ProviderDefinition actions_preview (
            Category category, string provider_id, string title, string repository, string artifact
        ) {
            return new ProviderDefinition (new ProviderConfig () {
                category = category,
                source_type = SourceType.GITHUB_ACTIONS,
                provider_id = provider_id,
                title = title,
                endpoint = "https://api.github.com/repos/%s/actions/workflows/artifacts.yml/runs".printf (repository),
                repository_url = "https://github.com/" + repository,
                variants = { new VariantDefinition ("standard", "default", artifact + "-master-$release_name.zip", true) },
                install_layouts = { InstallLayout.template ("default", artifact + "-nightly-$release_name") },
                url_template = "https://nightly.link/" + repository + "/actions/runs/{id}/" + artifact + "-master-{sha}.zip",
                actions_branch = "master",
                archive_install_requirement = ArchiveInstallRequirement.FLAT_ARCHIVE,
                preview_only = true
            });
        }

        private static InstallLayout[] copy_install_layouts (InstallLayout[] values) {
            var copied = new InstallLayout[values.length];
            for (var index = 0; index < values.length; index++) {
                var value = values[index];
                copied[index] = value.copy ();
            }
            return copied;
        }

        public VariantDefinition[] get_variants () {
            // Tools retain the entire identity/compatibility universe, while
            // release composition selects one packaging generation below.
            var all = new ArrayList<VariantDefinition> ();
            var ids = new HashSet<string> ();
            foreach (var variant in variants) {
                all.add (variant);
                ids.add (variant.id);
            }
            foreach (var set in release_variant_sets)
                foreach (var variant in set.get_variants ())
                    if (ids.add (variant.id))
                        all.add (variant);
            return all.to_array ();
        }

        public VariantDefinition[] get_fallback_variants () {
            return variants;
        }

        public ReleaseVariantSet[] get_release_variant_sets () {
            return copy_variant_sets (release_variant_sets);
        }

        private static ReleaseVariantSet[] copy_variant_sets (ReleaseVariantSet[] sets) {
            var copied = new ReleaseVariantSet[sets.length];
            for (var index = 0; index < sets.length; index++)
                copied[index] = new ReleaseVariantSet (sets[index].get_variants ());
            return copied;
        }

        public InstallLayout[] get_install_layouts () {
            return copy_install_layouts (install_layouts);
        }

        public InstallLayout? get_install_layout (string launcher_family_id) {
            foreach (var layout in install_layouts) {
                if (layout.launcher_family_id == launcher_family_id)
                    return layout.copy ();
            }

            foreach (var layout in install_layouts) {
                if (layout.launcher_family_id == "default")
                    return layout.copy ();
            }

            return null;
        }

        internal bool supports_launcher (Launcher launcher) {
            return supported_launcher_ids.length == 0 || launcher.instance_id in supported_launcher_ids;
        }

        public bool matches_title (string candidate) {
            if (candidate == "")
                return false;
            if (candidate == title)
                return true;
            foreach (var legacy_title in legacy_title_values) {
                if (candidate == legacy_title)
                    return true;
            }
            return false;
        }

        public bool matches_endpoint (string candidate) {
            if (candidate == "")
                return false;
            if (candidate == endpoint)
                return true;

            foreach (var legacy_endpoint in legacy_endpoint_values) {
                if (candidate == legacy_endpoint)
                    return true;
            }
            return false;
        }

        public static string source_id_for (SourceType source_type) {
            switch (source_type) {
            case SourceType.GITHUB:
                return "github";
            case SourceType.GITHUB_ACTIONS:
                return "github-actions";
            case SourceType.GITLAB:
                return "gitlab";
            case SourceType.FORGEJO:
                return "forgejo";
            default:
                return "";
            }
        }
    }

}
