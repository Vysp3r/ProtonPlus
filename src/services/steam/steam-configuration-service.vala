namespace ProtonPlus.Services {
    using ProtonPlus.Models;

    public enum SteamConfigurationMutationResult { FAILED, UNCHANGED, CHANGED, STAGED, PERSISTENCE_FAILED, CONFLICT }
    public class SteamConfigurationMutation : Object {
        public SteamConfigurationMutationResult result { get; private set; }
        public string? error { get; private set; }
        public SteamConfigurationMutation (SteamConfigurationMutationResult result, string? error = null) {
            this.result = result; this.error = error;
        }
        public bool accepted { get { return result == SteamConfigurationMutationResult.UNCHANGED || result == SteamConfigurationMutationResult.CHANGED || result == SteamConfigurationMutationResult.STAGED; } }
    }

    /* The orchestrator depends on this small interface rather than concrete
     * VDF code, which keeps shutdown/relaunch tests host-free. */
    public interface SteamConfigurationReconciler : Object {
        public abstract SteamConfigurationMutation reconcile_target (SteamRestartTarget target);
        public abstract bool verify_target_after_session (SteamRestartTarget target);
    }

    /* Keep the environment-dependent ProtonPlus shortcut construction at the
     * edge of the configuration service.  Production still uses Shortcuts,
     * while lifecycle tests can exercise the service without a bundled icon,
     * installed executable, or desktop session. */
    public interface SteamShortcutMutator : Object {
        public abstract bool install (Utils.VDF.Shortcuts shortcuts);
        public abstract bool remove (Utils.VDF.Shortcuts shortcuts);
    }

    private class DefaultSteamShortcutMutator : Object, SteamShortcutMutator {
        public bool install (Utils.VDF.Shortcuts shortcuts) {
            return shortcuts.install_for_current_environment ();
        }
        public bool remove (Utils.VDF.Shortcuts shortcuts) {
            return shortcuts.uninstall ();
        }
    }

    public class SteamConfigurationService : Object, SteamConfigurationReconciler {
        private const string ABSENT = "\x1eprotonplus-absent";
        private SteamSessionService sessions;
        private SteamRestartManager manager;
        private SteamShortcutMutator shortcut_mutator;
        private static SteamConfigurationService? configured = null;

        public SteamConfigurationService (SteamSessionService sessions, SteamRestartManager manager,
            SteamShortcutMutator? shortcut_mutator = null) {
            this.sessions = sessions;
            this.manager = manager;
            this.shortcut_mutator = shortcut_mutator ?? new DefaultSteamShortcutMutator ();
        }
        public static SteamConfigurationService? instance { get { return configured; } }
        public static void configure (SteamConfigurationService service) { configured = service; }
        public static void reset_configuration () { configured = null; }

        public SteamConfigurationMutation change_default_compatibility_tool (Launchers.Steam steam, string value) {
            var tool = steam.find_compatibility_tool (value);
            if (tool != null && tool.macos_only)
                return new SteamConfigurationMutation (
                    SteamConfigurationMutationResult.FAILED, "This compatibility tool is only for macOS games."
                );
            return change_compatibility_mapping (steam, 0, value, SteamChangeKind.DEFAULT_COMPATIBILITY_TOOL_CHANGED);
        }
        public SteamConfigurationMutation change_game_compatibility_tool (Games.Steam game, string value) {
            return change_compatibility_mapping ((Launchers.Steam) game.launcher, game.appid, value,
                SteamChangeKind.GAME_COMPATIBILITY_TOOL_CHANGED);
        }
        public SteamConfigurationMutation change_game_launch_options (Games.Steam game, string value, string localconfig_path) {
            if (SteamOptiScaler.runner_integration_conflicts (game, value))
                return new SteamConfigurationMutation (SteamConfigurationMutationResult.CONFLICT,
                    _("Remove the standalone installation from the game's actions menu before enabling Proton's OptiScaler integration."));
            var launcher = (Launchers.Steam) game.launcher;
            var target = launcher.get_steam_restart_target ();
            if (target == null) return new SteamConfigurationMutation (SteamConfigurationMutationResult.FAILED, "No Steam target.");
            if (game.is_non_steam) {
                if (launcher.profile == null) return new SteamConfigurationMutation (SteamConfigurationMutationResult.FAILED, "No Steam profile.");
                var path = resolve_shortcuts_path (target, launcher.profile);
                if (path == null || !FileUtils.test (path, FileTest.IS_REGULAR)) return new SteamConfigurationMutation (SteamConfigurationMutationResult.FAILED, "shortcuts.vdf is missing.");
                try {
                    var shortcuts = Utils.VDF.Shortcuts.load (path);
                    var current = shortcuts.get_launch_options (game.appid);
                    if (current == null) return new SteamConfigurationMutation (SteamConfigurationMutationResult.FAILED, "Shortcut was not found.");
                    return submit (target, SteamChangeKind.NON_STEAM_GAME_LAUNCH_OPTIONS_CHANGED,
                        "%s#shortcut/%u/LaunchOptions".printf (path, game.appid),
                        new SteamConfigurationIntent (SteamConfigurationFile.SHORTCUTS, SteamConfigurationOperation.SHORTCUT_LAUNCH_OPTIONS,
                            path, game.appid.to_string (), current,
                            value.replace ("\"", "\\\"")), "");
                } catch (Error e) { return new SteamConfigurationMutation (SteamConfigurationMutationResult.FAILED, "shortcuts.vdf could not be parsed."); }
            }
            var localconfig = target.resolve_configuration_path (localconfig_path, SteamConfigurationFile.LOCALCONFIG);
            if (localconfig == null || !FileUtils.test (localconfig, FileTest.IS_REGULAR))
                return new SteamConfigurationMutation (SteamConfigurationMutationResult.FAILED, "localconfig.vdf is missing.");
            var content = Utils.Filesystem.get_file_content (localconfig);
            var current = launch_value (content, game.appid);
            if (current == null) return new SteamConfigurationMutation (SteamConfigurationMutationResult.FAILED, "Malformed localconfig.vdf.");
            return submit (target, SteamChangeKind.STEAM_GAME_LAUNCH_OPTIONS_CHANGED,
                "%s#%u/LaunchOptions".printf (localconfig, game.appid),
                new SteamConfigurationIntent (SteamConfigurationFile.LOCALCONFIG, SteamConfigurationOperation.LAUNCH_OPTIONS,
                    localconfig, game.appid.to_string (), current == ABSENT ? "" : (!) current,
                    value, current != ABSENT, value != ""), content);
        }

        // Game files and launch options are committed as one recoverable operation.
        // A pending Steam edit would outlive that operation, so require a stopped
        // session and an unchanged source at the final write boundary.
        public string stopped_game_launch_options (SteamRestartTarget target, string localconfig_path,
            uint appid, string? expected = null, string? replacement = null) throws Error {
            string value = "";
            manager.with_configuration_lock (() => {
                value = stopped_game_launch_options_locked (target, localconfig_path, appid, expected, replacement);
            });
            return value;
        }

        private string stopped_game_launch_options_locked (SteamRestartTarget target, string localconfig_path,
            uint appid, string? expected, string? replacement) throws Error {
            require_confirmed_stop (target);

            var path = target.resolve_configuration_path (localconfig_path, SteamConfigurationFile.LOCALCONFIG);
            if (path == null)
                throw new IOError.NOT_FOUND (_("The Steam profile configuration is unavailable."));
            var key = "%s#%u/LaunchOptions".printf (path, appid);
            if (manager.get_pending_configuration_intent (target, key) != null)
                throw new IOError.BUSY (_("Apply the pending Steam launch-options change before managing OptiScaler."));

            Posix.Stat info;
            if (Posix.lstat (path, out info) != 0 || !Posix.S_ISREG (info.st_mode))
                throw new IOError.NOT_FOUND (_("The Steam profile configuration is unavailable."));
            var file = File.new_for_path (path);
            uint8[] bytes;
            string? etag;
            file.load_contents (null, out bytes, out etag);
            var content = (string) bytes;
            if (content.length != bytes.length)
                throw new IOError.INVALID_DATA (_("The Steam profile configuration could not be read."));
            var current = launch_value (content, appid);
            if (current == null)
                throw new IOError.INVALID_DATA (_("The Steam profile configuration could not be read."));
            var value = current == ABSENT ? "" : (!) current;
            if (expected != null && value != expected)
                throw new IOError.BUSY (_("The game's Steam launch options changed. Review them and try again."));
            if (replacement != null && replacement != value) {
                var modified = mutate_launch (content, appid, (!) replacement, replacement != "");
                if (modified == null || etag == null)
                    throw new IOError.FAILED (_("The Steam launch options could not be saved."));
                require_confirmed_stop (target);
                file.replace_contents ((!) modified.data, etag, false, FileCreateFlags.NONE, null);
            }
            return value;
        }

        public string stopped_shortcut_launch_options (SteamRestartTarget target, string userdata_path, uint appid,
            string executable, string start_directory, string? expected = null, string? replacement = null) throws Error {
            string value = "";
            manager.with_configuration_lock (() => {
                require_confirmed_stop (target);
                var raw_path = Path.build_filename (userdata_path, "config", "shortcuts.vdf");
                var path = target.resolve_configuration_path (raw_path, SteamConfigurationFile.SHORTCUTS);
                if (path == null)
                    throw new IOError.NOT_FOUND (_("The Steam shortcut configuration is unavailable."));
                var key = "%s#shortcut/%u/LaunchOptions".printf (path, appid);
                if (manager.get_pending_configuration_intent (target, key) != null)
                    throw new IOError.BUSY (_("Apply the pending Steam launch-options change before managing OptiScaler."));
                var file = File.new_for_path (path);
                var etag = shortcut_etag (file);
                var shortcuts = Utils.VDF.Shortcuts.load (path);
                var shortcut = shortcuts.get_shortcut_by_appid (appid);
                var current = shortcuts.get_launch_options (appid);
                if (current == null || (shortcut.Exe ?? "") != executable || (shortcut.StartDir ?? "") != start_directory ||
                    etag != shortcut_etag (file))
                    throw new IOError.WRONG_ETAG (_("The Steam shortcut changed. Reload the Games list and try again."));
                value = current.replace ("\\\"", "\"");
                if (expected != null && expected != value)
                    throw new IOError.WRONG_ETAG (_("The game's Steam launch options changed. Review them and try again."));
                if (replacement != null && replacement != value) {
                    if (!shortcuts.set_launch_options (appid, replacement.replace ("\"", "\\\"")))
                        throw new IOError.FAILED (_("The Steam launch options could not be saved."));
                    require_confirmed_stop (target);
                    shortcuts.save (etag);
                }
            });
            return value;
        }

        private void require_confirmed_stop (SteamRestartTarget target) throws Error {
            var snapshot = sessions.inspect (target);
            if (snapshot.state != SteamSessionState.STOPPED || snapshot.state_confidence != SteamEvidenceLevel.CONFIRMED)
                throw new IOError.BUSY (_("Exit Steam completely and try again."));
        }

        private static string shortcut_etag (File file) throws Error {
            var info = file.query_info ("standard::type,etag::value", FileQueryInfoFlags.NOFOLLOW_SYMLINKS);
            var etag = info.get_etag ();
            if (info.get_file_type () != FileType.REGULAR || etag == null)
                throw new IOError.INVALID_DATA (_("The Steam shortcut configuration is unavailable."));
            return etag;
        }

        public bool protonplus_shortcut_is_effectively_installed (SteamProfile profile) {
            var target = profile.launcher.get_steam_restart_target ();
            if (target != null) {
                var path = resolve_shortcuts_path (target, profile);
                if (path != null) {
                    var intent = manager.get_pending_configuration_intent (target, "%s#ProtonPlus".printf (path));
                    if (intent != null)
                        return intent.desired_present;
                }
            }
            return profile.shortcuts != null && ((!) profile.shortcuts).get_installed_status ();
        }

        private string? resolve_shortcuts_path (SteamRestartTarget target, SteamProfile profile) {
            return target.resolve_configuration_path (
                Path.build_filename (profile.userdata_path, "config", "shortcuts.vdf"), SteamConfigurationFile.SHORTCUTS);
        }

        /* Loading Steam data must never write Steam-owned files.  These
         * overlays make persisted, accepted intent visible after ProtonPlus
         * restarts while leaving the on-disk baseline untouched. */
        public void overlay_launcher_effective_state (Launchers.Steam launcher) {
            var target = launcher.get_steam_restart_target ();
            if (target == null || launcher.compatibility_tool_hashtable == null) return;
            foreach (var record in manager.get_pending_changes_for_target (target)) {
                var intent = record.receipt.configuration_intent;
                if (intent == null || ((!) intent).operation != SteamConfigurationOperation.COMPATIBILITY_MAPPING) continue;
                uint appid;
                if (!uint.try_parse (((!) intent).field_id, out appid)) continue;
                var value = ((!) intent).desired_present ? ((!) intent).desired : (appid == 0 ? "proton_experimental" : "Default");
                if (appid == 0) {
                    launcher.compatibility_tool_hashtable.set (appid, value);
                    launcher.default_compatibility_tool = value;
                } else {
                    launcher.update_game_compatibility_tool_mapping (appid, value);
                }
                foreach (var game in (List<Games.Steam>) launcher.games) {
                    if (game.appid == appid) game.apply_effective_compatibility_tool (value);
                }
            }
        }

        public void overlay_profile_effective_state (SteamProfile profile) {
            var target = profile.launcher.get_steam_restart_target ();
            if (target == null || profile.launch_options_hashtable == null) return;
            var localconfig = target.resolve_configuration_path (profile.localconfig_path, SteamConfigurationFile.LOCALCONFIG);
            var shortcuts = resolve_shortcuts_path (target, profile);
            foreach (var record in manager.get_pending_changes_for_target (target)) {
                var intent = record.receipt.configuration_intent;
                if (intent == null) continue;
                uint appid;
                if (!uint.try_parse (((!) intent).field_id, out appid)) continue;
                var value = ((!) intent).desired_present ? ((!) intent).desired : "";
                if (((!) intent).path == localconfig
                    && ((!) intent).operation == SteamConfigurationOperation.LAUNCH_OPTIONS) {
                    profile.launch_options_hashtable.set (appid, value);
                    foreach (var game in (List<Games.Steam>) profile.launcher.games) {
                        if (game.appid == appid) game.launch_options = value;
                    }
                } else if (((!) intent).path == shortcuts
                    && ((!) intent).operation == SteamConfigurationOperation.SHORTCUT_LAUNCH_OPTIONS
                    && profile.non_steam_games != null) {
                    /* Binary VDF stores escaped quotes; the game model owns
                     * the user-facing, unescaped command spelling. */
                    var displayed = value.replace ("\\\"", "\"");
                    foreach (var game in profile.non_steam_games) {
                        if (game.appid == appid) game.launch_options = displayed;
                    }
                }
            }
        }

        public async SteamConfigurationMutation install_protonplus_shortcut (SteamProfile profile) {
            return change_protonplus_shortcut (profile, true);
        }

        public async SteamConfigurationMutation remove_protonplus_shortcut (SteamProfile profile) {
            return change_protonplus_shortcut (profile, false);
        }

        private SteamConfigurationMutation change_protonplus_shortcut (SteamProfile profile, bool desired_present) {
            var target = profile.launcher.get_steam_restart_target ();
            if (target == null) return new SteamConfigurationMutation (SteamConfigurationMutationResult.FAILED, "No Steam target.");
            var path = resolve_shortcuts_path (target, profile);
            if (path == null)
                return new SteamConfigurationMutation (SteamConfigurationMutationResult.FAILED, "Unable to change ProtonPlus shortcut.");
            Utils.VDF.Shortcuts shortcuts;
            try {
                shortcuts = load_shortcuts_or_empty (path);
            } catch (Error e) {
                return new SteamConfigurationMutation (SteamConfigurationMutationResult.FAILED, "Unable to change ProtonPlus shortcut.");
            }
            profile.shortcuts = shortcuts;
            var installed = shortcuts.get_installed_status ();

            /* Shortcut presence is a single replayable operation.  During
             * reconciliation it creates a missing file only when creation is
             * still desired; reverting before that point cannot leave an
             * orphan file-creation receipt or create an empty VDF. */
            var intent = new SteamConfigurationIntent (SteamConfigurationFile.SHORTCUTS,
                SteamConfigurationOperation.SHORTCUT_PRESENCE, path, "ProtonPlus",
                installed ? "present" : "", desired_present ? "present" : "",
                installed, desired_present);
            return submit (target, desired_present ? SteamChangeKind.PROTONPLUS_SHORTCUT_CREATED
                : SteamChangeKind.PROTONPLUS_SHORTCUT_REMOVED, "%s#ProtonPlus".printf (path), intent, "", shortcuts);
        }

        private SteamConfigurationMutation change_compatibility_mapping (Launchers.Steam steam, uint appid, string value, SteamChangeKind kind) {
            if (!steam.external_compatibility_tool_remains_available (value))
                return new SteamConfigurationMutation (
                    SteamConfigurationMutationResult.FAILED,
                    "The externally managed compatibility tool is no longer available."
                );
            var tool_root = steam.get_managed_compatibility_tools_root ();
            if (!FileUtils.test (tool_root, FileTest.IS_DIR))
                return submit_compatibility_mapping (steam, appid, value, kind);
            var fd = InstallationService.lock_steam_tool_root (tool_root, false);
            if (fd < 0)
                return new SteamConfigurationMutation (SteamConfigurationMutationResult.CONFLICT,
                    _ ("A Steam compatibility key repair is in progress."));
            try {
                return submit_compatibility_mapping (steam, appid, value, kind);
            } finally {
                Posix.close (fd);
            }
        }

        private SteamConfigurationMutation submit_compatibility_mapping (Launchers.Steam steam, uint appid, string value,
            SteamChangeKind kind) {
            var target = steam.get_steam_restart_target ();
            if (target == null) return new SteamConfigurationMutation (SteamConfigurationMutationResult.FAILED, "No Steam target.");
            var path = target.resolve_configuration_path (
                Path.build_filename (steam.directory, "config", "config.vdf"), SteamConfigurationFile.CONFIG);
            if (path == null || !FileUtils.test (path, FileTest.IS_REGULAR))
                return new SteamConfigurationMutation (SteamConfigurationMutationResult.FAILED, "config.vdf is missing.");
            var content = Utils.Filesystem.get_file_content (path);
            var current = compatibility_value (content, appid);
            if (current == null) return new SteamConfigurationMutation (SteamConfigurationMutationResult.FAILED, "Malformed config.vdf.");
            var desired_absent = appid != 0 && value == "Default";
            var desired = desired_absent ? "" : value;
            return submit (target, kind, "%s#CompatToolMapping/%u".printf (path, appid),
                new SteamConfigurationIntent (SteamConfigurationFile.CONFIG, SteamConfigurationOperation.COMPATIBILITY_MAPPING,
                    path, appid.to_string (), current == ABSENT ? "" : (!) current, desired,
                    current != ABSENT, !desired_absent), content);
        }

        private SteamConfigurationMutation submit (SteamRestartTarget target, SteamChangeKind kind, string key,
            SteamConfigurationIntent intent, string content, Utils.VDF.Shortcuts? shortcuts = null) {
            var existing = manager.get_pending_configuration_intent (target, key);
            var already_matches = intent.matches_baseline (intent.desired, intent.desired_present);
            if (existing == null && already_matches)
                return new SteamConfigurationMutation (SteamConfigurationMutationResult.UNCHANGED);
            var snapshot = sessions.inspect (target);
            if (snapshot.state == SteamSessionState.STOPPED && snapshot.state_confidence == SteamEvidenceLevel.CONFIRMED) {
                if (!already_matches && !apply_intent (intent, content, shortcuts))
                    return new SteamConfigurationMutation (SteamConfigurationMutationResult.FAILED);
                // A successful explicit edit supersedes this resource's older
                // request, even when that request could not be reconciled.
                if (!manager.clear_applied_configuration (target, key))
                    return new SteamConfigurationMutation (SteamConfigurationMutationResult.PERSISTENCE_FAILED, manager.last_persistence_error);
                return new SteamConfigurationMutation (SteamConfigurationMutationResult.CHANGED);
            }
            if (existing != null && same_desired ((!) existing, intent))
                return new SteamConfigurationMutation (SteamConfigurationMutationResult.UNCHANGED);
            var receipt = new SteamChangeReceipt (target, kind, SteamRestartRequirement.CONSERVATIVE, key, intent.field_id, null, null, intent);
            var recorded = manager.record_configuration (receipt, snapshot);
            if (recorded == SteamRestartRecordResult.PERSISTENCE_FAILED)
                return new SteamConfigurationMutation (SteamConfigurationMutationResult.PERSISTENCE_FAILED, manager.last_persistence_error);
            if (recorded == SteamRestartRecordResult.REQUIREMENT_CLEARED)
                return new SteamConfigurationMutation (SteamConfigurationMutationResult.UNCHANGED);
            return new SteamConfigurationMutation (SteamConfigurationMutationResult.STAGED);
        }

        public SteamConfigurationMutation reconcile_target (SteamRestartTarget target) {
            var snapshot = sessions.inspect (target);
            if (snapshot.state != SteamSessionState.STOPPED
                || snapshot.state_confidence != SteamEvidenceLevel.CONFIRMED)
                return new SteamConfigurationMutation (SteamConfigurationMutationResult.STAGED,
                    "Steam has not been confirmed stopped.");
            var aggregate = SteamConfigurationMutationResult.UNCHANGED;
            var records = manager.get_pending_changes_for_target (target);
            /* A prerequisite is always processed before a shortcut mutation;
             * Hash-map iteration order is not a persistence contract. */
            foreach (var record in records) {
                var intent = record.receipt.configuration_intent;
                if (intent == null || ((!) intent).operation != SteamConfigurationOperation.SHORTCUTS_FILE_PRESENT) continue;
                if (!ensure_shortcuts_file (intent.path))
                    return configuration_failure ((!) intent, SteamConfigurationMutationResult.FAILED, _ ("Unable to create shortcuts.vdf."));
                aggregate = SteamConfigurationMutationResult.CHANGED;
            }
            foreach (var record in records) {
                var intent = record.receipt.configuration_intent;
                if (intent == null) continue;
                if (((!) intent).operation == SteamConfigurationOperation.SHORTCUTS_FILE_PRESENT) continue;
                if (intent.operation != SteamConfigurationOperation.SHORTCUT_PRESENCE &&
                    !FileUtils.test (intent.path, FileTest.IS_REGULAR))
                    return configuration_failure ((!) intent, SteamConfigurationMutationResult.FAILED, _ ("Configuration file is missing."));
                var content = intent.file == SteamConfigurationFile.SHORTCUTS
                    ? "" : Utils.Filesystem.get_file_content (intent.path);
                var current = value_for_intent ((!) intent, content);
                if (current == null)
                    return configuration_failure ((!) intent, SteamConfigurationMutationResult.FAILED, _ ("Configuration file could not be parsed."));
                if (matches_desired ((!) intent, current)) continue;
                if (!matches_baseline ((!) intent, current))
                    return configuration_failure ((!) intent, SteamConfigurationMutationResult.CONFLICT, _ ("The targeted Steam setting changed externally."));
                if (!apply_intent ((!) intent, content))
                    return configuration_failure ((!) intent, SteamConfigurationMutationResult.FAILED, _ ("Unable to apply a pending Steam setting."));
                aggregate = SteamConfigurationMutationResult.CHANGED;
            }
            return new SteamConfigurationMutation (aggregate);
        }

        private SteamConfigurationMutation configuration_failure (SteamConfigurationIntent intent,
            SteamConfigurationMutationResult result, string reason) {
            // Identify the affected resource without exposing launch-option values.
            return new SteamConfigurationMutation (result, "%s\n%s\n%s: %s".printf (
                reason, intent.path, SteamConfigurationIntent.operation_to_identifier (intent.operation), intent.field_id));
        }

        public bool verify_target_after_session (SteamRestartTarget target) {
            var verified = new Gee.ArrayList<SteamRestartPendingRecord> ();
            foreach (var record in manager.get_pending_changes_for_target (target)) {
                var intent = record.receipt.configuration_intent;
                if (intent == null) continue;
                if (intent.operation != SteamConfigurationOperation.SHORTCUT_PRESENCE &&
                    !FileUtils.test (intent.path, FileTest.IS_REGULAR))
                    return false;
                var content = ((!) intent).file == SteamConfigurationFile.SHORTCUTS
                    ? "" : Utils.Filesystem.get_file_content (((!) intent).path);
                var current = value_for_intent ((!) intent, content);
                if (!matches_desired ((!) intent, current))
                    return false;
                verified.add (record);
            }
            return manager.clear_verified_configurations (verified);
        }

        private string? value_for_intent (SteamConfigurationIntent intent, string content) {
            switch (intent.operation) {
            case SteamConfigurationOperation.COMPATIBILITY_MAPPING:
                uint appid; if (!uint.try_parse (intent.field_id, out appid)) return null;
                return compatibility_value (content, appid);
            case SteamConfigurationOperation.LAUNCH_OPTIONS:
                uint appid; if (!uint.try_parse (intent.field_id, out appid)) return null;
                return launch_value (content, appid);
            case SteamConfigurationOperation.SHORTCUT_LAUNCH_OPTIONS:
                uint shortcut_id; if (!uint.try_parse (intent.field_id, out shortcut_id)) return null;
                try { return Utils.VDF.Shortcuts.load (intent.path).get_launch_options (shortcut_id); } catch (Error e) { return null; }
            case SteamConfigurationOperation.SHORTCUTS_FILE_PRESENT:
                return FileUtils.test (intent.path, FileTest.IS_REGULAR) ? "present" : ABSENT;
            case SteamConfigurationOperation.SHORTCUT_PRESENCE:
                try { return load_shortcuts_or_empty (intent.path).get_installed_status () ? "present" : ABSENT; }
                catch (Error e) { return null; }
            default: return null;
            }
        }
        private bool apply_intent (SteamConfigurationIntent intent, string content, Utils.VDF.Shortcuts? existing_shortcuts = null) {
            string? modified = null;
            switch (intent.operation) {
            case SteamConfigurationOperation.COMPATIBILITY_MAPPING:
                uint appid; if (!uint.try_parse (intent.field_id, out appid)) return false;
                modified = mutate_compatibility (content, appid, intent.desired, intent.desired_present); break;
            case SteamConfigurationOperation.LAUNCH_OPTIONS:
                uint appid; if (!uint.try_parse (intent.field_id, out appid)) return false;
                modified = mutate_launch (content, appid, intent.desired, intent.desired_present); break;
            case SteamConfigurationOperation.SHORTCUT_LAUNCH_OPTIONS:
                uint shortcut_id; if (!uint.try_parse (intent.field_id, out shortcut_id)) return false;
                try {
                    if (!intent.desired_present) return false;
                    var shortcuts = Utils.VDF.Shortcuts.load (intent.path);
                    if (!shortcuts.set_launch_options (shortcut_id, intent.desired)) return false;
                    shortcuts.save ();
                    return true;
                } catch (Error e) { return false; }
            case SteamConfigurationOperation.SHORTCUT_PRESENCE:
                try {
                    var shortcuts = existing_shortcuts ?? load_shortcuts_or_empty (intent.path);
                    if (intent.desired_present)
                        return shortcuts.get_installed_status () || shortcut_mutator.install (shortcuts);
                    return !shortcuts.get_installed_status () || shortcut_mutator.remove (shortcuts);
                } catch (Error e) { return false; }
            default: return false;
            }
            return modified != null && Utils.Filesystem.modify_file (intent.path, (!) modified);
        }

        private bool ensure_shortcuts_file (string path) {
            if (FileUtils.test (path, FileTest.IS_REGULAR)) return true;
            try { load_shortcuts_or_empty (path).save (); return true; } catch (Error e) { return false; }
        }

        private Utils.VDF.Shortcuts load_shortcuts_or_empty (string path) throws Error {
            if (!FileUtils.test (path, FileTest.EXISTS | FileTest.IS_SYMLINK))
                return Utils.VDF.Shortcuts.empty (path);
            if (!FileUtils.test (path, FileTest.IS_REGULAR))
                throw new IOError.INVALID_DATA ("shortcuts.vdf is not a regular file.");
            return Utils.VDF.Shortcuts.load (path);
        }

        internal static HashTable<uint, string> read_repair_mappings (string content) throws Error {
            var doc = Utils.VDF.VdfParser.parse_document (content);
            if (doc == null)
                throw new IOError.INVALID_DATA (_ ("Steam compatibility mappings could not be read."));
            var steam = doc.root;
            foreach (var component in new string[] { "InstallConfigStore", "Software", "Valve", "Steam" }) {
                var child = unique_mapping_section (steam, component);
                if (child == null)
                    throw new IOError.INVALID_DATA (_ ("Steam compatibility mappings could not be read."));
                steam = child;
            }
            var mapping = unique_mapping_section (steam, "CompatToolMapping");

            var result = new HashTable<uint, string> (null, null);
            if (mapping == null)
                return result;
            var seen = new Gee.HashSet<string> ();
            foreach (var entry in mapping.children) {
                uint appid;
                if (!uint.try_parse (entry.key, out appid) || entry.key != appid.to_string ()
                    || !seen.add (entry.key) || entry.value != null)
                    throw new IOError.INVALID_DATA (_ ("Steam compatibility mappings contain an invalid or repeated AppID."));
                var has_name = false;
                foreach (var child in entry.children) {
                    if (child.key.ascii_down () != "name")
                        continue;
                    if (has_name || child.value == null)
                        throw new IOError.INVALID_DATA (_ ("A Steam compatibility mapping has an ambiguous tool name."));
                    has_name = true;
                    result.set (appid, child.value);
                }
            }
            return result;
        }

        private static Utils.VDF.VdfEntry? unique_mapping_section (Utils.VDF.VdfEntry root, string key) throws Error {
            Utils.VDF.VdfEntry? result = null;
            foreach (var entry in root.children) {
                if (entry.key.ascii_casecmp (key) != 0)
                    continue;
                if (result != null || entry.value != null)
                    throw new IOError.INVALID_DATA (_ ("Steam configuration has an ambiguous %s section.").printf (key));
                result = entry;
            }
            return result;
        }

        internal string plan_repair_mapping (string content, uint appid, string? baseline, string replacement) throws Error {
            if (compatibility_value (content, appid) != (baseline ?? ABSENT))
                throw new IOError.BUSY (_ ("A Steam compatibility mapping changed since the preview."));
            var updated = mutate_compatibility (content, appid, replacement, true);
            if (updated == null)
                throw new IOError.INVALID_DATA (_ ("A Steam compatibility mapping could not be rewritten."));
            return updated;
        }

        internal void validate_repair_mappings (string current, string baseline, string replacement,
            Gee.Set<string> relevant_keys) throws Error {
            var actual = read_repair_mappings (current);
            var before = read_repair_mappings (baseline);
            var after = read_repair_mappings (replacement);
            var affected = new Gee.HashSet<uint> ();
            foreach (var map in new HashTable<uint, string>[] { actual, before, after }) {
                map.foreach ((appid, name) => {
                    if (relevant_keys.contains (name.ascii_down ()))
                        affected.add (appid);
                });
            }
            foreach (var appid in affected) {
                var value = actual.get (appid);
                if (value != before.get (appid) && value != after.get (appid))
                    throw new IOError.BUSY (_ ("The Steam mapping for AppID %u changed during the repair.").printf (appid));
            }
        }

        internal void apply_repair_mappings (SteamRestartTarget target, string path,
            string baseline, string replacement, Gee.Set<string> relevant_keys) throws Error {
            var current = Utils.Filesystem.read_regular_text (path);
            validate_repair_mappings (current, baseline, replacement, relevant_keys);
            var updated = current;
            var before = read_repair_mappings (baseline);
            var after = read_repair_mappings (replacement);
            var receipts = new Gee.ArrayList<SteamChangeReceipt> ();
            var iter = HashTableIter<uint, string> (after);
            uint appid;
            string name;
            while (iter.next (out appid, out name)) {
                var old = before.get (appid);
                if (old == name)
                    continue;
                if (compatibility_value (updated, appid) != name)
                    updated = plan_repair_mapping (updated, appid, old, name);
                var kind = appid == 0 ? SteamChangeKind.DEFAULT_COMPATIBILITY_TOOL_CHANGED
                    : SteamChangeKind.GAME_COMPATIBILITY_TOOL_CHANGED;
                var key = "%s#CompatToolMapping/%u".printf (path, appid);
                var intent = new SteamConfigurationIntent (SteamConfigurationFile.CONFIG,
                    SteamConfigurationOperation.COMPATIBILITY_MAPPING, path, appid.to_string (),
                    old ?? "", name, old != null, true);
                receipts.add (new SteamChangeReceipt (target, kind, SteamRestartRequirement.CONSERVATIVE,
                    key, intent.field_id, null, null, intent));
            }
            var snapshot = sessions.inspect (target);
            if (snapshot.state != SteamSessionState.STOPPED || snapshot.state_confidence != SteamEvidenceLevel.CONFIRMED)
                throw new IOError.BUSY (_ ("Exit Steam completely before applying or resuming this repair."));
            if (Utils.Filesystem.read_regular_text (path) != current)
                throw new IOError.BUSY (_ ("Steam config.vdf changed during the repair."));
            if (current != updated)
                Utils.Filesystem.replace_text_durably (path, updated);
            foreach (var receipt in receipts)
                manager.record_repair_configuration (receipt, snapshot);
        }

        private string? compatibility_value (string content, uint appid) {
            var doc = Utils.VDF.VdfParser.parse_document (content); if (doc == null) return null;
            var root = doc.root.get_child ("InstallConfigStore"); var software = root != null ? root.get_child ("Software") : null;
            var valve = software != null ? software.get_child ("Valve") : null; var steam = valve != null ? valve.get_child ("Steam") : null;
            var mapping = steam != null ? steam.get_child ("CompatToolMapping") : null; var entry = mapping != null ? mapping.get_child (appid.to_string ()) : null;
            if (steam == null || steam.value != null || (mapping != null && mapping.value != null)
                || (entry != null && entry.value != null))
                return null;
            var name = entry != null ? entry.get_child ("name") : null;
            return name != null ? name.value : ABSENT;
        }
        private string? launch_value (string content, uint appid) {
            var doc = Utils.VDF.VdfParser.parse_document (content); if (doc == null) return null;
            var root = doc.root.get_child ("UserLocalConfigStore"); var software = root != null ? root.get_child ("Software") : null;
            var valve = software != null ? software.get_child ("Valve") : null; var steam = valve != null ? valve.get_child ("Steam") : null;
            var apps = steam != null ? steam.get_child ("apps") : null; var app = apps != null ? apps.get_child (appid.to_string ()) : null;
            if (app == null || app.value != null) return null;
            var field = app.get_child ("LaunchOptions"); return field != null ? field.value : ABSENT;
        }
        private bool same_desired (SteamConfigurationIntent first, SteamConfigurationIntent second) {
            return first.desired_present == second.desired_present && first.desired == second.desired;
        }

        private bool matches_desired (SteamConfigurationIntent intent, string? value) {
            return value != null && (value == ABSENT
                ? !intent.desired_present : intent.desired_present && value == intent.desired);
        }

        private bool matches_baseline (SteamConfigurationIntent intent, string? value) {
            if (value == null) return false;
            var present = value != ABSENT;
            return intent.matches_baseline (present ? value : "", present);
        }

        private string? mutate_compatibility (string content, uint appid, string desired, bool desired_present) {
            var doc = Utils.VDF.VdfParser.parse_document (content); if (doc == null) return null;
            var root = doc.root.get_child ("InstallConfigStore"); var software = root != null ? root.get_child ("Software") : null;
            var valve = software != null ? software.get_child ("Valve") : null; var steam = valve != null ? valve.get_child ("Steam") : null;
            if (steam == null || steam.closing_brace_start == -1) return null;
            var mapping = steam.get_child ("CompatToolMapping");
            if (mapping == null && desired_present) {
                var i = doc.indentation_of_closing_brace (steam); var expanded = doc.insert_before_closing_brace (steam, "%s\"CompatToolMapping\"\n%s{\n%s}\n".printf (i + "\t", i + "\t", i + "\t"));
                doc = Utils.VDF.VdfParser.parse_document (expanded); if (doc == null) return null;
                root = doc.root.get_child ("InstallConfigStore"); software = root != null ? root.get_child ("Software") : null; valve = software != null ? software.get_child ("Valve") : null; steam = valve != null ? valve.get_child ("Steam") : null; mapping = steam != null ? steam.get_child ("CompatToolMapping") : null;
            }
            if (mapping == null) return content;
            if (mapping.closing_brace_start == -1) return null;
            var entry = mapping.get_child (appid.to_string ());
            if (!desired_present) return entry != null ? doc.remove_entry (entry) : content;
            if (entry != null) { var name = entry.get_child ("name"); return name != null && name.value != null ? doc.replace_value (name, desired) : null; }
            var i = doc.indentation_of_closing_brace (mapping); var e = i + "\t";
            return doc.insert_before_closing_brace (mapping, "%s\"%u\"\n%s{\n%s\t\"name\"\t\t%s\n%s\t\"config\"\t\t\"\"\n%s\t\"priority\"\t\t\"%s\"\n%s}\n".printf (e, appid, e, e, Utils.VDF.VdfDocument.quote (desired), e, e, appid == 0 ? "75" : "250", e));
        }
        private string? mutate_launch (string content, uint appid, string desired, bool desired_present) {
            var doc = Utils.VDF.VdfParser.parse_document (content); if (doc == null) return null;
            var root = doc.root.get_child ("UserLocalConfigStore"); var software = root != null ? root.get_child ("Software") : null;
            var valve = software != null ? software.get_child ("Valve") : null; var steam = valve != null ? valve.get_child ("Steam") : null; var apps = steam != null ? steam.get_child ("apps") : null; var app = apps != null ? apps.get_child (appid.to_string ()) : null;
            if (app == null || app.closing_brace_start == -1) return null; var field = app.get_child ("LaunchOptions");
            if (field != null && field.value == null) return null;
            if (!desired_present) return field != null ? doc.remove_entry (field) : content;
            if (field != null) return doc.replace_value (field, desired);
            var i = doc.indentation_of_closing_brace (app) + "\t"; return doc.insert_before_closing_brace (app, "%s\"LaunchOptions\"\t\t%s\n".printf (i, Utils.VDF.VdfDocument.quote (desired)));
        }
    }
}
