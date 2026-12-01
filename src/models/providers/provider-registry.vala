namespace ProtonPlus.Models.Providers {
    using Gee;

    // Validation diagnostics describe static application configuration and are
    // deliberately not user-facing strings.
    public class ProviderDefinitionValidationResult : Object {
        public string provider_id { get; private set; }
        private string[] messages;

        public ProviderDefinitionValidationResult (string provider_id, string[] messages) {
            this.provider_id = provider_id;
            this.messages = messages;
        }

        public string[] get_messages () {
            return messages;
        }
    }

    // The registry indexes immutable built-in definitions. It deliberately
    // contains no launcher policy, filesystem paths, or source construction.
    public class ProviderRegistry : Object {
        private HashMap<string, ProviderDefinition> definitions_by_id =
            new HashMap<string, ProviderDefinition> ();
        private HashMap<Category, ArrayList<ProviderDefinition>> definitions_by_category =
            new HashMap<Category, ArrayList<ProviderDefinition>> ();
        private ArrayList<ProviderDefinition> all_definitions = new ArrayList<ProviderDefinition> ();
        private ArrayList<ProviderDefinitionValidationResult> validation_results =
            new ArrayList<ProviderDefinitionValidationResult> ();

        public bool is_valid {
            get { return validation_results.size == 0; }
        }

        public ProviderRegistry (ProviderDefinition[]? definitions = null) {
            initialize_categories ();
            var configured_definitions = definitions ?? BuiltInProviderDefinitions.create_all ();
            foreach (var definition in configured_definitions)
                add (definition);
            validate ();
        }

        public ProviderDefinition? get_by_id (string provider_id) {
            return definitions_by_id.get (provider_id);
        }

        public new ProviderDefinition[] get (Category category) {
            var definitions = definitions_by_category.get (category);
            if (definitions == null)
                return {};
            return definitions.to_array ();
        }

        public ProviderDefinition[] get_all () {
            var copied = new ArrayList<ProviderDefinition> ();
            foreach (var category in new Category[] {
                Category.DXVK, Category.VKD3D, Category.PROTON, Category.WINE
            }) {
                foreach (var definition in get (category))
                    copied.add (definition);
            }
            return copied.to_array ();
        }

        public ProviderDefinitionValidationResult[] get_validation_results () {
            return validation_results.to_array ();
        }

        private void initialize_categories () {
            foreach (var category in new Category[] {
                Category.DXVK, Category.VKD3D, Category.PROTON, Category.WINE
            }) {
                definitions_by_category.set (category, new ArrayList<ProviderDefinition> ());
            }
        }

        private void add (ProviderDefinition definition) {
            all_definitions.add (definition);

            var category_definitions = definitions_by_category.get (definition.category);
            if (category_definitions != null)
                category_definitions.add (definition);

            // Keep the first definition addressable for diagnostics and callers
            // of custom fixture registries; duplicates make the registry invalid.
            if (!definitions_by_id.has_key (definition.provider_id))
                definitions_by_id.set (definition.provider_id, definition);
        }

        private void validate () {
            var seen_provider_ids = new HashSet<string> ();
            foreach (var definition in all_definitions) {
                var messages = new ArrayList<string> ();

                if (definition.provider_id == "")
                    messages.add ("provider ID is empty");
                if (!seen_provider_ids.add (definition.provider_id))
                    messages.add ("provider ID is duplicated");

                if (definition.title == "")
                    messages.add ("title is empty");
                if (definition.endpoint == "")
                    messages.add ("endpoint is empty");
                if (definition.repository_url == "")
                    messages.add ("repository URL is empty");
                if (definition.source_id == "")
                    messages.add ("source type has no supported source mapping");

                validate_variants (definition, messages);
                validate_install_layouts (definition, messages);
                validate_legacy_endpoints (definition, messages);
                validate_legacy_titles (definition, messages);

                validate_actions_source (definition, messages);
                var preview_feed = definition.preview_feed;
                if (preview_feed != null) {
                    if (!preview_feed.preview_only || preview_feed.preview_feed != null ||
                        preview_feed.category != definition.category || preview_feed.provider_id != definition.provider_id)
                        messages.add ("preview feed must be a separate preview-only source for the same tool");
                    validate_variants (preview_feed, messages);
                    validate_install_layouts (preview_feed, messages);
                    validate_actions_source (preview_feed, messages);
                    var stable_variants = new HashSet<string> ();
                    foreach (var variant in definition.get_variants ())
                        stable_variants.add (variant.id);
                    foreach (var variant in preview_feed.get_variants ()) {
                        if (!stable_variants.contains (variant.id))
                            messages.add ("preview feed variant ID must also be defined on the tool: " + variant.id);
                    }
                }

                if (messages.size > 0) {
                    validation_results.add (new ProviderDefinitionValidationResult (
                        definition.provider_id, messages.to_array ()
                    ));
                }
            }
        }

        private static void validate_actions_source (ProviderDefinition definition, ArrayList<string> messages) {
            if (definition.source_type == SourceType.GITHUB_ACTIONS && definition.url_template == "")
                messages.add ("GitHub Actions source requires a URL template");
            if (definition.source_type != SourceType.GITHUB_ACTIONS && definition.url_template != "")
                messages.add ("only GitHub Actions sources may have a URL template");
            if (definition.source_type == SourceType.GITHUB_ACTIONS && definition.preview_only &&
                (definition.actions_branch == "" || !definition.url_template.contains ("{sha}") ||
                 !definition.url_template.contains ("{id}") || !definition.endpoint.contains ("/actions/workflows/")))
                messages.add ("GitHub Actions previews require a branch, a workflow endpoint and a run/commit URL template");
        }

        private static void validate_variants (ProviderDefinition definition, ArrayList<string> messages) {
            validate_variant_collection (definition.get_fallback_variants (), messages);
            foreach (var set in definition.get_release_variant_sets ())
                validate_variant_collection (set.get_variants (), messages);
            if (definition.single_archive_releases && definition.get_variants ().length != 1)
                messages.add ("single-archive releases require exactly one variant");
        }

        private static void validate_variant_collection (VariantDefinition[] variants, ArrayList<string> messages) {
            if (variants.length == 0) {
                messages.add ("variants are missing");
                return;
            }

            var variant_ids = new HashSet<string> ();
            var default_count = 0;
            foreach (var variant in variants) {
                if (variant.id == "")
                    messages.add ("variant ID is empty");
                if (!variant_ids.add (variant.id))
                    messages.add ("variant ID is duplicated: %s".printf (variant.id));
                if (variant.name == "")
                    messages.add ("variant name is empty");
                if (variant.format == "")
                    messages.add ("variant format is empty");
                var asset_formats = new HashSet<string> ();
                asset_formats.add (variant.format);
                foreach (var alternate_format in variant.alternate_formats) {
                    if (alternate_format == "")
                        messages.add ("variant alternate format is empty: %s".printf (variant.id));
                    if (!asset_formats.add (alternate_format))
                        messages.add ("variant asset format is duplicated: %s".printf (variant.id));
                }
                if (variant.is_default)
                    default_count++;

                var compatibility = variant.compatibility;
                var architectures = compatibility.get_supported_architectures ();
                var seen_architectures = new HashSet<CpuArchitecture> ();
                foreach (var architecture in architectures) {
                    if (architecture == CpuArchitecture.UNKNOWN)
                        messages.add ("variant compatibility contains unknown architecture: %s".printf (variant.id));
                    if (!seen_architectures.add (architecture))
                        messages.add ("variant compatibility architecture is duplicated: %s".printf (variant.id));
                }
                var has_x86_64 = seen_architectures.contains (CpuArchitecture.X86_64);
                var has_aarch64 = seen_architectures.contains (CpuArchitecture.AARCH64);
                if (compatibility.architecture_independent &&
                    (architectures.length > 0 ||
                     compatibility.minimum_x86_64_level != X86_64Level.UNKNOWN ||
                     compatibility.minimum_aarch64_level != Aarch64Level.UNKNOWN))
                    messages.add ("architecture-independent variant compatibility must not declare architectures or ISA levels: %s".printf (variant.id));
                if (compatibility.minimum_x86_64_level != X86_64Level.UNKNOWN && !has_x86_64)
                    messages.add ("x86-64 compatibility level requires x86-64 architecture: %s".printf (variant.id));
                if (has_x86_64 && compatibility.minimum_x86_64_level < X86_64Level.BASELINE)
                    messages.add ("x86-64 compatibility requires at least the baseline level: %s".printf (variant.id));
                if (compatibility.minimum_aarch64_level != Aarch64Level.UNKNOWN && !has_aarch64)
                    messages.add ("AArch64 compatibility level requires AArch64 architecture: %s".printf (variant.id));
                if (has_aarch64 && compatibility.minimum_aarch64_level < Aarch64Level.V8_0)
                    messages.add ("AArch64 compatibility requires at least the Armv8.0 level: %s".printf (variant.id));
            }

            if (default_count == 0)
                messages.add ("default variant is missing");
            else if (default_count > 1)
                messages.add ("more than one default variant is configured");
        }

        private static void validate_install_layouts (ProviderDefinition definition, ArrayList<string> messages) {
            var layouts = definition.get_install_layouts ();
            if (layouts.length == 0) {
                messages.add ("install layouts are missing");
                return;
            }

            var launcher_family_ids = new HashSet<string> ();
            var has_default_layout = false;
            foreach (var layout in layouts) {
                if (layout.launcher_family_id == "")
                    messages.add ("launcher family ID is empty");
                if (!launcher_family_ids.add (layout.launcher_family_id))
                    messages.add ("install layout is duplicated for launcher family: %s".printf (layout.launcher_family_id));
                if (layout.launcher_family_id == "default")
                    has_default_layout = true;
            }

            if (!has_default_layout)
                messages.add ("default install layout is missing");
        }

        private static void validate_legacy_titles (ProviderDefinition definition, ArrayList<string> messages) {
            var seen_titles = new HashSet<string> ();
            foreach (var legacy_title in definition.legacy_titles) {
                if (legacy_title.strip () == "")
                    messages.add ("legacy title is empty");
                if (legacy_title == definition.title)
                    messages.add ("legacy title duplicates the current title");
                if (!seen_titles.add (legacy_title))
                    messages.add ("legacy title is duplicated: %s".printf (legacy_title));
            }
        }

        private static void validate_legacy_endpoints (ProviderDefinition definition, ArrayList<string> messages) {
            var seen_endpoints = new HashSet<string> ();
            foreach (var legacy_endpoint in definition.legacy_endpoints) {
                if (legacy_endpoint == "")
                    messages.add ("legacy endpoint is empty");
                if (legacy_endpoint == definition.endpoint)
                    messages.add ("legacy endpoint duplicates the current endpoint");
                if (!seen_endpoints.add (legacy_endpoint))
                    messages.add ("legacy endpoint is duplicated: %s".printf (legacy_endpoint));
            }
        }
    }
}
