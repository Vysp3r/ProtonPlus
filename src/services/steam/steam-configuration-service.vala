namespace ProtonPlus.Services {
    using ProtonPlus.Models;
    using ProtonPlus.LaunchOptions;

    public enum SteamConfigurationMutationResult { FAILED, UNCHANGED, CHANGED, STAGED, PERSISTENCE_FAILED, CONFLICT }
    public class SteamConfigurationMutation : Object {
        public SteamConfigurationMutationResult result { get; private set; }
        public string? error { get; private set; }
        public SteamConfigurationMutation (SteamConfigurationMutationResult result, string? error = null) {
            this.result = result; this.error = error;
        }
        public bool accepted { get { return result == SteamConfigurationMutationResult.UNCHANGED || result == SteamConfigurationMutationResult.CHANGED || result == SteamConfigurationMutationResult.STAGED; } }
    }

    internal class SteamCompanionShortcutResult : Object {
        public string status;
        public string? reason;
        public uint appid;

        public SteamCompanionShortcutResult (string status, string? reason = null, uint appid = 0) {
            this.status = status;
            this.reason = reason;
            this.appid = appid;
        }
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
                    SteamConfigurationMutationResult.FAILED, _("This compatibility tool is only for macOS games.")
                );
            return change_compatibility_mapping (steam, 0, value, SteamChangeKind.DEFAULT_COMPATIBILITY_TOOL_CHANGED);
        }

        internal async SteamConfigurationMutation change_default_compatibility_tool_async (Launchers.Steam steam, string value) {
            var tool = steam.find_compatibility_tool (value);
            if (tool != null && tool.macos_only)
                return new SteamConfigurationMutation (SteamConfigurationMutationResult.FAILED,
                    _("This compatibility tool is only for macOS games."));
            var library_appid = tool == null ? 0 : steam.get_compatibility_tool_library_appid (tool);
            var directory = steam.directory;
            var kind = steam.installation_type;
            var tool_root = steam.get_managed_compatibility_tools_root ();

            SteamConfigurationMutation? outcome = null;
            SourceFunc resume = change_default_compatibility_tool_async.callback;
            var context = MainContext.ref_thread_default ();
            new Thread<void> ("steam-default-tool", () => {
                if (tool != null && tool.externally_managed &&
                    (!tool.is_assignable || !SteamCompatibilityToolDiscovery.remains_available_for_app (tool, library_appid))) {
                    outcome = unavailable_external_tool ();
                } else {
                    // Use the same durable lock without sharing a transaction or
                    // emitting the observed manager's signals from this thread.
                    var worker_sessions = sessions.create_unmonitored_session ();
                    var worker_manager = manager.create_unobserved_manager (worker_sessions);
                    var worker = new SteamConfigurationService (worker_sessions, worker_manager);
                    outcome = worker.change_compatibility_mapping_at (
                        Launchers.Steam.get_steam_restart_target_for_root (directory, kind),
                        directory, tool_root, 0, value, SteamChangeKind.DEFAULT_COMPATIBILITY_TOOL_CHANGED
                    );
                }
                var dispatch = new IdleSource ();
                dispatch.set_callback ((owned) resume);
                dispatch.attach (context);
            });
            yield;
            if (((!) outcome).accepted)
                manager.pending_changed ();
            return (!) outcome;
        }
        public SteamConfigurationMutation change_game_compatibility_tool (Games.Steam game, string value) {
            return change_compatibility_mapping ((Launchers.Steam) game.launcher, game.appid, value,
                SteamChangeKind.GAME_COMPATIBILITY_TOOL_CHANGED);
        }
        public SteamConfigurationMutation change_game_launch_options (Games.Steam game, string value, string localconfig_path) {
            string effective;
            return change_launch_options (game, value, localconfig_path, null, out effective);
        }

        public SteamConfigurationMutation apply_launch_command (Games.Steam game, LaunchCommandWriteRequest request,
            string localconfig_path, out string effective) {
            return change_launch_options (game, "", localconfig_path, request, out effective);
        }

        private SteamConfigurationMutation change_launch_options (Games.Steam game, string value, string localconfig_path,
            LaunchCommandWriteRequest? request, out string effective) {
            effective = value;
            var launcher = (Launchers.Steam) game.launcher;
            var target = launcher.get_steam_restart_target ();
            if (target == null)
                return new SteamConfigurationMutation (SteamConfigurationMutationResult.FAILED, "No Steam target.");
            var binary = game.is_non_steam;
            var path = binary
                ? (launcher.profile != null ? resolve_shortcuts_path (target, launcher.profile) : null)
                : target.resolve_configuration_path (localconfig_path, SteamConfigurationFile.LOCALCONFIG);
            if (path == null || !FileUtils.test (path, FileTest.IS_REGULAR))
                return new SteamConfigurationMutation (SteamConfigurationMutationResult.FAILED,
                    _("The Steam profile configuration is unavailable."));
            var key = "%s#%s%u/LaunchOptions".printf (path, binary ? "shortcut/" : "", game.appid);
            SteamConfigurationMutation? outcome = null;
            var composed = value;
            try {
                manager.with_configuration_lock (() => {
                    string? current;
                    try {
                        current = binary ? Utils.VDF.Shortcuts.load (path).get_launch_options (game.appid)
                            : launch_value (Utils.Filesystem.read_regular_text (path), game.appid);
                    } catch (Error error) {
                        current = null;
                    }
                    if (current == null) {
                        outcome = new SteamConfigurationMutation (SteamConfigurationMutationResult.FAILED,
                            _("The Steam profile configuration could not be read."));
                        return;
                    }

                    var intent = new SteamConfigurationIntent (
                        binary ? SteamConfigurationFile.SHORTCUTS : SteamConfigurationFile.LOCALCONFIG,
                        binary ? SteamConfigurationOperation.SHORTCUT_LAUNCH_OPTIONS : SteamConfigurationOperation.LAUNCH_OPTIONS,
                        path, game.appid.to_string (), current == ABSENT ? "" : (!) current, "",
                        current != ABSENT, false);
                    if (request != null) {
                        var pending = manager.get_pending_configuration_intent (target, key);
                        var source = current;
                        if (pending != null) {
                            if (!matches_baseline (pending, current) && !matches_desired (pending, current)) {
                                outcome = intent_conflict (intent);
                                return;
                            }
                            source = pending.desired_present ? pending.desired : ABSENT;
                        }
                        var displayed = source == ABSENT ? "" : (!) source;
                        if (binary)
                            displayed = displayed.replace ("\\\"", "\"");
                        var written = new LaunchCommandWriter ().prepare_against_current (request, displayed);
                        if (written == null || !written.writing_allowed) {
                            outcome = intent_conflict (intent);
                            return;
                        }
                        if (!written.requires_persistence) {
                            composed = displayed;
                            outcome = new SteamConfigurationMutation (SteamConfigurationMutationResult.UNCHANGED);
                            return;
                        }
                        composed = written.launch_line;
                    }
                    if (SteamOptiScaler.runner_integration_conflicts (game, composed)) {
                        outcome = new SteamConfigurationMutation (SteamConfigurationMutationResult.CONFLICT,
                            _("Remove the standalone installation from the game's actions menu before enabling Proton's OptiScaler integration."));
                        return;
                    }
                    var desired = binary ? composed.replace ("\"", "\\\"") : composed;
                    intent = new SteamConfigurationIntent (intent.file, intent.operation, path, intent.field_id,
                        current == ABSENT ? "" : (!) current, desired, current != ABSENT, binary || desired != "");
                    outcome = submit_locked (target, binary ? SteamChangeKind.NON_STEAM_GAME_LAUNCH_OPTIONS_CHANGED
                        : SteamChangeKind.STEAM_GAME_LAUNCH_OPTIONS_CHANGED, key, intent);
                });
            } catch (Error error) {
                return new SteamConfigurationMutation (SteamConfigurationMutationResult.PERSISTENCE_FAILED, error.message);
            }
            effective = composed;
            return (!) outcome;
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

            var file = File.new_for_path (path);
            for (var attempt = 0; attempt < 4; attempt++) {
                string? revision;
                var content = load_text_revision (file, out revision);
                var current = launch_value (content, appid);
                if (current == null)
                    throw new IOError.INVALID_DATA (_("The Steam profile configuration could not be read."));
                var value = current == ABSENT ? "" : (!) current;
                if (expected != null && value != expected)
                    throw new IOError.BUSY (_("The game's Steam launch options changed. Review them and try again."));
                if (replacement == null || replacement == value)
                    return value;
                expected = value;
                var modified = mutate_launch (content, appid, (!) replacement, replacement != "");
                if (modified == null)
                    throw new IOError.FAILED (_("The Steam launch options could not be saved."));
                require_confirmed_stop (target);
                if (manager.get_pending_configuration_intent (target, key) != null)
                    throw new IOError.BUSY (_("Apply the pending Steam launch-options change before managing OptiScaler."));
                try {
                    file.replace_contents (((!) modified).data, revision, false, FileCreateFlags.NONE, null);
                    return value;
                } catch (IOError.WRONG_ETAG error) {
                    continue;
                }
            }
            throw new IOError.BUSY (_("The game's Steam launch options changed. Review them and try again."));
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
                for (var attempt = 0; attempt < 4; attempt++) {
                    string? revision;
                    Utils.VDF.Shortcuts shortcuts;
                    try {
                        shortcuts = load_shortcuts_revision (file, out revision);
                    } catch (IOError.WRONG_ETAG error) {
                        continue;
                    }
                    var shortcut = shortcuts.get_shortcut_by_appid (appid);
                    var current = shortcuts.get_launch_options (appid);
                    if (current == null || (shortcut.Exe ?? "") != executable || (shortcut.StartDir ?? "") != start_directory)
                        throw new IOError.WRONG_ETAG (_("The Steam shortcut changed. Reload the Games list and try again."));
                    value = current.replace ("\\\"", "\"");
                    if (expected != null && expected != value)
                        throw new IOError.WRONG_ETAG (_("The game's Steam launch options changed. Review them and try again."));
                    if (replacement == null || replacement == value)
                        return;
                    expected = value;
                    if (!shortcuts.set_launch_options (appid, replacement.replace ("\"", "\\\"")))
                        throw new IOError.FAILED (_("The Steam launch options could not be saved."));
                    require_confirmed_stop (target);
                    if (manager.get_pending_configuration_intent (target, key) != null)
                        throw new IOError.BUSY (_("Apply the pending Steam launch-options change before managing OptiScaler."));
                    try {
                        shortcuts.save (revision);
                        return;
                    } catch (IOError.WRONG_ETAG error) {
                        continue;
                    }
                }
                throw new IOError.WRONG_ETAG (_("The Steam shortcut changed. Reload the Games list and try again."));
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

        internal SteamCompanionShortcutResult companion_shortcut (SteamProfile profile, string action, bool flatpak) {
            var target = profile.launcher.get_steam_restart_target ();
            if (target == null || target.installation_kind != SteamInstallationKind.NATIVE)
                return new SteamCompanionShortcutResult ("unavailable", "launcher_unavailable");
            var path = resolve_shortcuts_path (target, profile);
            if (path == null)
                return new SteamCompanionShortcutResult ("unavailable", "configuration_unavailable");
            SteamCompanionShortcutResult? result = null;
            try {
                manager.with_configuration_lock (() => {
                    result = companion_shortcut_locked (profile, target, path, action, flatpak);
                });
            } catch (IOError.WOULD_BLOCK error) {
                return new SteamCompanionShortcutResult ("unavailable", "configuration_busy");
            } catch (Error error) {
                return new SteamCompanionShortcutResult ("unavailable", "configuration_unavailable");
            }
            return (!) result;
        }

        private SteamCompanionShortcutResult companion_shortcut_locked (SteamProfile profile, SteamRestartTarget target,
            string path, string action, bool flatpak) {
            try {
                string? revision;
                uint appid;
                var shortcuts = load_shortcuts_revision (File.new_for_path (path), out revision);
                if (!shortcuts.inspect_companion_shortcut (out appid, flatpak))
                    return new SteamCompanionShortcutResult ("unavailable", "shortcut_conflict");
                var key = "%s#ProtonPlus".printf (path);
                var pending = manager.get_pending_configuration_record (target, key);
                if (pending != null) {
                    var intent = pending.receipt.configuration_intent;
                    if (intent == null || intent.operation != SteamConfigurationOperation.SHORTCUT_PRESENCE ||
                        !intent.desired_present || intent.path != path || intent.field_id != "ProtonPlus")
                        return new SteamCompanionShortcutResult ("unavailable", "shortcut_conflict");
                    if (action != "watch")
                        return new SteamCompanionShortcutResult ("restart_required");
                    var snapshot = sessions.inspect (target);
                    if (snapshot.state == SteamSessionState.STOPPED &&
                        snapshot.state_confidence == SteamEvidenceLevel.CONFIRMED) {
                        var outcome = apply_intent (target, intent, key, pending, flatpak);
                        if (outcome.result == SteamConfigurationMutationResult.STAGED)
                            return new SteamCompanionShortcutResult ("restart_required");
                        if (outcome.result == SteamConfigurationMutationResult.CONFLICT)
                            return new SteamCompanionShortcutResult ("unavailable", "shortcut_conflict");
                        if (!outcome.accepted || !manager.mark_configuration_stop_observed (pending))
                            return new SteamCompanionShortcutResult ("unavailable", "configuration_write_failed");
                    } else if (appid != 0 && manager.configuration_session_restarted (pending, snapshot)) {
                        if (!manager.clear_verified_configuration (pending))
                            return new SteamCompanionShortcutResult ("unavailable", "configuration_write_failed");
                        return new SteamCompanionShortcutResult ("ready", null, appid);
                    }
                    return new SteamCompanionShortcutResult ("restart_required");
                }
                if (appid != 0)
                    return new SteamCompanionShortcutResult ("ready", null, appid);
                if (action != "create")
                    return new SteamCompanionShortcutResult ("missing");
                var mutation = change_protonplus_shortcut (profile, true);
                if (!mutation.accepted)
                    return new SteamCompanionShortcutResult ("unavailable", "configuration_write_failed");
                return companion_shortcut_locked (profile, target, path, "status", flatpak);
            } catch (Error error) {
                return new SteamCompanionShortcutResult ("unavailable", "configuration_unavailable");
            }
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
            var outcome = submit (target, desired_present ? SteamChangeKind.PROTONPLUS_SHORTCUT_CREATED
                : SteamChangeKind.PROTONPLUS_SHORTCUT_REMOVED, "%s#ProtonPlus".printf (path), intent);
            if (outcome.result == SteamConfigurationMutationResult.CHANGED) {
                try { profile.shortcuts = load_shortcuts_or_empty (path); }
                catch (Error error) { debug ("%s", error.message); }
            }
            return outcome;
        }

        private SteamConfigurationMutation change_compatibility_mapping (Launchers.Steam steam, uint appid, string value, SteamChangeKind kind) {
            if (!steam.external_compatibility_tool_remains_available (value))
                return unavailable_external_tool ();
            return change_compatibility_mapping_at (steam.get_steam_restart_target (), steam.directory,
                steam.get_managed_compatibility_tools_root (), appid, value, kind);
        }

        private static SteamConfigurationMutation unavailable_external_tool () {
            return new SteamConfigurationMutation (SteamConfigurationMutationResult.FAILED,
                _("The externally managed compatibility tool is no longer available."));
        }

        private SteamConfigurationMutation change_compatibility_mapping_at (SteamRestartTarget? target,
            string directory, string tool_root, uint appid, string value, SteamChangeKind kind) {
            if (!FileUtils.test (tool_root, FileTest.IS_DIR))
                return submit_compatibility_mapping (target, directory, appid, value, kind);
            var fd = InstallationService.lock_steam_tool_root (tool_root, false);
            if (fd < 0)
                return new SteamConfigurationMutation (SteamConfigurationMutationResult.CONFLICT,
                    _ ("A Steam compatibility key repair is in progress."));
            try {
                return submit_compatibility_mapping (target, directory, appid, value, kind);
            } finally {
                Posix.close (fd);
            }
        }

        private SteamConfigurationMutation submit_compatibility_mapping (SteamRestartTarget? target, string directory,
            uint appid, string value,
            SteamChangeKind kind) {
            if (target == null)
                return new SteamConfigurationMutation (SteamConfigurationMutationResult.FAILED, _("The Steam installation is unavailable."));
            var path = target.resolve_configuration_path (
                Path.build_filename (directory, "config", "config.vdf"), SteamConfigurationFile.CONFIG);
            if (path == null || !FileUtils.test (path, FileTest.IS_REGULAR))
                return new SteamConfigurationMutation (SteamConfigurationMutationResult.FAILED, _("Steam’s config.vdf is missing or inaccessible."));
            var content = Utils.Filesystem.get_file_content (path);
            var current = compatibility_value (content, appid);
            if (current == null)
                return new SteamConfigurationMutation (SteamConfigurationMutationResult.FAILED, _("Steam’s config.vdf could not be parsed."));
            var desired_absent = appid != 0 && value == "Default";
            var desired = desired_absent ? "" : value;
            return submit (target, kind, "%s#CompatToolMapping/%u".printf (path, appid),
                new SteamConfigurationIntent (SteamConfigurationFile.CONFIG, SteamConfigurationOperation.COMPATIBILITY_MAPPING,
                    path, appid.to_string (), current == ABSENT ? "" : (!) current, desired,
                    current != ABSENT, !desired_absent));
        }

        private SteamConfigurationMutation submit (SteamRestartTarget target, SteamChangeKind kind, string key,
            SteamConfigurationIntent intent) {
            SteamConfigurationMutation? outcome = null;
            try {
                manager.with_configuration_lock (() => {
                    outcome = submit_locked (target, kind, key, intent);
                });
            } catch (Error error) {
                return new SteamConfigurationMutation (SteamConfigurationMutationResult.PERSISTENCE_FAILED, error.message);
            }
            return (!) outcome;
        }

        private SteamConfigurationMutation submit_locked (SteamRestartTarget target, SteamChangeKind kind, string key,
            SteamConfigurationIntent intent) {
            var pending = manager.get_pending_configuration_record (target, key);
            var existing = pending != null ? pending.receipt.configuration_intent : null;
            var snapshot = sessions.inspect (target);
            if (manager.get_pending_configuration_record (target, key) != pending)
                return intent_conflict (intent);
            if (snapshot.state == SteamSessionState.STOPPED && snapshot.state_confidence == SteamEvidenceLevel.CONFIRMED) {
                var outcome = apply_intent (target, intent, key, pending);
                if (!outcome.accepted || pending == null)
                    return outcome;
                if (!manager.clear_verified_configuration ((!) pending))
                    return new SteamConfigurationMutation (SteamConfigurationMutationResult.PERSISTENCE_FAILED, manager.last_persistence_error);
                return new SteamConfigurationMutation (SteamConfigurationMutationResult.CHANGED);
            }
            var content = intent.file == SteamConfigurationFile.SHORTCUTS
                ? "" : Utils.Filesystem.get_file_content (intent.path);
            if (!matches_baseline (intent, value_for_intent (intent, content)))
                return intent_conflict (intent);
            var already_matches = intent.matches_baseline (intent.desired, intent.desired_present);
            if (existing == null && already_matches)
                return new SteamConfigurationMutation (SteamConfigurationMutationResult.UNCHANGED);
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
            SteamConfigurationMutation? outcome = null;
            try {
                manager.with_configuration_lock (() => {
                    outcome = reconcile_locked (target);
                });
            } catch (Error error) {
                return new SteamConfigurationMutation (SteamConfigurationMutationResult.PERSISTENCE_FAILED, error.message);
            }
            return (!) outcome;
        }

        private SteamConfigurationMutation reconcile_locked (SteamRestartTarget target) {
            var snapshot = sessions.inspect (target);
            if (snapshot.state != SteamSessionState.STOPPED
                || snapshot.state_confidence != SteamEvidenceLevel.CONFIRMED)
                return new SteamConfigurationMutation (SteamConfigurationMutationResult.STAGED,
                    "Steam has not been confirmed stopped.");
            var aggregate = SteamConfigurationMutationResult.UNCHANGED;
            var records = manager.get_pending_changes_for_target (target);
            // Old state can include a file-creation prerequisite for shortcuts.
            records.sort ((a, b) => (int) is_shortcuts_prerequisite (b) - (int) is_shortcuts_prerequisite (a));
            foreach (var record in records) {
                var intent = record.receipt.configuration_intent;
                if (intent == null)
                    continue;
                var outcome = apply_intent (target, intent, record.receipt.resource_key, record);
                if (!outcome.accepted)
                    return outcome;
                if (outcome.result == SteamConfigurationMutationResult.CHANGED)
                    aggregate = outcome.result;
            }
            return new SteamConfigurationMutation (aggregate);
        }

        private static bool is_shortcuts_prerequisite (SteamRestartPendingRecord record) {
            return record.receipt.configuration_intent?.operation == SteamConfigurationOperation.SHORTCUTS_FILE_PRESENT;
        }

        private SteamConfigurationMutation intent_conflict (SteamConfigurationIntent intent) {
            return configuration_failure (intent, SteamConfigurationMutationResult.CONFLICT,
                _("The targeted Steam setting changed externally."));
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
        private SteamConfigurationMutation apply_intent (SteamRestartTarget target, SteamConfigurationIntent intent,
            string key, SteamRestartPendingRecord? pending, bool? companion_flatpak = null) {
            for (var attempt = 0; attempt < 4; attempt++) {
                try {
                    if (manager.get_pending_configuration_record (target, key) != pending)
                        return intent_conflict (intent);
                    var file = File.new_for_path (intent.path);
                    string? revision = null;
                    Utils.VDF.Shortcuts? shortcuts = null;
                    string content = "";
                    string? current;
                    if (intent.file == SteamConfigurationFile.SHORTCUTS) {
                        shortcuts = load_shortcuts_revision (file, out revision);
                        uint appid;
                        if (companion_flatpak != null && !shortcuts.inspect_companion_shortcut (out appid, (!) companion_flatpak))
                            return intent_conflict (intent);
                        current = shortcut_value (intent, shortcuts, revision != null);
                    } else {
                        content = load_text_revision (file, out revision);
                        current = value_for_intent (intent, content);
                    }
                    if (current == null)
                        throw new IOError.INVALID_DATA (_("Configuration file could not be parsed."));
                    if (matches_desired (intent, current))
                        return new SteamConfigurationMutation (SteamConfigurationMutationResult.UNCHANGED);
                    if (!matches_baseline (intent, current))
                        return intent_conflict (intent);
                    require_confirmed_stop (target);
                    if (manager.get_pending_configuration_record (target, key) != pending)
                        return intent_conflict (intent);
                    if (shortcuts != null)
                        save_shortcut_intent (intent, shortcuts, file, revision);
                    else
                        save_text_intent (intent, content, file, (!) revision);
                    return new SteamConfigurationMutation (SteamConfigurationMutationResult.CHANGED);
                } catch (IOError.WRONG_ETAG error) {
                    continue;
                } catch (Error error) {
                    if (companion_flatpak != null && error is IOError.BUSY)
                        return new SteamConfigurationMutation (SteamConfigurationMutationResult.STAGED);
                    return configuration_failure (intent, SteamConfigurationMutationResult.FAILED, error.message);
                }
            }
            return intent_conflict (intent);
        }

        private static string load_text_revision (File file, out string? revision) throws Error {
            var info = file.query_info ("standard::type", FileQueryInfoFlags.NOFOLLOW_SYMLINKS);
            if (info.get_file_type () != FileType.REGULAR)
                throw new IOError.INVALID_DATA (_("The Steam configuration is unavailable."));
            uint8[] bytes;
            file.load_contents (null, out bytes, out revision);
            var text = (string) bytes;
            if (revision == null || text.length != bytes.length)
                throw new IOError.INVALID_DATA (_("Configuration file could not be parsed."));
            return text;
        }

        private Utils.VDF.Shortcuts load_shortcuts_revision (File file, out string? revision) throws Error {
            var path = file.get_path ();
            revision = null;
            try {
                revision = shortcut_etag (file);
            } catch (IOError.NOT_FOUND error) {
                return Utils.VDF.Shortcuts.empty (path);
            }
            var shortcuts = Utils.VDF.Shortcuts.load (path);
            if (shortcut_etag (file) != revision)
                throw new IOError.WRONG_ETAG ("shortcuts.vdf changed while reading.");
            return shortcuts;
        }

        private string? shortcut_value (SteamConfigurationIntent intent, Utils.VDF.Shortcuts shortcuts, bool file_present) {
            switch (intent.operation) {
            case SteamConfigurationOperation.SHORTCUTS_FILE_PRESENT:
                return file_present ? "present" : ABSENT;
            case SteamConfigurationOperation.SHORTCUT_PRESENCE:
                return shortcuts.get_installed_status () ? "present" : ABSENT;
            case SteamConfigurationOperation.SHORTCUT_LAUNCH_OPTIONS:
                uint appid;
                return uint.try_parse (intent.field_id, out appid) ? shortcuts.get_launch_options (appid) : null;
            default:
                return null;
            }
        }

        private void save_shortcut_intent (SteamConfigurationIntent intent, Utils.VDF.Shortcuts shortcuts, File file,
            string? revision) throws Error {
            shortcuts.require_save_revision (revision);
            if (intent.operation == SteamConfigurationOperation.SHORTCUT_PRESENCE) {
                var saved = intent.desired_present ? shortcut_mutator.install (shortcuts) : shortcut_mutator.remove (shortcuts);
                if (saved)
                    return;
                string? latest = null;
                try { latest = shortcut_etag (file); } catch (IOError.NOT_FOUND error) {}
                if (latest != revision)
                    throw new IOError.WRONG_ETAG ("shortcuts.vdf changed before saving.");
                throw new IOError.FAILED (_("Unable to apply a pending Steam setting."));
            }
            if (intent.operation == SteamConfigurationOperation.SHORTCUT_LAUNCH_OPTIONS) {
                uint appid = 0;
                if (!intent.desired_present || !uint.try_parse (intent.field_id, out appid))
                    throw new IOError.INVALID_DATA (_("The Steam shortcut changed."));
                if (!shortcuts.set_launch_options (appid, intent.desired))
                    throw new IOError.INVALID_DATA (_("The Steam shortcut changed."));
            }
            shortcuts.save ();
        }

        private void save_text_intent (SteamConfigurationIntent intent, string content, File file, string revision) throws Error {
            uint appid;
            if (!uint.try_parse (intent.field_id, out appid))
                throw new IOError.INVALID_DATA (_("Configuration file could not be parsed."));
            var modified = intent.operation == SteamConfigurationOperation.COMPATIBILITY_MAPPING
                ? mutate_compatibility (content, appid, intent.desired, intent.desired_present)
                : mutate_launch (content, appid, intent.desired, intent.desired_present);
            if (modified == null)
                throw new IOError.FAILED (_("Unable to apply a pending Steam setting."));
            file.replace_contents (((!) modified).data, revision, false, FileCreateFlags.NONE, null);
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
            var file = File.new_for_path (path);
            var before = read_repair_mappings (baseline);
            var after = read_repair_mappings (replacement);
            for (var attempt = 0; attempt < 4; attempt++) {
                string? revision;
                var current = load_text_revision (file, out revision);
                validate_repair_mappings (current, baseline, replacement, relevant_keys);
                var updated = current;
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
                if (current != updated) {
                    try {
                        file.replace_contents (updated.data, revision, false, FileCreateFlags.NONE, null);
                    } catch (IOError.WRONG_ETAG error) {
                        continue;
                    }
                } else if (Utils.Filesystem.read_regular_text (path) != current) {
                    continue;
                }
                foreach (var receipt in receipts)
                    if (manager.record_repair_configuration (receipt, snapshot) == SteamRestartRecordResult.PERSISTENCE_FAILED)
                        throw new IOError.FAILED (manager.last_persistence_error ?? _("Unable to save Steam restart state."));
                return;
            }
            throw new IOError.BUSY (_ ("Steam config.vdf changed during the repair."));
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
