namespace ProtonPlus.Models.Providers {
    internal class Vkd3dDefinitions : Object {
        internal static ProviderDefinition[] create () {
            return {
                new ProviderDefinition (new ProviderConfig () {
                    category = Category.VKD3D,
                    source_type = SourceType.GITHUB,
                    provider_id = "vkd3d-proton",
                    shared_payload_layout = SharedPayloadLayout.TRANSLATION_LIBRARIES,
                    title = "VKD3D-Proton",
                    description = N_ ("Translates Direct3D 12 to Vulkan for Windows applications running through Proton or Wine."),
                    endpoint = "https://api.github.com/repos/HansKristian-Work/vkd3d-proton/releases",
                    repository_url = "https://github.com/HansKristian-Work/vkd3d-proton",
                    sort_priority = 1,
                    variants = { new VariantDefinition ("standard", "default", "vkd3d-proton-$release_version", true) },
                    install_layouts = { InstallLayout.replace ("default", "$release_name", "v", "vkd3d-proton-") },
                    single_archive_releases = true,
                    preview_feed = ProviderDefinition.actions_preview (
                        Category.VKD3D, "vkd3d-proton", "VKD3D-Proton", "HansKristian-Work/vkd3d-proton", "vkd3d-proton"
                    )
                }),
                new ProviderDefinition (new ProviderConfig () {
                    category = Category.VKD3D,
                    source_type = SourceType.GITHUB,
                    provider_id = "vkd3d-lutris",
                    shared_payload_layout = SharedPayloadLayout.TRANSLATION_LIBRARIES,
                    title = "VKD3D-Lutris",
                    description = N_ ("Lutris runtime build of VKD3D-Proton for Direct3D 12 games."),
                    endpoint = "https://api.github.com/repos/lutris/vkd3d/releases",
                    repository_url = "https://github.com/lutris/vkd3d",
                    sort_priority = 2,
                    variants = { new VariantDefinition ("standard", "default", "vkd3d-$release_version", true) },
                    install_layouts = { InstallLayout.template ("default", "$release_name") },
                    single_archive_releases = true,
                    legacy = true
                })
            };
        }
    }
}
