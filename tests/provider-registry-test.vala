namespace AppTests.ProviderRegistryTest {
    using GLib;
    using ProtonPlus.Models;
    using ProtonPlus.Models.Providers;
    using ProtonPlus.Providers.Sources;

    public void register_tests () {
        Test.add_func ("/provider-registry/built-ins-valid", test_built_ins_are_valid);
        Test.add_func ("/provider-registry/rosemary-steam-targets", test_rosemary_steam_targets);
        Test.add_func ("/provider-registry/lookups-and-order", test_lookups_and_order);
        Test.add_func ("/provider-registry/defensive-collections", test_defensive_collections);
        Test.add_func ("/provider-registry/validation/duplicate-provider", test_duplicate_provider_validation);
        Test.add_func ("/provider-registry/validation/invalid-variant", test_invalid_variant_validation);
        Test.add_func ("/provider-registry/validation/release-variant-sets", test_release_variant_sets_validation);
        Test.add_func ("/provider-registry/validation/single-archive-variants", test_single_archive_variant_validation);
        Test.add_func ("/provider-registry/validation/invalid-layout", test_invalid_layout_validation);
        Test.add_func ("/provider-registry/validation/legacy-endpoints", test_legacy_endpoint_validation);
        Test.add_func ("/provider-registry/validation/legacy-titles", test_legacy_title_validation);
        Test.add_func ("/provider-registry/validation/github-actions-template", test_github_actions_template_validation);
        Test.add_func ("/provider-registry/validation/required-fields-and-source", test_required_field_and_source_validation);
        Test.add_func ("/provider-registry/source-type-fitness", test_source_type_fitness);
        Test.add_func ("/provider-registry/definition-only-provider-creates-standard-tool", test_definition_only_provider_creates_standard_tool);
        Test.add_func ("/provider-registry/unsupported-source-is-rejected", test_unsupported_source_is_rejected);
    }

    private ProviderDefinition valid_definition (string provider_id = "fixture") {
        return new ProviderDefinition (new ProviderConfig () {
            category = Category.PROTON,
            source_type = SourceType.GITHUB,
            provider_id = provider_id,
            title = "Fixture",
            description = "",
            endpoint = "https://example.test/releases",
            repository_url = "https://example.test/source",
            sort_priority = 1,
            variants = { new VariantDefinition ("standard", "default", "$release_name", true) },
            install_layouts = { InstallLayout.template ("default", "$release_name") }
        });
    }

    private Group fixture_group (string family_id = "fixture") {
        var launcher = new Launcher ("Fixture launcher", Launcher.InstallationTypes.SYSTEM, "", {}, family_id);
        return new Group ("Fixture group", "", "", launcher, "fixture");
    }

    private void assert_provider_ids (ProviderDefinition[] definitions, string[] expected_ids) {
        assert (definitions.length == expected_ids.length);
        for (var index = 0; index < definitions.length; index++)
            assert (definitions[index].provider_id == expected_ids[index]);
    }

    private bool has_message (ProviderRegistry registry, string expected_message) {
        foreach (var result in registry.get_validation_results ()) {
            foreach (var message in result.get_messages ()) {
                if (message == expected_message)
                    return true;
            }
        }
        return false;
    }

    private void test_built_ins_are_valid () {
        var registry = new ProviderRegistry ();
        assert (registry.is_valid);
        assert (registry.get_validation_results ().length == 0);

        foreach (var definition in registry.get_all ()) {
            var default_count = 0;
            var variant_ids = new Gee.HashSet<string> ();
            foreach (var variant in definition.get_variants ()) {
                assert (variant_ids.add (variant.id));
                if (variant.is_default)
                    default_count++;
            }
            assert (default_count == 1);

            var launcher_family_ids = new Gee.HashSet<string> ();
            foreach (var layout in definition.get_install_layouts ())
                assert (launcher_family_ids.add (layout.launcher_family_id));
        }
    }

    private void test_rosemary_steam_targets () {
        var definition = new ProviderRegistry ().get_by_id ("rosemary");
        assert (definition != null && definition.niche);
        foreach (var type in new Launcher.InstallationTypes[] {
            Launcher.InstallationTypes.SYSTEM, Launcher.InstallationTypes.FLATPAK, Launcher.InstallationTypes.SNAP
        }) {
            var steam = new Launchers.Steam (type);
            var group = new Group ("Fixture", "", "", steam);
            var tool = ProviderCatalog.create_tool (definition, group);
            assert ((tool != null) == (type != Launcher.InstallationTypes.SNAP));
        }
        var shared_target = new Launcher (
            "Fixture", Launcher.InstallationTypes.SYSTEM, "", {}, "other", null, null, "steam", "steam-system"
        );
        assert (ProviderCatalog.create_tool (definition, new Group ("Fixture", "", "", shared_target)) == null);
    }

    private void test_lookups_and_order () {
        var registry = new ProviderRegistry ();
        var expected_ids = new string[] {
            "dxvk-doitsujin", "dxvk-gplasync-ph42on", "dxvk-sarek", "dxvk-nightly",
            "vkd3d-proton", "vkd3d-lutris", "vkd3d-proton-nightly",
            "proton-ge", "proton-cachyos", "dw-proton", "proton-ge-rtsp", "proton-tkg",
            "proton-em", "proton-cachyos-wineland", "luxtorpeda", "boxtron", "roberta", "proton-anime", "proton-hevc",
            "rosemary",
            "wine-proton", "wine-staging", "wine-staging-tkg", "wine-vanilla"
        };

        assert_provider_ids (registry.get_all (), expected_ids);
        assert_provider_ids (registry.get (Category.DXVK), expected_ids[0:4]);
        assert_provider_ids (registry.get (Category.VKD3D), expected_ids[4:7]);
        assert_provider_ids (registry.get (Category.PROTON), expected_ids[7:20]);
        assert_provider_ids (registry.get (Category.WINE), expected_ids[20:24]);

        foreach (var provider_id in expected_ids) {
            var definition = registry.get_by_id (provider_id);
            assert (definition != null);
            assert (definition.provider_id == provider_id);
        }
        assert (registry.get_by_id ("missing-provider") == null);
    }

    private void test_defensive_collections () {
        var config = new ProviderConfig () {
            title = "Original",
            variants = { new VariantDefinition ("original", "default", "$release_name", true) },
            install_layouts = { InstallLayout.template ("default", "$release_name") },
            asset_filters = { "original" },
            legacy_titles = { "Historical" }
        };
        config.release_variant_sets = { new ReleaseVariantSet ({
            new VariantDefinition ("original", "Current", "current-$release_name", true)
        }) };
        var snapshot = new ProviderDefinition (config);
        config.release_variant_sets[0] = new ReleaseVariantSet ({});
        var sets = snapshot.get_release_variant_sets ();
        sets[0] = new ReleaseVariantSet ({});
        assert (snapshot.get_release_variant_sets ()[0].get_variants ()[0].name == "Current");
        var set_variants = snapshot.get_release_variant_sets ()[0].get_variants ();
        set_variants[0] = new VariantDefinition ("changed", "Changed", "changed", true);
        assert (snapshot.get_release_variant_sets ()[0].get_variants ()[0].id == "original");
        config.title = "Changed";
        config.variants[0] = new VariantDefinition ("changed", "changed", "changed", false);
        config.install_layouts[0] = InstallLayout.template ("default", "changed");
        config.asset_filters[0] = "changed";
        config.legacy_titles[0] = "changed";
        assert (snapshot.title == "Original");
        assert (snapshot.get_variants ()[0].id == "original");
        assert (snapshot.get_install_layout ("default").render ("Tool", "1.0") == "1.0");
        assert (snapshot.asset_filters[0] == "original");
        assert (snapshot.legacy_titles[0] == "Historical");
        var legacy_titles = snapshot.legacy_titles;
        legacy_titles[0] = "changed again";
        assert (snapshot.matches_title ("Historical"));
        assert (!snapshot.matches_title ("changed again"));

        var registry = new ProviderRegistry ();
        var by_category = registry.get (Category.DXVK);
        var all = registry.get_all ();
        var first_id = by_category[0].provider_id;
        var all_first_id = all[0].provider_id;
        by_category[0] = registry.get_by_id ("dxvk-sarek");
        all[0] = registry.get_by_id ("wine-vanilla");
        assert (registry.get (Category.DXVK)[0].provider_id == first_id);
        assert (registry.get_all ()[0].provider_id == all_first_id);

        var filters = registry.get_by_id ("wine-proton").asset_filters;
        filters[0] = "changed";
        assert (registry.get_by_id ("wine-proton").asset_filters[0] == "proton");

        var legacy_endpoints = registry.get_by_id ("dw-proton").legacy_endpoints;
        legacy_endpoints[0] = "changed";
        assert (registry.get_by_id ("dw-proton").legacy_endpoints[0] ==
                "https://dawn.wine/api/v1/repos/dawn-winery/dwproton/releases");

        var alternate_formats = registry.get_by_id ("proton-ge").get_variants ()[0].alternate_formats;
        alternate_formats[0] = "changed";
        assert (registry.get_by_id ("proton-ge").get_variants ()[0].alternate_formats[0] ==
                "$release_name");
    }

    private void test_release_variant_sets_validation () {
        var definition = new ProviderDefinition (new ProviderConfig () {
            provider_id = "fixture-sets", title = "Fixture sets", endpoint = "https://example.test/releases",
            repository_url = "https://example.test/repo",
            variants = { new VariantDefinition ("default", "Default", "$release_name", true) },
            install_layouts = { InstallLayout.template ("default", "$release_name") },
            release_variant_sets = { new ReleaseVariantSet ({
                new VariantDefinition ("extra", "Extra", "extra-$release_name", false)
            }) }
        });
        var registry = new ProviderRegistry ({ definition });
        assert (!registry.is_valid && has_message (registry, "default variant is missing"));
    }

    private void test_duplicate_provider_validation () {
        var registry = new ProviderRegistry ({ valid_definition ("duplicate"), valid_definition ("duplicate") });
        assert (!registry.is_valid);
        assert (has_message (registry, "provider ID is duplicated"));
    }

    private void test_invalid_variant_validation () {
        var definition = new ProviderDefinition (new ProviderConfig () {
            category = Category.PROTON,
            source_type = SourceType.GITHUB,
            provider_id = "invalid-variants",
            title = "Fixture",
            description = "",
            endpoint = "https://example.test/releases",
            repository_url = "https://example.test/source",
            sort_priority = 1,
            variants = {
                new VariantDefinition ("duplicate", "", "", true),
                new VariantDefinition (
                    "duplicate", "second", "$release_name", true, null,
                    { "", "$release_name", "$release_name-alt", "$release_name-alt" }
                )
            },
            install_layouts = { InstallLayout.template ("default", "$release_name") }
        });
        var registry = new ProviderRegistry ({ definition });
        assert (!registry.is_valid);
        assert (has_message (registry, "variant ID is duplicated: duplicate"));
        assert (has_message (registry, "variant name is empty"));
        assert (has_message (registry, "variant format is empty"));
        assert (has_message (registry, "variant alternate format is empty: duplicate"));
        assert (has_message (registry, "variant asset format is duplicated: duplicate"));
        assert (has_message (registry, "more than one default variant is configured"));

        var missing_default = new ProviderDefinition (new ProviderConfig () {
            category = Category.PROTON,
            source_type = SourceType.GITHUB,
            provider_id = "missing-default",
            title = "Fixture",
            description = "",
            endpoint = "https://example.test/releases",
            repository_url = "https://example.test/source",
            sort_priority = 1,
            variants = { new VariantDefinition ("standard", "default", "$release_name", false) },
            install_layouts = { InstallLayout.template ("default", "$release_name") }
        });
        registry = new ProviderRegistry ({ missing_default });
        assert (!registry.is_valid);
        assert (has_message (registry, "default variant is missing"));
    }

    private void test_single_archive_variant_validation () {
        var definition = new ProviderDefinition (new ProviderConfig () {
            category = Category.PROTON,
            source_type = SourceType.GITHUB,
            provider_id = "invalid-single-archive",
            title = "Fixture",
            description = "",
            endpoint = "https://example.test/releases",
            repository_url = "https://example.test/source",
            sort_priority = 1,
            variants = {
                new VariantDefinition ("default", "default", "$release_name", true),
                new VariantDefinition ("alternate", "alternate", "$release_name-alt", false)
            },
            install_layouts = { InstallLayout.template ("default", "$release_name") },
            single_archive_releases = true
        });
        var registry = new ProviderRegistry ({ definition });
        assert (!registry.is_valid);
        assert (has_message (registry, "single-archive releases require exactly one variant"));
    }

    private void test_invalid_layout_validation () {
        var definition = new ProviderDefinition (new ProviderConfig () {
            category = Category.PROTON,
            source_type = SourceType.GITHUB,
            provider_id = "invalid-layouts",
            title = "Fixture",
            description = "",
            endpoint = "https://example.test/releases",
            repository_url = "https://example.test/source",
            sort_priority = 1,
            variants = { new VariantDefinition ("standard", "default", "$release_name", true) },
            install_layouts = {
                InstallLayout.template ("steam", "$release_name"),
                InstallLayout.template ("steam", "$release_name"),
                InstallLayout.template ("", "$release_name")
            }
        });
        var registry = new ProviderRegistry ({ definition });
        assert (!registry.is_valid);
        assert (has_message (registry, "install layout is duplicated for launcher family: steam"));
        assert (has_message (registry, "launcher family ID is empty"));
        assert (has_message (registry, "default install layout is missing"));
    }

    private void test_legacy_title_validation () {
        var configured = new ProviderConfig () {
            provider_id = "invalid-titles",
            title = "Current",
            legacy_titles = { "", "Current", "Historical", "Historical" }
        };
        var registry = new ProviderRegistry ({ new ProviderDefinition (configured) });
        assert (!registry.is_valid);
        assert (has_message (registry, "legacy title is empty"));
        assert (has_message (registry, "legacy title duplicates the current title"));
        assert (has_message (registry, "legacy title is duplicated: Historical"));
    }

    private void test_legacy_endpoint_validation () {
        var definition = new ProviderDefinition (new ProviderConfig () {
            category = Category.PROTON,
            source_type = SourceType.GITHUB,
            provider_id = "invalid-legacy-endpoints",
            title = "Fixture",
            description = "",
            endpoint = "https://example.test/releases",
            repository_url = "https://example.test/source",
            sort_priority = 1,
            variants = { new VariantDefinition ("standard", "default", "$release_name", true) },
            install_layouts = { InstallLayout.template ("default", "$release_name") },
            legacy_endpoints = {
                "",
                "https://example.test/releases",
                "https://example.test/old-releases",
                "https://example.test/old-releases"
            }
        });
        var registry = new ProviderRegistry ({ definition });
        assert (!registry.is_valid);
        assert (has_message (registry, "legacy endpoint is empty"));
        assert (has_message (registry, "legacy endpoint duplicates the current endpoint"));
        assert (has_message (registry,
            "legacy endpoint is duplicated: https://example.test/old-releases"));
    }

    private void test_github_actions_template_validation () {
        var definition = new ProviderDefinition (new ProviderConfig () {
            category = Category.PROTON,
            source_type = SourceType.GITHUB_ACTIONS,
            provider_id = "invalid-actions",
            title = "Fixture",
            description = "",
            endpoint = "https://example.test/releases",
            repository_url = "https://example.test/source",
            sort_priority = 1,
            variants = { new VariantDefinition ("standard", "default", "$release_name", true) },
            install_layouts = { InstallLayout.template ("default", "$release_name") }
        });
        var registry = new ProviderRegistry ({ definition });
        assert (!registry.is_valid);
        assert (has_message (registry, "GitHub Actions source requires a URL template"));

        var accidental_template = new ProviderDefinition (new ProviderConfig () {
            category = Category.PROTON,
            source_type = SourceType.GITHUB,
            provider_id = "invalid-template",
            title = "Fixture",
            description = "",
            endpoint = "https://example.test/releases",
            repository_url = "https://example.test/source",
            sort_priority = 1,
            variants = { new VariantDefinition ("standard", "default", "$release_name", true) },
            install_layouts = { InstallLayout.template ("default", "$release_name") },
            url_template = "https://example.test/artifacts/{id}"
        });
        registry = new ProviderRegistry ({ accidental_template });
        assert (!registry.is_valid);
        assert (has_message (registry, "only GitHub Actions sources may have a URL template"));
    }

    private void test_required_field_and_source_validation () {
        var definition = new ProviderDefinition (new ProviderConfig () {
            category = Category.PROTON,
            source_type = (SourceType) 999,
            provider_id = "",
            title = "",
            description = "",
            endpoint = "",
            repository_url = "",
            sort_priority = 1,
            variants = {},
            install_layouts = {}
        });
        var registry = new ProviderRegistry ({ definition });
        assert (!registry.is_valid);
        assert (has_message (registry, "provider ID is empty"));
        assert (has_message (registry, "title is empty"));
        assert (has_message (registry, "endpoint is empty"));
        assert (has_message (registry, "repository URL is empty"));
        assert (has_message (registry, "source type has no supported source mapping"));
        assert (has_message (registry, "variants are missing"));
        assert (has_message (registry, "install layouts are missing"));
    }

    private void test_source_type_fitness () {
        var source_type_class = (EnumClass) typeof (SourceType).class_ref ();
        var source_ids = new Gee.HashSet<string> ();

        // Vala registers SourceType as a GEnum. Iterating its metadata ensures
        // a newly added enum member reaches the ID and adapter assertions even
        // before a built-in definition uses it.
        foreach (var enum_value in source_type_class.values) {
            var source_type = (SourceType) enum_value.value;
            var source_id = ProviderDefinition.source_id_for (source_type);
            assert (source_id != "");
            assert (source_ids.add (source_id));

            var source = ReleaseSourceRegistry.create (source_type);
            assert (source != null);
            switch (source_type) {
            case SourceType.GITHUB:
                assert (source_id == "github");
                assert (source is GitHubReleaseSource);
                break;
            case SourceType.GITHUB_ACTIONS:
                assert (source_id == "github-actions");
                assert (source is GitHubActionsReleaseSource);
                break;
            case SourceType.GITLAB:
                assert (source_id == "gitlab");
                assert (source is GitLabReleaseSource);
                break;
            case SourceType.FORGEJO:
                assert (source_id == "forgejo");
                assert (source is ForgejoReleaseSource);
                break;
            default:
                assert_not_reached ();
            }
        }
    }

    private void test_definition_only_provider_creates_standard_tool () {
        var definition = valid_definition ("definition-only");
        var registry = new ProviderRegistry ({ definition });
        assert (registry.is_valid);

        var tool = ProviderCatalog.create_tool (definition, fixture_group ());
        assert (tool != null);
        assert (tool is Tools.ProviderTool);
        assert (tool.definition == definition);
        assert (tool.provider_id == "definition-only");
        assert (tool.release_catalog != null);
    }

    private void test_unsupported_source_is_rejected () {
        var definition = new ProviderDefinition (new ProviderConfig () {
            category = Category.PROTON,
            source_type = (SourceType) 999,
            provider_id = "unsupported-source",
            title = "Fixture",
            description = "",
            endpoint = "https://example.test/releases",
            repository_url = "https://example.test/source",
            sort_priority = 1,
            variants = { new VariantDefinition ("standard", "default", "$release_name", true) },
            install_layouts = { InstallLayout.template ("default", "$release_name") }
        });
        var registry = new ProviderRegistry ({ definition });

        assert (!registry.is_valid);
        assert (has_message (registry, "source type has no supported source mapping"));
        assert (definition.source_id == "");
        assert (ProviderDefinition.source_id_for (definition.source_type) == "");
        assert (ReleaseSourceRegistry.create (definition.source_type) == null);
        assert (ProviderCatalog.create_tool (definition, fixture_group ()) == null);
    }
}
