#!/bin/sh

set -eu

ARCH=$(uname -m)
REPOSITORY=${GITHUB_REPOSITORY:-Vysp3r/ProtonPlus}
APPIMAGE_APPDIR=${PROTONPLUS_APPIMAGE_APPDIR:-"$PWD/AppDir"}
APPIMAGE_LOCALE_SOURCE=${PROTONPLUS_APPIMAGE_LOCALE_SOURCE:-/usr/share/locale}
VERIFY_ENVIRONMENT=${1:-}
APPIMAGETOOL_VERSION=1.9.1

case "$APPIMAGE_APPDIR" in
    /*) ;;
    *) APPIMAGE_APPDIR="$PWD/$APPIMAGE_APPDIR" ;;
esac

case "$ARCH" in
    x86_64) appimagetool_sha256=ed4ce84f0d9caff66f50bcca6ff6f35aae54ce8135408b3fa33abfc3cb384eb0 ;;
    aarch64) appimagetool_sha256=f0837e7448a0c1e4e650a93bb3e85802546e60654ef287576f46c71c126a9158 ;;
    *)
        printf 'Unsupported AppImage architecture: %s\n' "$ARCH" >&2
        exit 1
        ;;
esac

set -- /usr/lib/gio/modules/libgiognomeproxy.so \
    /usr/lib/gio/modules/libgiognutls.so \
    /usr/lib/gio/modules/libgiolibproxy.so

verify_linkage() {
    for binary do
        if [ ! -f "$binary" ] || [ ! -r "$binary" ] || [ ! -s "$binary" ]; then
            printf 'Missing or unreadable AppImage input: %s\n' "$binary" >&2
            return 1
        fi
        if ! linkage=$(LC_ALL=C ldd -r "$binary" 2>&1) ||
            printf '%s\n' "$linkage" | grep -Eq 'not found|undefined symbol'; then
            printf 'Unusable linkage for %s\n%s\n' "$binary" "$linkage" >&2
            return 1
        fi
    done
}

if [ "$VERIFY_ENVIRONMENT" = --verify-environment ]; then
    for tool in bash gcc valac meson ninja pkg-config glib-compile-resources \
        glib-compile-schemas msgfmt desktop-file-validate patchelf ldd curl file \
        sha256sum zsyncmake quick-sharun; do
        if ! command -v "$tool" >/dev/null 2>&1; then
            printf 'Required AppImage tool missing: %s\n' "$tool" >&2
            exit 1
        fi
    done
    pacman -Qo "$@"
    verify_linkage "$@"
fi

# Stock Mesa links LLVM. Allow the larger bundle when the smaller Mesa package
# could not be installed.
if command -v pacman >/dev/null 2>&1 && pacman -Q mesa >/dev/null 2>&1; then
    export I_WANT_FAT_APPIMAGE=${I_WANT_FAT_APPIMAGE:-1}
fi

# Build and install locally to /usr
if [ -f build-appimage/meson-private/coredata.dat ]; then
    meson setup build-appimage --wipe --prefix=/usr
else
    meson setup build-appimage --prefix=/usr
fi
meson compile -C build-appimage
meson install -C build-appimage

VERSION=$(bash packaging/set-version.sh --print-version)
if [ "$VERIFY_ENVIRONMENT" = --verify-environment ]; then
    verify_linkage /usr/bin/protonplus
    test "$(GSETTINGS_BACKEND=memory /usr/bin/protonplus version)" = "ProtonPlus $VERSION"
fi
export ARCH VERSION
export ADD_HOOKS="self-updater.bg.hook"
export ICON=/usr/share/icons/hicolor/256x256/apps/com.vysp3r.ProtonPlus.png
export DESKTOP=/usr/share/applications/com.vysp3r.ProtonPlus.desktop
export STARTUPWMCLASS=com.vysp3r.ProtonPlus
export GTK_CLASS_FIX=1
export DEPLOY_P11KIT=1

# Deploy dependencies
APPDIR="$APPIMAGE_APPDIR" OUTPUT_APPIMAGE=0 quick-sharun /usr/bin/protonplus "$@"

# The self-update hook uses this to choose its updater binary. The standard
# AppImage runtime does not export it.
printf 'APPIMAGE_ARCH=%s\n' "$ARCH" >> "$APPIMAGE_APPDIR/.env"

# Quick-Sharun matches catalogs against the lowercase executable name and
# removes ProtonPlus' case-sensitive gettext domain during locale debloating.
# Restore only ProtonPlus catalogs instead of deploying the full locale tree.
find "$APPIMAGE_LOCALE_SOURCE" -type f \
    -path '*/LC_MESSAGES/com.vysp3r.ProtonPlus.mo' \
    -exec sh -c '
        locale_source=$1
        appdir=$2
        shift 2

        for catalog do
            relative_path=${catalog#"$locale_source"/}
            destination=$appdir/share/locale/$relative_path
            mkdir -p "${destination%/*}"
            cp "$catalog" "$destination"
        done
    ' sh "$APPIMAGE_LOCALE_SOURCE" "$APPIMAGE_APPDIR" {} +

# Desktop integration tools look for AppStream metainfo under usr/share.
install -Dm644 data/com.vysp3r.ProtonPlus.metainfo.xml.in \
    "$APPIMAGE_APPDIR/usr/share/metainfo/com.vysp3r.ProtonPlus.metainfo.xml"

# Package the full AppDir as SquashFS for standard AppImage runtimes.
output_dir=./dist
mkdir -p "$output_dir"
package_dir=$(mktemp -d "$output_dir/.appimage.XXXXXX")
trap 'rm -rf "$package_dir"' EXIT

appimagetool="appimagetool-$ARCH.AppImage"
curl --fail --location --retry 3 --output "$package_dir/$appimagetool" \
    "https://github.com/AppImage/appimagetool/releases/download/$APPIMAGETOOL_VERSION/$appimagetool"
printf '%s  %s\n' "$appimagetool_sha256" "$package_dir/$appimagetool" | sha256sum --check
chmod +x "$package_dir/$appimagetool"

file="ProtonPlus-$VERSION-anylinux-$ARCH.AppImage"
update_info="gh-releases-zsync|${REPOSITORY%/*}|${REPOSITORY#*/}|latest|*${ARCH}.AppImage.zsync"
# zsyncmake writes the sidecar in its working directory.
(
    cd "$package_dir"
    APPIMAGE_EXTRACT_AND_RUN=1 "./$appimagetool" --updateinformation "$update_info" "$APPIMAGE_APPDIR" "$file"
)
test -s "$package_dir/$file"
test -s "$package_dir/$file.zsync"
mv "$package_dir/$file" "$package_dir/$file.zsync" "$output_dir/"
