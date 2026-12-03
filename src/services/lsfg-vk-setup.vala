namespace ProtonPlus.Services {
    public enum LsfgVkAvailability {
        UNKNOWN,
        DETECTED,
        MISSING,
        LEGACY_LAYER
    }

    public class LsfgVkSetup : Object {
        public const string NATIVE_GUIDE = "https://lsfg-vk.dev/docs/installation/";
        public const string FLATPAK_GUIDE = "https://lsfg-vk.dev/docs/installation/flatpak/";
        public const string UPGRADE_GUIDE = "https://lsfg-vk.dev/blog/release-v2.0.0/#installation";

        public LsfgVkAvailability layer { get; construct; }
        public LsfgVkAvailability dll { get; construct; }

        public LsfgVkSetup (LsfgVkAvailability layer = LsfgVkAvailability.UNKNOWN,
                            LsfgVkAvailability dll = LsfgVkAvailability.UNKNOWN) {
            Object (layer: layer, dll: dll);
        }
    }

    public interface LsfgVkProbeBackend : Object {
        public abstract async string? inspect (string[] argv, Cancellable cancellable);
    }

    internal class LsfgVkSubprocessProbe : Object, LsfgVkProbeBackend {
        public async string? inspect (string[] argv, Cancellable cancellable) {
            if (cancellable.is_cancelled ())
                return null;
            try {
                var process = new Subprocess.newv (argv, SubprocessFlags.STDOUT_PIPE | SubprocessFlags.STDERR_SILENCE);
                var request = new Cancellable ();
                var cancellation = cancellable.connect (() => request.cancel ());
                var timer = Timeout.add_seconds (5, () => {
                    request.cancel ();
                    return Source.CONTINUE;
                });
                try {
                    string? output;
                    yield process.communicate_utf8_async (null, request, out output, null);
                    return process.get_successful () ? output : null;
                } finally {
                    Source.remove (timer);
                    if (cancellation != 0)
                        cancellable.disconnect (cancellation);
                    if (request.is_cancelled ())
                        process.force_exit ();
                }
            } catch (Error error) {
                debug ("lsfg-vk setup probe: %s", error.message);
                return null;
            }
        }
    }

    public class LsfgVkSetupProbe : Object {
        private LsfgVkProbeBackend backend;

        // Inspect files from the launcher's namespace. The Flatpak runtime's mounted
        // files already reflect its branch, extension conditions and overrides.
        private const string SCRIPT = """
            layer=unknown
            legacy_layer=no
            dll=unknown
            runtime=native
            mount=/usr/lib/extensions/vulkan/lsfgvk
            if [ "$1" = flatpak ]; then
                runtime=$(sed -n '/^\[Application\]/,/^\[/s/^runtime=//p' /.flatpak-info | head -n 1)
                [ -n "$runtime" ] || exit 1
            fi

            manifest_matches() {
                printf '%s\n' "$1" | grep -Eq "\"name\"[[:space:]]*:[[:space:]]*\"$2\"" &&
                    printf '%s\n' "$1" | grep -Eq "\"implementation_version\"[[:space:]]*:[[:space:]]*(\"$3\"|$3)[[:space:],}]"
            }

            manifest_library_readable() {
                library=$(printf '%s\n' "$2" | sed -n 's/.*"library_path"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' | head -n 1)
                case "$library" in
                    /*) [ -f "$library" ] && [ -r "$library" ] ;;
                    */*) [ -f "${1%/*}/$library" ] && [ -r "${1%/*}/$library" ] ;;
                    liblsfg-vk.so|liblsfg-vk-layer*.so)
                        command -v ldconfig >/dev/null || return 1
                        resolved=$(ldconfig -p 2>/dev/null | awk -v name="$library" '$1 == name { print $NF; exit }')
                        [ -f "$resolved" ] && [ -r "$resolved" ] ;;
                    *) return 1 ;;
                esac
            }

            inspect_manifests() {
                for manifest do
                    [ -f "$manifest" ] && [ -r "$manifest" ] || continue
                    contents=$(head -c 65536 "$manifest") || continue
                    if manifest_matches "$contents" 'VK_LAYER_LSFGVK_frame_generation(_x86)?' 2; then
                        if manifest_library_readable "$manifest" "$contents"; then
                            layer=detected
                            return
                        fi
                        layer=unknown
                    elif manifest_matches "$contents" 'VK_LAYER_LS_frame_generation' 1 &&
                        manifest_library_readable "$manifest" "$contents"; then
                        legacy_layer=yes
                    fi
                done
            }

            if [ -z "${VK_IMPLICIT_LAYER_PATH-}${VK_ADD_IMPLICIT_LAYER_PATH-}${VK_LOADER_LAYERS_DISABLE-}${VK_LOADER_LAYERS_ALLOW-}" ]; then
                if command -v vulkaninfo >/dev/null && command -v timeout >/dev/null; then
                    info=$(timeout -k 1s 2s vulkaninfo --summary) && {
                        if printf '%s\n' "$info" | grep -Eq '^[[:space:]]*VK_LAYER_LSFGVK_frame_generation(_x86)?[[:space:]].*layer version 2([[:space:]]|$)'; then
                            layer=detected
                        elif [ "$1" = native ]; then
                            layer=missing
                        fi
                        if printf '%s\n' "$info" | grep -Eq '^[[:space:]]*VK_LAYER_LS_frame_generation[[:space:]].*layer version 1([[:space:]]|$)'; then
                            legacy_layer=yes
                        fi
                    }
                fi
                if [ "$layer" != detected ] && [ "$1" = flatpak ]; then
                    merged=/usr/lib/extensions/vulkan/share/vulkan/implicit_layer.d
                    if grep -Eq '^(app|runtime)-extensions=(.*;)?org\.freedesktop\.Platform\.VulkanLayer\.lsfgvk=' /.flatpak-info &&
                        printf ':%s:' "${XDG_DATA_DIRS-}" | grep -Fq ':/usr/lib/extensions/vulkan/share:'; then
                        inspect_manifests "$merged"/*.json
                    elif [ -r /usr/lib/extensions/vulkan ] && [ -x /usr/lib/extensions/vulkan ] &&
                        [ ! -e "$mount" ]; then
                        layer=missing
                    fi
                fi
                if [ "$layer" != detected ]; then
                    data="${XDG_DATA_HOME:-$HOME/.local/share}"
                    for dir in "$data" "${XDG_CONFIG_HOME:-$HOME/.config}" /app/share /usr/local/share /usr/share /etc; do
                        implicit="$dir/vulkan/implicit_layer.d"
                        inspect_manifests "$implicit"/VkLayer_LSFGVK_frame_generation*.json \
                            "$implicit"/VkLayer_LS_frame_generation.json
                        [ "$layer" != detected ] || break
                    done
                fi
                if [ "$layer" != detected ] && [ "$legacy_layer" = yes ]; then
                    layer=legacy
                fi
            fi

            accessible_parent() {
                case "$1" in /*) ;; *) return 1 ;; esac
                parent=${1%/*}
                while [ ! -e "$parent" ] && [ ! -L "$parent" ]; do
                    parent=${parent%/*}
                    [ -n "$parent" ] || parent=/
                done
                [ -d "$parent" ] && [ -x "$parent" ]
            }

            only_default_library() {
                [ -f "$1" ] && [ -r "$1" ] || return 1
                size=$(stat -c %s -- "$1") || return 1
                [ "$size" -gt 0 ] && [ "$size" -le 65536 ] || return 1
                primary=$(realpath -e -- "$2") || return 1
                # An alternate, old-format or unreadable library list leaves DLL status unknown.
                paths=$(awk -F '"' '$2 == "path" { if (NF != 5) exit 1; print $4 }' "$1") || return 1
                [ "$paths" = "$primary" ]
            }

            config="${XDG_CONFIG_HOME:-$HOME/.config}/lsfg-vk/conf.toml"
            custom=
            if [ "${LSFGVK_CONFIG+x}${LSFGVK_ENV+x}${LSFGVK_DLL_PATH+x}" != "" ]; then
                custom=yes
            elif [ -e "$config" ] || [ -L "$config" ]; then
                # Leave TOML to upstream. Use default paths only if the complete
                # readable file contains no possible DLL override.
                size=$(stat -Lc %s -- "$config" 2>/dev/null)
                if [ ! -f "$config" ] || [ ! -r "$config" ] || [ "${size:-65537}" -gt 65536 ]; then
                    custom=yes
                else
                    grep -Eiq 'dll|\\' "$config"
                    [ "$?" -eq 1 ] || custom=yes
                fi
            elif ! accessible_parent "$config"; then
                custom=yes
            fi
            libraries=
            if [ -z "$custom" ]; then
                for root in "$2" "${XDG_DATA_HOME:-$HOME/.local/share}/Steam" "$HOME/.local/share/Steam" \
                    "$HOME/.steam/steam" "$HOME/.steam/root" "$HOME/.steam/debian-installation" \
                    "$HOME/.var/app/com.valvesoftware.Steam/data/Steam" /usr/share/steam; do
                    [ -n "$root" ] || continue
                    path="$root/steamapps/common/Lossless Scaling/lsfg-vk.dll"
                    if [ -f "$path" ] && [ -r "$path" ]; then dll=detected; break; fi
                    if [ -e "$path" ] || [ -L "$path" ] || ! accessible_parent "$path"; then
                        libraries=unverified
                    fi
                    for folders in "$root/steamapps/libraryfolders.vdf" "$root/config/libraryfolders.vdf"; do
                        if [ -e "$folders" ] || [ -L "$folders" ]; then
                            only_default_library "$folders" "$root" || libraries=unverified
                        elif ! accessible_parent "$folders"; then
                            libraries=unverified
                        fi
                    done
                done
                if [ "$dll" = unknown ] && [ "$1" = native ] && [ -z "$libraries" ] && [ -x "$HOME" ]; then
                    dll=missing
                fi
            fi
            printf '%s\n%s\n%s\n' "$runtime" "$layer" "$dll"
            """;

        public LsfgVkSetupProbe (LsfgVkProbeBackend? backend = null) {
            this.backend = backend ?? new LsfgVkSubprocessProbe ();
        }

        public async LsfgVkSetup inspect (Models.Launcher launcher, bool protonplus_flatpak, Cancellable cancellable) {
            var type = launcher.installation_type;
            if (type == Models.Launcher.InstallationTypes.SNAP)
                return new LsfgVkSetup ();
            var flatpak = type == Models.Launcher.InstallationTypes.FLATPAK;
            string[] argv = protonplus_flatpak ? new string[] { "flatpak-spawn", "--host", "--watch-bus" } : new string[0];
            if (flatpak) {
                var id = (launcher is Models.Launchers.Steam) ? "com.valvesoftware.Steam" : "net.lutris.Lutris";
                argv += "flatpak";
                argv += "run";
                argv += "--command=sh";
                argv += Utils.System.FLATPAK_RUNNER_PROBE_OPTION;
                argv += id;
            } else {
                argv += "/bin/sh";
            }
            argv += "-c";
            argv += SCRIPT;
            argv += "lsfg-vk-setup";
            argv += flatpak ? "flatpak" : "native";
            argv += (launcher is Models.Launchers.Steam) ? launcher.directory : "";
            var output = yield backend.inspect (argv, cancellable);
            if (output == null || cancellable.is_cancelled ())
                return new LsfgVkSetup ();
            var lines = output.strip ().split ("\n");
            if (lines.length != 3 || (flatpak ? (!valid_runtime (lines[0])) : lines[0] != "native"))
                return new LsfgVkSetup ();
            var layer = lines[1] == "legacy" ? LsfgVkAvailability.LEGACY_LAYER : availability (lines[1]);
            return new LsfgVkSetup (layer, availability (lines[2]));
        }

        private static bool valid_runtime (string value) {
            return Regex.match_simple ("""\A(?:runtime/)?[^/\s]+/[^/\s]+/[^/\s]+\z""", value);
        }

        private static LsfgVkAvailability availability (string value) {
            if (value == "detected")
                return LsfgVkAvailability.DETECTED;
            return value == "missing" ? LsfgVkAvailability.MISSING : LsfgVkAvailability.UNKNOWN;
        }
    }
}
