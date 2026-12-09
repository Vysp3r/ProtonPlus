namespace ProtonPlus.Services {
    // Registration lives inside the staged runtime. Promotion, backup and
    // registration rollback are therefore the same atomic directory transaction.
    public class TinkerGameWorkflow : StandardArchiveWorkflow {
        public override ReturnCode validate_install (InstallJob job, bool replace_existing) {
            if (job.mode != InstallJob.Mode.TINKER_GAME)
                return ReturnCode.INVALID_CONFIGURATION;
            var platform_error = get_platform_error (job.tool.group.launcher);
            if (platform_error != null) {
                job.error_message = platform_error;
                return ReturnCode.UNSUPPORTED_OPERATION;
            }
            if (exists (job.install_location) && !is_owned (job)) {
                job.error_message = _("This TinkerGame installation is not managed by ProtonPlus.");
                return ReturnCode.INVALID_CONFIGURATION;
            }
            return base.validate_install (job, replace_existing);
        }

        internal static bool is_supported_on (Models.Launcher launcher) {
            return !Globals.HOST_IS_STEAM_OS &&
                launcher.installation_type == Models.Launcher.InstallationTypes.SYSTEM;
        }

        internal static string? get_platform_error (Models.Launcher launcher) {
            return is_supported_on (launcher) ? null : _("TinkerGame requires native Steam outside SteamOS.");
        }

        internal static bool exists (string path) {
            return FileUtils.test (path, FileTest.EXISTS) || FileUtils.test (path, FileTest.IS_SYMLINK);
        }

        private bool is_owned (InstallJob job) {
            if (FileUtils.test (job.install_location, FileTest.IS_SYMLINK) ||
                FileUtils.test (Path.build_filename (job.install_location, ".protonplus"), FileTest.IS_SYMLINK))
                return false;
            var metadata = Utils.Metadata.load (job.install_location);
            return metadata.tool_id == job.tool.id && metadata.provider_id == "tinkergame";
        }

        public static bool yad_version_supported (string output) {
            var status = SteamTinkerLaunchYadCompatibility.classify_version_output (output);
            return status == SteamTinkerLaunchYadCompatibility.Status.SUPPORTED ||
                status == SteamTinkerLaunchYadCompatibility.Status.INCOMPATIBLE_15;
        }

        protected virtual async string missing_dependencies () {
            var missing = new Gee.ArrayList<string> ();
            // checkIntDeps at the reviewed revision requires xdotool despite
            // README describing it as optional. jq is needed by data readers.
            string[] dependencies = { "bash", "git", "pgrep", "pidof", "pkill", "tar", "unzip",
                "wget", "xdotool", "xprop", "xrandr", "xwininfo", "xxd", "jq", "steam" };
            foreach (var dependency in dependencies)
                if (!yield Utils.System.check_dependency (dependency))
                    missing.add (dependency);
            if (!yield Utils.System.check_dependency ("awk"))
                missing.add ("awk");
            if (!yield Utils.System.check_dependency ("yad"))
                missing.add ("yad >= 7.2");
            else {
                var version = yield Utils.System.run_command ("yad --version");
                if (!yad_version_supported (version.stdout))
                    missing.add ("yad >= 7.2");
            }
            return string.joinv (", ", missing.to_array ());
        }

        public override async ReturnCode install (InstallJob job, bool replace_existing) {
            var validation = validate_install (job, replace_existing);
            if (validation != ReturnCode.RUNNER_INSTALLED)
                return validation;
            var parent = Path.get_dirname (job.install_location);
            var writable = yield can_write_install_directory (File.new_for_path (parent), job.get_cancellable ());
            if (job.canceled)
                return ReturnCode.EXTRACTION_FAILED;
            if (!writable) {
                job.error_message = _("Cannot write to the Steam compatibility tools directory: %s").printf (parent);
                return ReturnCode.FILESYSTEM_ERROR;
            }
            var missing = yield missing_dependencies ();
            if (missing != "") {
                job.error_message = _("Missing TinkerGame dependencies:\n%s").printf (missing);
                return ReturnCode.INVALID_CONFIGURATION;
            }
            if (job.canceled)
                return ReturnCode.EXTRACTION_FAILED;
            var result = yield base.install (job, replace_existing);
            if (result == ReturnCode.RUNNER_INSTALLED && job.replacement_backup_path != null) {
                var commit = yield commit_replacement (job, (!) job.replacement_backup_path);
                job.replacement_backup_path = null;
                if (commit != ReturnCode.RUNNER_UPDATED)
                    return commit;
            }
            return result;
        }

        private static async bool can_write_install_directory (File install_directory, Cancellable cancellable) {
            File? directory = install_directory;
            while (directory != null) {
                try {
                    var info = yield directory.query_info_async (
                        "standard::type,access::can-write,access::can-execute", FileQueryInfoFlags.NONE,
                        Priority.DEFAULT, cancellable);
                    return info.get_file_type () == FileType.DIRECTORY &&
                        info.get_attribute_boolean (FileAttribute.ACCESS_CAN_WRITE) &&
                        info.get_attribute_boolean (FileAttribute.ACCESS_CAN_EXECUTE);
                } catch (IOError.NOT_FOUND e) {
                    // The archive workflow can create a missing directory.
                    directory = directory.get_parent ();
                } catch (Error e) {
                    return false;
                }
            }
            return false;
        }

        protected override async ReturnCode prepare_staged_installation (InstallJob job, string path) {
            string[] generated = { "compatibilitytool.vdf", "toolmanifest.vdf", ".protonplus" };
            foreach (var name in generated)
                if (exists (Path.build_filename (path, name)))
                    return ReturnCode.INVALID_DATA;
            if (!yield validate_runtime_async (path)) {
                job.error_message = _("The TinkerGame archive is invalid or incomplete.");
                return ReturnCode.INVALID_DATA;
            }
            // Bind data resolution to this runtime even if a system-wide copy
            // exists. This exact assignment is verified against the reviewed upstream source.
            var paths = Path.build_filename (path, "lib", "core", "paths.sh");
            var content = Utils.Filesystem.get_file_content (paths);
            var original = "SYSTEMSTLCFGDIR=\"$PREFIX/share/${PROGNAME,,}\"";
            if (!content.contains (original) || !Utils.Filesystem.modify_file (
                    paths, content.replace (original, "SYSTEMSTLCFGDIR=\"$TG_LIBDIR/..\"")))
                return ReturnCode.INVALID_DATA;
            var executable = File.new_for_path (Path.build_filename (path, "tinkergame"));
            try {
                FileInfo applied;
                yield executable.set_attributes_async (executable_mode (), FileQueryInfoFlags.NOFOLLOW_SYMLINKS,
                    Priority.DEFAULT, job.get_cancellable (), out applied);
            } catch (Error e) {
                job.error_message = e.message;
                return ReturnCode.FILESYSTEM_ERROR;
            }
            if (!yield write_registration (path))
                return ReturnCode.FILESYSTEM_ERROR;
            return ReturnCode.RUNNER_INSTALLED;
        }

        private FileInfo executable_mode () {
            var info = new FileInfo ();
            info.set_attribute_uint32 (FileAttribute.UNIX_MODE, 0755);
            return info;
        }

        protected virtual async bool write_registration (string path) {
            return Utils.Filesystem.modify_file (Path.build_filename (path, "compatibilitytool.vdf"),
                "\"compatibilitytools\" { \"compat_tools\" { \"Proton-tg\" { \"install_path\" \".\" \"display_name\" \"TinkerGame\" \"from_oslist\" \"windows\" \"to_oslist\" \"linux\" } } }\n") &&
                Utils.Filesystem.modify_file (Path.build_filename (path, "toolmanifest.vdf"),
                "\"manifest\" { \"commandline\" \"/tinkergame run\" \"commandline_waitforexitandrun\" \"/tinkergame waitforexitandrun\" }\n");
        }

        internal static async bool validate_runtime_async (string path, bool registered = false) {
            SourceFunc callback = validate_runtime_async.callback;
            var valid = false;
            new Thread<void> ("validate-tinkergame", () => {
                valid = validate_runtime (path) && (!registered || valid_registration (path));
                Idle.add ((owned) callback);
            });
            yield;
            return valid;
        }

        private static bool valid_registration (string path) {
            var tool = Utils.VDF.CompatibilityToolLoader.try_from_paths (path, path);
            if (tool == null || tool.internal_title != "Proton-tg")
                return false;
            var manifest_path = Path.build_filename (path, "toolmanifest.vdf");
            if (FileUtils.test (manifest_path, FileTest.IS_SYMLINK) ||
                !FileUtils.test (manifest_path, FileTest.IS_REGULAR))
                return false;
            var document = Utils.VDF.VdfParser.parse_document (Utils.Filesystem.get_file_content (manifest_path));
            if (document == null)
                return false;
            var manifest = document.root.get_child ("manifest");
            return manifest != null && manifest.get_child ("commandline")?.value == "/tinkergame run" &&
                manifest.get_child ("commandline_waitforexitandrun")?.value == "/tinkergame waitforexitandrun";
        }

        private static bool validate_runtime (string path) {
            if (!is_regular_file (path, "tinkergame") || !is_regular_file (path, "data/options.def"))
                return false;
            var modules = sourced_modules (Utils.Filesystem.get_file_content (Path.build_filename (path, "tinkergame")));
            if (modules == null || modules.is_empty)
                return false;
            if (!modules.contains ("lib/core/paths.sh"))
                modules.add ("lib/core/paths.sh");
            foreach (var relative in modules)
                if (!is_regular_file (path, relative))
                    return false;
            string[] directories = { "collections", "data", "eval", "guicfgs", "lang", "misc" };
            foreach (var directory in directories) {
                var entry = Path.build_filename (path, directory);
                if (FileUtils.test (entry, FileTest.IS_SYMLINK) || !FileUtils.test (entry, FileTest.IS_DIR))
                    return false;
            }
            return true;
        }

        private static bool is_regular_file (string root, string relative) {
            var current = root;
            foreach (var component in relative.split ("/")) {
                current = Path.build_filename (current, component);
                if (FileUtils.test (current, FileTest.IS_SYMLINK))
                    return false;
            }
            return FileUtils.test (current, FileTest.IS_REGULAR);
        }

        // Modules sourced as `source "$TG_LIBDIR/<module>"`, relative to the
        // runtime. Allow a trailing shell comment after the quoted path.
        public static Gee.List<string>? sourced_modules (string entry) {
            const string PREFIX = "source \"$TG_LIBDIR/";
            var modules = new Gee.ArrayList<string> ();
            foreach (var raw in entry.split ("\n")) {
                var line = raw.strip ();
                if (!line.has_prefix (PREFIX))
                    continue;
                var closing_quote = line.index_of_char ('"', PREFIX.length);
                if (closing_quote < 0)
                    return null;
                var suffix = line.substring (closing_quote + 1);
                if (suffix != "" && ((suffix[0] != ' ' && suffix[0] != '\t') || !suffix.strip ().has_prefix ("#")))
                    return null;
                var module = line.substring (PREFIX.length, closing_quote - PREFIX.length);
                if (module == "" || module.has_prefix ("/") || module.has_suffix ("\\") || ".." in module.split ("/"))
                    return null;
                modules.add ("lib/" + module);
            }
            return modules;
        }

        protected override bool persist_runner_install_metadata (InstallJob job, string path) {
            var metadata = new Utils.Metadata ();
            metadata.provider_id = job.tool.provider_id;
            metadata.tool_id = job.tool.id;
            metadata.launcher_id = job.tool.group.launcher.tool_target_id;
            metadata.runner_title = job.tool.title;
            metadata.tag = job.release.source_tag;
            metadata.release_id = job.release.upstream_release_id;
            return metadata.save (path);
        }

        public override void refresh_state (InstallJob job) {
            job.step = InstallJob.Step.NOTHING;
            job.state = !is_owned (job) ? InstallJob.State.NOT_INSTALLED
                : Utils.Metadata.load (job.install_location).release_id == job.release.upstream_release_id &&
                    FileUtils.test (Path.build_filename (job.install_location, "tinkergame"), FileTest.IS_EXECUTABLE)
                ? InstallJob.State.UP_TO_DATE : InstallJob.State.UPDATE_AVAILABLE;
        }

        private async Models.ReleaseLookupResult lookup_latest (InstallJob job) {
            if (job.tool.release_catalog == null)
                return Models.ReleaseLookupResult.failure (ReturnCode.INVALID_CONFIGURATION);
            return yield job.tool.release_catalog.fetch_latest_for_update (
                new Models.ReleaseCatalog.LatestLookupRequest (
                    job.release_lookup_cancellable ?? job.get_cancellable (), job.release_lookup_batch));
        }

        internal async ReturnCode check_available_update (InstallJob job, bool include_repairs) {
            var platform_error = get_platform_error (job.tool.group.launcher);
            if (platform_error != null) {
                if (!include_repairs)
                    return ReturnCode.NOTHING_TO_UPDATE;
                job.error_message = platform_error;
                return ReturnCode.UNSUPPORTED_OPERATION;
            }
            if (!include_repairs && !is_owned (job))
                return ReturnCode.NOTHING_TO_UPDATE;
            job.step = InstallJob.Step.CHECKING_RELEASE;
            var lookup = yield lookup_latest (job);
            if (job.canceled)
                return ReturnCode.EXTRACTION_FAILED;
            if (!lookup.succeeded)
                return lookup.code;
            if (!lookup.has_release)
                return ReturnCode.NOTHING_TO_UPDATE;
            job.set_release_for_update (lookup.require_release ());
            refresh_state (job);
            if (job.state == InstallJob.State.NOT_INSTALLED)
                return ReturnCode.RUNNER_NOT_INSTALLED;
            if (!include_repairs) {
                var metadata = Utils.Metadata.load (job.install_location);
                return metadata.release_id == job.release.upstream_release_id
                    ? ReturnCode.NOTHING_TO_UPDATE : ReturnCode.UPDATE_AVAILABLE;
            }
            if (job.state == InstallJob.State.UP_TO_DATE) {
                var healthy = yield validate_runtime_async (job.install_location, true);
                refresh_state (job);
                if (job.state == InstallJob.State.NOT_INSTALLED)
                    return ReturnCode.RUNNER_NOT_INSTALLED;
                if (job.state == InstallJob.State.UP_TO_DATE && healthy)
                    return ReturnCode.NOTHING_TO_UPDATE;
            }
            return ReturnCode.UPDATE_AVAILABLE;
        }

        public override async ReturnCode update (InstallJob job, InstallationOperationCoordinator coordinator) {
            var comparison = yield check_available_update (job, true);
            if (comparison != ReturnCode.UPDATE_AVAILABLE)
                return comparison;
            job.state = InstallJob.State.BUSY_UPDATING;
            var result = yield coordinator.install_for_update (job);
            job.finish_operation ();
            if (result != ReturnCode.RUNNER_INSTALLED)
                return result;
            coordinator.record_completed_update (job);
            return ReturnCode.RUNNER_UPDATED;
        }

        public override async ReturnCode remove (InstallJob job) {
            if (!is_owned (job))
                return ReturnCode.INVALID_CONFIGURATION;
            // Configuration and downloaded tools belong to the user, outside
            // this directory, and are always retained.
            var guard = yield InstallationService.instance.check_final_process_state (
                job, CompatibilityProcessOperationKind.REMOVAL, true);
            if (guard != ReturnCode.RUNNER_INSTALLED)
                return guard;
            if (!is_owned (job))
                return ReturnCode.INVALID_CONFIGURATION;
            job.step = InstallJob.Step.REMOVING;
            return (yield Utils.Filesystem.delete_directory (job.install_location))
                ? ReturnCode.RUNNER_REMOVED : ReturnCode.FILESYSTEM_ERROR;
        }
    }
}
