# The image index includes linux/amd64 and linux/arm64. Record the selected
# platform manifest as well as the index and local image ID in the build.
APPIMAGE_BUILDER=ghcr.io/pkgforge-dev/archlinux@sha256:577047b0f23dee2d7d46e4ca10e13e7d1c1041c8959bc5844c0eb2741ae15729
APPIMAGE_BUILDER_AMD64=sha256:7d3f5ba73e3c18d4509eca1aedb9e567256a7734c26f1d0746a02227a70dd929
APPIMAGE_BUILDER_ARM64=sha256:b2efacb1584ec5cd791cabcfd3d8086ea1e0abd76ea57af5fb0c1a6da806e08d

APPIMAGE_HELPER_REVISION=eb16a61c41a5c5512d273a907ad3337efb99e331
APPIMAGE_HELPER_BASE=https://raw.githubusercontent.com/pkgforge-dev/Anylinux-AppImages/$APPIMAGE_HELPER_REVISION/useful-tools
APPIMAGE_QUICK_SHARUN_SHA256=f76fdd43584690802a3998ef5b52566f95188b2f4f9be58a8c02884a550336bd
APPIMAGE_DEBLOATED_SHA256=ed6040110f3c5793be0cb577dc60f2922c90a32ba7e108e37cc1aa0e49fed43b

download_appimage_helper() (
    helper=$1
    checksum=$2
    destination=$3
    staging=$(mktemp -d) || exit 1
    trap 'rm -rf "$staging"' EXIT
    downloaded="$staging/$helper"
    curl --fail --location --retry 3 --output "$downloaded" "$APPIMAGE_HELPER_BASE/$helper.sh" || exit 1
    if ! printf '%s  %s\n' "$checksum" "$downloaded" | sha256sum --check --status; then
        printf 'Checksum verification failed for %s.\n' "$helper" >&2
        exit 1
    fi
    install -m 0755 "$downloaded" "$destination"
)
