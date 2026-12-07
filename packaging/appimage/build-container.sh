#!/bin/sh

set -eu

mode=${1:---stock-only}
case "$mode" in
    --stock-only|--try-debloated) ;;
    *)
        printf 'Usage: %s [--stock-only|--try-debloated]\n' "$0" >&2
        exit 2
        ;;
esac
: "${VERSION:?Set VERSION to the source archive version}"
: "${ARCH:?Set ARCH to the host architecture}"
test "$(uname -m)" = "$ARCH"

archive="$(pwd)/ProtonPlus-$VERSION-source.tar.gz"
output="$(pwd)/ProtonPlus-$VERSION/dist"
test -s "$archive"
mkdir -p "$output"

script_dir=${0%/*}
[ "$script_dir" != "$0" ] || script_dir=.
. "$script_dir/build-inputs.sh"

case "$ARCH" in
    x86_64) platform=linux/amd64; platform_manifest=$APPIMAGE_BUILDER_AMD64 ;;
    aarch64) platform=linux/arm64; platform_manifest=$APPIMAGE_BUILDER_ARM64 ;;
    *) printf 'Unsupported AppImage architecture: %s\n' "$ARCH" >&2; exit 2 ;;
esac

docker pull --platform "$platform" "$APPIMAGE_BUILDER"
image_id=$(docker image inspect --format '{{.Id}}' "$APPIMAGE_BUILDER")

build_container() {
    docker run --rm --platform "$platform" --entrypoint /bin/sh \
        --env VERSION --env ARCH --env GITHUB_REPOSITORY \
        --mount "type=bind,src=$archive,dst=/source.tar.gz,readonly" \
        --mount "type=bind,src=$output,dst=/output" \
        "$image_id" -ec '
            build_dir=$(mktemp -d) || exit 1
            cd "$build_dir" || exit 1
            tar -xf /source.tar.gz || exit 1
            cd "ProtonPlus-$VERSION" || exit 1

            pacman-key --init || exit 1
            pacman -Sy --noconfirm archlinux-keyring || exit 1
            . packaging/appimage/build-inputs.sh

            /bin/sh packaging/appimage/get-dependencies.sh "$1"
            download_appimage_helper quick-sharun "$APPIMAGE_QUICK_SHARUN_SHA256" /usr/local/bin/quick-sharun || exit 1
            /bin/sh packaging/appimage/build.sh --verify-environment || exit 1

            source_hash=$(sha256sum /source.tar.gz) || exit 1
            provenance="dist/ProtonPlus-$VERSION-anylinux-$ARCH.AppImage.build-inputs"
            {
                printf "architecture=%s\nbuilder=%s\nbuilder_manifest=%s\nbuilder_id=%s\n" "$ARCH" "$2" "$3" "$4"
                printf "source_sha256=%s\ndependency_mode=%s\n" "${source_hash%% *}" "$1"
                printf "quick_sharun_url=%s\nquick_sharun_sha256=%s\n" \
                    "$APPIMAGE_HELPER_BASE/quick-sharun.sh" "$APPIMAGE_QUICK_SHARUN_SHA256"
                if [ "$1" = --try-debloated ]; then
                    printf "optional_helper_url=%s\noptional_helper_sha256=%s\n" \
                        "$APPIMAGE_HELPER_BASE/get-debloated-pkgs.sh" "$APPIMAGE_DEBLOATED_SHA256"
                fi
                printf "\n[installed packages]\n"
                pacman -Q || exit 1
            } > "$provenance"
            cp dist/*.AppImage dist/*.AppImage.zsync "$provenance" /output/ || exit 1
        ' sh "$1" "$APPIMAGE_BUILDER" "$platform_manifest" "$image_id"
}

if build_container "$mode"; then
    exit 0
else
    status=$?
fi

if [ "$mode" = --try-debloated ] && [ "$status" -eq 75 ]; then
    echo "Retrying AppImage build in a fresh stock Arch container."
    build_container --stock-only
else
    exit "$status"
fi
