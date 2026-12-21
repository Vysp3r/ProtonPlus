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

# Reinstall the requested packages from the Arch repositories, even when the
# image already has the same versions. Keep this inventory for the file check.
set -- base-devel curl wget git meson ninja vala gcc pkgconf glib2 cairo gtk4 libadwaita \
    json-glib libsoup3 libgee libarchive openssl sqlite libyaml gettext desktop-file-utils appstream \
    libxml2 bluez-libs libnm glib-networking libproxy mesa patchelf sdl3 \
    libx11 libxrandr libxss pulseaudio pulseaudio-alsa xorg-server-xvfb

echo "Installing stock AppImage build dependencies..."
pacman -Syu --noconfirm "$@" || exit 1
pacman -Qk "$@" || exit 1

if [ "$mode" = --stock-only ]; then
    exit 0
fi

script_dir=${0%/*}
[ "$script_dir" != "$0" ] || script_dir=.
. "$script_dir/build-inputs.sh"

helper_dir=$(mktemp -d) || exit 75
trap 'rm -rf "$helper_dir"' EXIT
helper="$helper_dir/get-debloated-pkgs"
if ! download_appimage_helper get-debloated-pkgs "$APPIMAGE_DEBLOATED_SHA256" "$helper"; then
    echo "Could not prepare the optional AppImage dependency helper." >&2
    exit 75
fi

echo "Installing optional debloated packages..."
if ! "$helper" --add-common --prefer-nano; then
    echo "Optional AppImage dependencies failed. Discard this build environment." >&2
    exit 75
fi
