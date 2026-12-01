namespace ProtonPlus.Models.Providers {
    internal class Vkd3dDefinitions : Object {
        internal static ProviderDefinition[] create () {
            return {
                new ProviderDefinition (new ProviderConfig () {
                    category = Category.VKD3D,
                    source_type = SourceType.GITHUB,
                    provider_id = "vkd3d-proton",
                    title = "VKD3D-Proton",
                    description = N_ ("Translates Direct3D 12 to Vulkan for Windows applications running through Proton or Wine."),
                    endpoint = "https://api.github.com/repos/HansKristian-Work/vkd3d-proton/releases",
                    repository_url = "https://github.com/HansKristian-Work/vkd3d-proton",
                    sort_priority = 1,
                    variants = { new VariantDefinition ("standard", "default", "vkd3d-proton-$release_version", true) },
                    install_layouts = { InstallLayout.replace ("default", "$release_name", "v", "vkd3d-proton-") },
                    single_archive_releases = true
                }),
                new ProviderDefinition (new ProviderConfig () {
                    category = Category.VKD3D,
                    source_type = SourceType.GITHUB,
                    provider_id = "vkd3d-lutris",
                    title = "VKD3D-Lutris",
                    description = N_ ("Lutris runtime build of VKD3D-Proton for Direct3D 12 games."),
                    endpoint = "https://api.github.com/repos/lutris/vkd3d/releases",
                    repository_url = "https://github.com/lutris/vkd3d",
                    sort_priority = 2,
                    variants = { new VariantDefinition ("standard", "default", "vkd3d-$release_version", true) },
                    install_layouts = { InstallLayout.template ("default", "$release_name") },
                    single_archive_releases = true,
                    legacy = true
                }),
                new ProviderDefinition (new ProviderConfig () {
                    category = Category.VKD3D,
                    source_type = SourceType.GITHUB_ACTIONS,
                    provider_id = "vkd3d-proton-nightly",
                    title = "VKD3D-Proton Nightly",
                    description = N_ ("Development builds of VKD3D-Proton from upstream CI."),
                    endpoint = "https://api.github.com/repos/HansKristian-Work/vkd3d-proton/actions/workflows/artifacts.yml/runs",
                    repository_url = "https://github.com/HansKristian-Work/vkd3d-proton",
                    sort_priority = 3,
                    variants = { new VariantDefinition ("standard", "default", "vkd3d-proton-master-$release_name.zip", true) },
                    install_layouts = { InstallLayout.template ("default", "vkd3d-proton-nightly-$release_name") },
                    url_template = "https://nightly.link/HansKristian-Work/vkd3d-proton/actions/runs/{id}/vkd3d-proton-master-{sha}.zip",
                    actions_branch = "master",
                    archive_install_requirement = ArchiveInstallRequirement.FLAT_ARCHIVE,
                    preview_only = true
                })
            };
        }
    }
}
