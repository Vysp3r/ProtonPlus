namespace AppTests.SteamConfigurationServiceTest {
    using GLib;
    using ProtonPlus.LaunchOptions;
    using ProtonPlus.Models;
    using ProtonPlus.Services;

    private delegate void InspectionHook ();

    private class SessionFixture : Object, SteamSessionBackend {
        public NativeProcessQuery native_query = new NativeProcessQuery (true);
        public NativeProcessQuery? next_native_query;
        public InspectionHook? inspection_hook;
        public int inspections_before_hook;
        public FlatpakProcessQuery flatpak_query = new FlatpakProcessQuery (true);
        public string? get_boot_id () { return "configuration-fixture"; }
        public int64 get_monotonic_time_usec () { return 60 * 1000 * 1000; }
        public int64 get_clock_ticks_per_second () { return 100; }
        public NativeProcessQuery query_native_processes () {
            var query = native_query;
            if (inspection_hook != null && inspections_before_hook-- == 0) {
                var hook = (owned) inspection_hook;
                hook ();
            }
            if (next_native_query != null) {
                native_query = (!) next_native_query;
                next_native_query = null;
            }
            return query;
        }
        public FlatpakProcessQuery query_flatpak_processes () { return flatpak_query; }
        public SteamDesktopEntry? find_desktop_entry (string? id) { return null; }
        public bool is_steamos_gaming_mode () { return false; }
    }

    private class ShortcutFixture : Object, SteamShortcutMutator {
        public int installs = 0;
        public int removals = 0;
        public bool install_result = true;
        public bool remove_result = true;
        public bool install (ProtonPlus.Utils.VDF.Shortcuts shortcuts) {
            installs++;
            if (!install_result) return false;
            if (!shortcuts.get_installed_status ()) {
                ProtonPlus.Utils.VDF.Shortcut shortcut = {};
                shortcut.AppName = "ProtonPlus";
                shortcut.DevkitGameID = "";
                shortcut.Exe = "";
                shortcut.FlatpakAppID = "";
                shortcut.LaunchOptions = "";
                shortcut.ShortcutPath = "";
                shortcut.StartDir = "";
                shortcut.Icon = "";
                shortcuts.append_shortcut (shortcut);
            }
            try { shortcuts.save (); return true; }
            catch (Error e) { return false; }
        }
        public bool remove (ProtonPlus.Utils.VDF.Shortcuts shortcuts) {
            removals++;
            if (!remove_result) return false;
            if (!shortcuts.get_installed_status ()) return true;
            try { shortcuts.remove_shortcut_by_name ("ProtonPlus"); shortcuts.save (); }
            catch (Error e) { return false; }
            return true;
        }
    }

    private class FailingStateStore : SteamRestartStateStore {
        public bool fail_saves = false;
        public FailingStateStore (string path) { base (path); }
        public override bool save (Gee.Collection<SteamRestartPendingRecord> records) {
            return !fail_saves && base.save (records);
        }
    }

    private const string CONFIG = "\"InstallConfigStore\"\n{\n\t\"Software\"\n\t{\n\t\t\"Valve\"\n\t\t{\n\t\t\t\"Steam\"\n\t\t\t{\n\t\t\t}\n\t\t}\n\t}\n}\n";
    private const string LOCALCONFIG = "\"UserLocalConfigStore\"\n{\n\t\"Software\"\n\t{\n\t\t\"Valve\"\n\t\t{\n\t\t\t\"Steam\"\n\t\t\t{\n\t\t\t\t\"apps\"\n\t\t\t\t{\n\t\t\t\t\t\"42\"\n\t\t\t\t\t{\n\t\t\t\t\t}\n\t\t\t\t}\n\t\t\t}\n\t\t}\n\t}\n}\n";

    private string temporary_root () {
        return DirUtils.mkdtemp (Path.build_filename (Environment.get_tmp_dir (), "protonplus-steam-config-XXXXXX"));
    }

    private void make_directory (string path) {
        try { File.new_for_path (path).make_directory_with_parents (null); }
        catch (Error e) { assert (FileUtils.test (path, FileTest.IS_DIR)); }
    }

    private void write (string path, string content) {
        try { FileUtils.set_contents (path, content); }
        catch (FileError e) { assert_not_reached (); }
    }

    private string read (string path) {
        string content = "";
        try { FileUtils.get_contents (path, out content); }
        catch (FileError e) { assert_not_reached (); }
        return content;
    }

    private void create_shortcut_file (string path, uint appid, string launch_options) {
        append_shortcut (path, appid, launch_options, "");
    }

    private void append_shortcut (string path, uint appid, string launch_options, string executable) {
        try {
            var shortcuts = FileUtils.test (path, FileTest.EXISTS)
                ? ProtonPlus.Utils.VDF.Shortcuts.load (path) : ProtonPlus.Utils.VDF.Shortcuts.empty (path);
            ProtonPlus.Utils.VDF.Shortcut shortcut = {};
            shortcut.AppID = (int32) appid;
            shortcut.AllowDesktopConfig = true;
            shortcut.AllowOverlay = true;
            shortcut.AppName = "Fixture shortcut";
            shortcut.DevkitGameID = "";
            shortcut.Exe = executable;
            shortcut.FlatpakAppID = "";
            shortcut.LaunchOptions = launch_options;
            shortcut.ShortcutPath = "";
            shortcut.StartDir = "";
            shortcut.Icon = "";
            shortcuts.append_shortcut (shortcut);
            shortcuts.save ();
        } catch (Error e) {
            assert_not_reached ();
        }
    }

    private Launchers.Steam steam (string root) {
        var launcher = new Launchers.Steam (Launcher.InstallationTypes.SNAP);
        launcher.directory = root;
        return launcher;
    }

    private void set_running (SessionFixture backend, SteamRestartTarget target) {
        var processes = new Gee.ArrayList<SteamProcessRecord> ();
        processes.add (new SteamProcessRecord (101, Path.build_filename (target.data_root, "steam"), target.data_root, 100));
        backend.native_query = new NativeProcessQuery (true, processes);
    }

    private SteamConfigurationService service_for (string root, SessionFixture backend,
        out SteamRestartManager manager, ShortcutFixture? shortcuts = null,
        SteamRestartStateStore? state_store = null) {
        var sessions = new SteamSessionService (backend);
        manager = new SteamRestartManager (sessions, state_store
            ?? new SteamRestartStateStore (Path.build_filename (root, "restart-state.json")));
        var service = new SteamConfigurationService (sessions, manager, shortcuts);
        manager.configure_configuration_reconciler (service);
        return service;
    }

    private void prepare_text_files (string root, out string config, out string localconfig) {
        make_directory (Path.build_filename (root, "config"));
        make_directory (Path.build_filename (root, "userdata", "1", "config"));
        config = Path.build_filename (root, "config", "config.vdf");
        localconfig = Path.build_filename (root, "userdata", "1", "config", "localconfig.vdf");
        write (config, CONFIG);
        write (localconfig, LOCALCONFIG);
    }

    private void test_macos_tool_can_only_be_assigned_per_game () {
        var root = temporary_root ();
        string config, localconfig;
        prepare_text_files (root, out config, out localconfig);
        SteamRestartManager manager;
        var service = service_for (root, new SessionFixture (), out manager);
        var launcher = steam (root);
        var tool_path = Path.build_filename (root, "compatibilitytools.d", "Rosemary");
        make_directory (tool_path);
        write (Path.build_filename (tool_path, "compatibilitytool.vdf"),
            "\"compat_tools\" { \"Rosemary\" { \"from_oslist\" \"macos\" } }");
        launcher.register_compatibility_tool_from_path (tool_path);
        assert (launcher.can_assign_compatibility_tool ("Rosemary"));
        assert (!service.change_default_compatibility_tool (launcher, "Rosemary").accepted);
        assert (read (config) == CONFIG);

        var game = new Games.Steam (42, "Fixture", "Fixture", 0, root, launcher);
        assert (service.change_game_compatibility_tool (game, "Rosemary").accepted);
        assert (read (config).contains ("\"42\""));
        assert (read (config).contains ("\"Rosemary\""));
    }

    private void test_default_and_game_compatibility_lifecycle () {
        var root = temporary_root (); string config; string localconfig;
        prepare_text_files (root, out config, out localconfig);
        var backend = new SessionFixture (); SteamRestartManager manager;
        var service = service_for (root, backend, out manager);
        var launcher = steam (root);

        assert (service.change_default_compatibility_tool (launcher, "proton-a").result == SteamConfigurationMutationResult.CHANGED);
        assert (read (config).contains ("proton-a"));
        assert (service.change_default_compatibility_tool (launcher, "proton-a").result == SteamConfigurationMutationResult.UNCHANGED);

        var game = new Games.Steam (42, "Fixture", "Fixture", 0, root, launcher);
        assert (service.change_game_compatibility_tool (game, "proton-b").result == SteamConfigurationMutationResult.CHANGED);
        assert (read (config).contains ("proton-b"));
        assert (service.change_game_compatibility_tool (game, "Default").result == SteamConfigurationMutationResult.CHANGED);
        assert (!read (config).contains ("\"42\""));

        write (config, "not VDF");
        assert (service.change_default_compatibility_tool (launcher, "proton-c").result == SteamConfigurationMutationResult.FAILED);
        assert (read (config) == "not VDF");
    }

    private void test_async_default_tool_preserves_staged_intent () {
        var root = temporary_root (); string config; string localconfig;
        prepare_text_files (root, out config, out localconfig);
        var launcher = steam (root);
        var backend = new SessionFixture ();
        set_running (backend, launcher.get_steam_restart_target ());
        SteamRestartManager manager;
        var service = service_for (root, backend, out manager);
        SteamConfigurationService.configure (service);

        var loop = new MainLoop ();
        var calling_thread = Thread.self<void*> ();
        backend.inspection_hook = () => {
            assert (Thread.self<void*> () != calling_thread);
        };
        launcher.change_default_compatibility_tool_async.begin ("proton-a", (obj, response) => {
            var result = launcher.change_default_compatibility_tool_async.end (response);
            assert (result.result == SteamConfigurationMutationResult.STAGED);
            assert (launcher.default_compatibility_tool == "proton-a");
            assert (!launcher.default_compatibility_tool_changing);
            assert (manager.pending_count () == 1);
            assert (read (config) == CONFIG);
            loop.quit ();
        });
        assert (launcher.default_compatibility_tool_changing);
        loop.run ();
        SteamConfigurationService.reset_configuration ();
    }

    private void test_replaced_executable_keeps_changes_staged () {
        var root = temporary_root (); string config; string localconfig;
        prepare_text_files (root, out config, out localconfig);
        var launcher = steam (root);
        var target = launcher.get_steam_restart_target ();
        var backend = new SessionFixture ();
        var processes = new Gee.ArrayList<SteamProcessRecord> ();
        processes.add (new SteamProcessRecord (101,
            Path.build_filename (target.data_root, "steamrt64", "steam") + " (deleted)",
            target.data_root, 100));
        backend.native_query = new NativeProcessQuery (true, processes);
        SteamRestartManager manager;
        var service = service_for (root, backend, out manager);
        var game = new Games.Steam (42, "Fixture", "Fixture", 0, root, launcher);
        assert (service.change_game_launch_options (game, "TEST=1 %command%", localconfig).result
            == SteamConfigurationMutationResult.STAGED);
        assert (read (localconfig) == LOCALCONFIG);
        service.reconcile_target (target);
        assert (read (localconfig) == LOCALCONFIG);
        backend.native_query = new NativeProcessQuery (true);
        assert (service.reconcile_target (target).result == SteamConfigurationMutationResult.CHANGED);
        assert (read (localconfig).contains ("TEST=1 %command%"));
    }

    private void test_staged_configuration_reconciles_or_detects_conflict () {
        var root = temporary_root (); string config; string localconfig;
        prepare_text_files (root, out config, out localconfig);
        var backend = new SessionFixture (); var launcher = steam (root); set_running (backend, launcher.get_steam_restart_target ());
        SteamRestartManager manager; var service = service_for (root, backend, out manager);
        var game = new Games.Steam (42, "Fixture", "Fixture", 0, root, launcher);
        var original = read (config);

        assert (service.change_game_compatibility_tool (game, "proton-b").result == SteamConfigurationMutationResult.STAGED);
        assert (read (config) == original);
        backend.native_query = new NativeProcessQuery (true);
        assert (service.reconcile_target (launcher.get_steam_restart_target ()).result == SteamConfigurationMutationResult.CHANGED);
        assert (read (config).contains ("proton-b"));
        assert (manager.clear_verified_configuration (manager.get_pending_changes ().get (0)));

        set_running (backend, launcher.get_steam_restart_target ());
        assert (service.change_game_compatibility_tool (game, "proton-c").result == SteamConfigurationMutationResult.STAGED);
        write (config, read (config).replace ("proton-b", "proton-c"));
        backend.native_query = new NativeProcessQuery (true);
        assert (service.reconcile_target (launcher.get_steam_restart_target ()).result == SteamConfigurationMutationResult.UNCHANGED);
        assert (manager.clear_verified_configuration (manager.get_pending_changes ().get (0)));

        set_running (backend, launcher.get_steam_restart_target ());
        assert (service.change_game_compatibility_tool (game, "proton-d").result == SteamConfigurationMutationResult.STAGED);
        write (config, read (config) + "// unrelated edit\n");
        backend.native_query = new NativeProcessQuery (true);
        assert (service.reconcile_target (launcher.get_steam_restart_target ()).result == SteamConfigurationMutationResult.CHANGED);
        assert (read (config).contains ("proton-d"));
        assert (read (config).contains ("unrelated edit"));
        assert (manager.clear_verified_configuration (manager.get_pending_changes ().get (0)));

        set_running (backend, launcher.get_steam_restart_target ());
        assert (service.change_game_compatibility_tool (game, "proton-e").result == SteamConfigurationMutationResult.STAGED);
        var externally_changed = read (config).replace ("proton-d", "external-tool");
        write (config, externally_changed);
        backend.native_query = new NativeProcessQuery (true);
        var conflict = service.reconcile_target (launcher.get_steam_restart_target ());
        assert (conflict.result == SteamConfigurationMutationResult.CONFLICT);
        assert (conflict.error.contains (config));
        assert (conflict.error.contains ("compatibility-mapping: 42"));
        assert (!conflict.error.contains ("external-tool"));
        assert (!conflict.error.contains ("proton-e"));
        assert (read (config).contains ("external-tool"));
        assert (read (config).contains ("unrelated edit"));
    }

    private void test_flatpak_root_alias_preserves_staged_configuration () {
        var root = temporary_root ();
        var physical = Path.build_filename (root, ".local", "share", "Steam");
        var alias = Path.build_filename (root, "data", "Steam");
        string config, localconfig;
        prepare_text_files (physical, out config, out localconfig);
        assert (Posix.symlink (".local/share", Path.build_filename (root, "data")) == 0);
        var launcher = new Launchers.Steam (Launcher.InstallationTypes.FLATPAK);
        launcher.directory = alias;
        var target = launcher.get_steam_restart_target ();
        assert (target.data_root == physical);
        var profile = new SteamProfile (launcher, "Fixture", "76561197960265729",
            Path.build_filename (alias, "userdata", "1"));
        var game = new Games.Steam (42, "Fixture", "Fixture", 0, root, launcher);

        var backend = new SessionFixture ();
        var processes = new Gee.ArrayList<FlatpakProcessRecord> ();
        processes.add (new FlatpakProcessRecord ("steam-instance", "com.valvesoftware.Steam", 100, 101));
        backend.flatpak_query = new FlatpakProcessQuery (true, processes);
        var state_path = Path.build_filename (root, "restart-state.json");
        var store = new SteamRestartStateStore (state_path);
        var shortcut_mutator = new ShortcutFixture ();
        SteamRestartManager manager;
        var service = service_for (root, backend, out manager, shortcut_mutator, store);
        assert (service.change_game_compatibility_tool (game, "proton-b").result == SteamConfigurationMutationResult.STAGED);
        assert (service.change_game_launch_options (game, "TEST=1 %command%", profile.localconfig_path).result
            == SteamConfigurationMutationResult.STAGED);
        assert (run_shortcut_install (service, profile).result == SteamConfigurationMutationResult.STAGED);
        assert (read (config) == CONFIG && read (localconfig) == LOCALCONFIG);
        var canonical_state = read (state_path);
        assert (!canonical_state.contains (alias));
        var legacy_state = canonical_state.replace (physical + "/", alias + "/");
        assert (legacy_state != canonical_state);
        write (state_path, legacy_state);

        service = service_for (root, backend, out manager, shortcut_mutator, store);
        assert (manager.last_load_error == null && manager.pending_count () == 3);
        service.overlay_profile_effective_state (profile);
        assert (profile.launch_options_hashtable.get (42) == "TEST=1 %command%");
        assert (service.protonplus_shortcut_is_effectively_installed (profile));
        assert (service.change_game_launch_options (game, "TEST=2 %command%", profile.localconfig_path).result
            == SteamConfigurationMutationResult.STAGED);
        assert (manager.pending_count () == 3 && !read (state_path).contains (alias));
        assert (service.reconcile_target (target).result == SteamConfigurationMutationResult.STAGED);
        assert (read (config) == CONFIG && read (localconfig) == LOCALCONFIG);

        backend.flatpak_query = new FlatpakProcessQuery (true);
        assert (service.reconcile_target (target).result == SteamConfigurationMutationResult.CHANGED);
        assert (read (config).contains ("proton-b") && read (localconfig).contains ("TEST=2 %command%"));
        assert (service.verify_target_after_session (target));

        var outside = Path.build_filename (root, "outside");
        assert (FileUtils.rename (Path.get_dirname (localconfig), outside) == 0);
        assert (Posix.symlink (outside, Path.get_dirname (localconfig)) == 0);
        write (state_path, legacy_state);
        var rejected = store.load ();
        assert (rejected.error != null && rejected.records.size == 1);
        assert (!service.change_game_launch_options (game, "TEST=3 %command%", profile.localconfig_path).accepted);
        assert (read (Path.build_filename (outside, "localconfig.vdf")).contains ("TEST=2 %command%"));
    }

    private void test_stopped_edit_replaces_pending_configuration () {
        foreach (var same_selection in new bool[] { false, true }) {
            var root = temporary_root (); string config; string localconfig;
            prepare_text_files (root, out config, out localconfig);
            var launcher = steam (root); var target = launcher.get_steam_restart_target ();
            var backend = new SessionFixture (); set_running (backend, target);
            SteamRestartManager manager; var service = service_for (root, backend, out manager);
            var game = new Games.Steam (42, "Fixture", "Fixture", 0, root, launcher);
            assert (service.change_game_compatibility_tool (game, "proton-a").accepted);
            assert (service.change_game_launch_options (game, "mangohud %command%", localconfig).accepted);
            // Reload durable receipts, then simulate conflicting Steam writes.
            SteamRestartManager restored_manager;
            service = service_for (root, backend, out restored_manager);
            backend.native_query = new NativeProcessQuery (true);
            write (config, read (config).replace ("\"Steam\"\n\t\t\t{", "\"Steam\"\n\t\t\t{\n\"CompatToolMapping\" { \"42\" { \"name\" \"external\" } }"));
            write (localconfig, read (localconfig).replace ("\"42\"\n\t\t\t\t\t{", "\"42\"\n\t\t\t\t\t{\n\"LaunchOptions\" \"external\""));
            assert (service.reconcile_target (target).result == SteamConfigurationMutationResult.CONFLICT);
            var tool = same_selection ? "proton-a" : "proton-b";
            var options = same_selection ? "mangohud %command%" : "PROTON_LOG=1 %command%";
            assert (service.change_game_compatibility_tool (game, tool).result == SteamConfigurationMutationResult.CHANGED);
            assert (restored_manager.pending_count () == 1);
            assert (read (config).contains (tool));
            assert (service.change_game_launch_options (game, options, localconfig).result == SteamConfigurationMutationResult.CHANGED);
            assert (read (localconfig).contains (options));
            assert (restored_manager.pending_count () == 0);
            SteamRestartManager reloaded;
            service = service_for (root, backend, out reloaded);
            assert (reloaded.pending_count () == 0);
            assert (service.reconcile_target (target).result == SteamConfigurationMutationResult.UNCHANGED);
        }
    }

    private void test_stopped_edit_cleanup_persistence_failure () {
        var root = temporary_root (); string config; string localconfig;
        prepare_text_files (root, out config, out localconfig);
        var launcher = steam (root); var target = launcher.get_steam_restart_target ();
        var backend = new SessionFixture (); set_running (backend, target);
        var store = new FailingStateStore (Path.build_filename (root, "restart-state.json"));
        SteamRestartManager manager; var service = service_for (root, backend, out manager, null, store);
        var game = new Games.Steam (42, "Fixture", "Fixture", 0, root, launcher);
        assert (service.change_game_compatibility_tool (game, "proton-a").accepted);
        backend.native_query = new NativeProcessQuery (true);
        store.fail_saves = true;
        assert (service.change_game_compatibility_tool (game, "proton-b").result == SteamConfigurationMutationResult.PERSISTENCE_FAILED);
        assert (manager.pending_count () == 1);
        assert (store.load ().records.size == 1);
        store.fail_saves = false;
        assert (service.change_game_compatibility_tool (game, "proton-b").result == SteamConfigurationMutationResult.CHANGED);
        assert (manager.pending_count () == 0);
        assert (store.load ().records.size == 0);
    }

    private void test_automatic_reconciliation_reports_failure () {
        foreach (var startup in new bool[] { false, true }) {
            var root = temporary_root (); string config; string localconfig;
            prepare_text_files (root, out config, out localconfig);
            var launcher = steam (root); var target = launcher.get_steam_restart_target ();
            var backend = new SessionFixture (); set_running (backend, target);
            SteamRestartManager manager; var service = service_for (root, backend, out manager);
            assert (service.change_default_compatibility_tool (launcher, "proton-a").accepted);
            write (config, "invalid VDF");
            backend.native_query = new NativeProcessQuery (true);
            Test.expect_message (null, LogLevelFlags.LEVEL_MESSAGE, "*Automatic Steam configuration reconciliation failed:*config.vdf*compatibility-mapping: 0*");
            if (startup) {
                manager.start_observation ();
                manager.stop_observation ();
            } else {
                manager.reconcile_target (target);
            }
            Test.assert_expected_messages ();
            assert (manager.pending_count () == 1);
        }
    }

    private void test_pending_changes_survive_steam_key_casing () {
        var root = temporary_root (); string config; string localconfig;
        prepare_text_files (root, out config, out localconfig);
        var launcher = steam (root); var target = launcher.get_steam_restart_target ();
        var backend = new SessionFixture (); set_running (backend, target);
        SteamRestartManager manager; var service = service_for (root, backend, out manager);
        var game = new Games.Steam (42, "Fixture", "Fixture", 0, root, launcher);
        assert (service.change_default_compatibility_tool (launcher, "proton-a").result
            == SteamConfigurationMutationResult.STAGED);
        assert (service.change_game_compatibility_tool (game, "").result
            == SteamConfigurationMutationResult.STAGED);
        assert (service.change_game_launch_options (game, "mangohud %command%", localconfig).result
            == SteamConfigurationMutationResult.STAGED);

        // Steam KeyValues keys are case-insensitive and can be rewritten on exit.
        write (config, read (config).replace ("Valve", "valve").replace ("Steam", "steam"));
        write (localconfig, read (localconfig).replace ("Software", "software")
            .replace ("Valve", "valve").replace ("Steam", "steam"));
        backend.native_query = new NativeProcessQuery (true);
        SteamRestartManager restored_manager;
        var restored = service_for (root, backend, out restored_manager);
        assert (restored_manager.pending_count () == 3);
        assert (restored.reconcile_target (target).result == SteamConfigurationMutationResult.CHANGED);
        assert (read (config).contains ("proton-a"));
        assert (read (config).contains ("\"valve\""));
        assert (read (localconfig).contains ("mangohud %command%"));
        assert (restored.reconcile_target (target).result == SteamConfigurationMutationResult.UNCHANGED);
        assert (restored.verify_target_after_session (target));
        assert (restored_manager.pending_count () == 0);

        // Existing values with different key casing must be replaced, not duplicated.
        write (config, read (config).replace ("CompatToolMapping", "compattoolmapping")
            .replace ("name", "Name"));
        write (localconfig, read (localconfig).replace ("LaunchOptions", "launchoptions"));
        assert (restored.change_game_compatibility_tool (game, "proton-b").result
            == SteamConfigurationMutationResult.CHANGED);
        assert (read (config).contains ("proton-b"));
        assert (restored.change_game_launch_options (game, "", localconfig).result
            == SteamConfigurationMutationResult.CHANGED);
        assert (!read (localconfig).contains ("mangohud"));
    }

    private void test_unconfirmed_states_never_apply_pending_configuration () {
        var root = temporary_root (); string config; string localconfig;
        prepare_text_files (root, out config, out localconfig);
        var backend = new SessionFixture (); var launcher = steam (root);
        var target = launcher.get_steam_restart_target (); set_running (backend, target);
        SteamRestartManager manager; var service = service_for (root, backend, out manager);
        var game = new Games.Steam (42, "Fixture", "Fixture", 0, root, launcher);
        var baseline = read (config);

        assert (service.change_game_compatibility_tool (game, "proton-b").result == SteamConfigurationMutationResult.STAGED);
        assert (manager.pending_count () == 1);
        assert (service.reconcile_target (target).result == SteamConfigurationMutationResult.STAGED);
        assert (read (config) == baseline);

        backend.native_query = new NativeProcessQuery (false, null, "fixture unavailable");
        assert (service.reconcile_target (target).result == SteamConfigurationMutationResult.STAGED);
        assert (read (config) == baseline);

        backend.native_query = new NativeProcessQuery (true);
        assert (service.reconcile_target (target).result == SteamConfigurationMutationResult.CHANGED);
        assert (read (config).contains ("proton-b"));
    }

    private void test_missing_and_unconfigured_entry_points_do_not_write () {
        var root = temporary_root (); string config; string localconfig;
        prepare_text_files (root, out config, out localconfig);
        var launcher = steam (root);
        var game = new Games.Steam (42, "Fixture", "Fixture", 0, root, launcher);
        var config_before = read (config); var localconfig_before = read (localconfig);

        SteamConfigurationService.reset_configuration ();
        Test.expect_message (null, LogLevelFlags.LEVEL_WARNING, "*SteamConfigurationService is not configured*");
        assert (!launcher.change_default_compatibility_tool ("proton-a"));
        Test.assert_expected_messages ();
        Test.expect_message (null, LogLevelFlags.LEVEL_WARNING, "*SteamConfigurationService is not configured*");
        assert (!game.change_compatibility_tool ("proton-b"));
        Test.assert_expected_messages ();
        Test.expect_message (null, LogLevelFlags.LEVEL_WARNING, "*SteamConfigurationService is not configured*");
        assert (!game.change_launch_options ("PROTON_LOG=1", localconfig));
        Test.assert_expected_messages ();
        assert (read (config) == config_before);
        assert (read (localconfig) == localconfig_before);

        var backend = new SessionFixture (); SteamRestartManager manager;
        var service = service_for (root, backend, out manager);
        FileUtils.remove (config);
        assert (service.change_default_compatibility_tool (launcher, "proton-a").result == SteamConfigurationMutationResult.FAILED);
        assert (!FileUtils.test (config, FileTest.EXISTS));
        FileUtils.remove (localconfig);
        assert (service.change_game_launch_options (game, "PROTON_LOG=1", localconfig).result == SteamConfigurationMutationResult.FAILED);
        assert (!FileUtils.test (localconfig, FileTest.EXISTS));

        var non_steam = new Games.Steam.non_steam (9, "Fixture shortcut", "", "Default", launcher);
        assert (service.change_game_launch_options (non_steam, "PROTON_LOG=1", localconfig).result == SteamConfigurationMutationResult.FAILED);
        var shortcuts = Path.build_filename (root, "userdata", "1", "config", "shortcuts.vdf");
        assert (!FileUtils.test (shortcuts, FileTest.EXISTS));
        write (shortcuts, "not a binary VDF");
        Test.expect_message (null, LogLevelFlags.LEVEL_WARNING, "*Unexpected byte*");
        var profile = new SteamProfile (launcher, "Fixture", "76561197960265729",
            Path.build_filename (root, "userdata", "1"));
        Test.assert_expected_messages ();
        launcher.profile = profile;
        assert (service.change_game_launch_options (non_steam, "PROTON_LOG=1", localconfig).result
            == SteamConfigurationMutationResult.FAILED);
        assert (read (shortcuts) == "not a binary VDF");
    }

    private void test_launch_options_preserve_raw_values_and_absence () {
        var root = temporary_root (); string config; string localconfig;
        prepare_text_files (root, out config, out localconfig);
        var backend = new SessionFixture (); SteamRestartManager manager;
        var service = service_for (root, backend, out manager);
        var launcher = steam (root); var game = new Games.Steam (42, "Fixture", "Fixture", 0, root, launcher);
        var opaque = "PROTON_LOG=1 \"quoted value\" %command%";
        assert (service.change_game_launch_options (game, opaque, localconfig).result == SteamConfigurationMutationResult.CHANGED);
        assert (read (localconfig).contains ("\\\"quoted value\\\""));
        assert (service.change_game_launch_options (game, opaque, localconfig).result == SteamConfigurationMutationResult.UNCHANGED);
        assert (service.change_game_launch_options (game, "", localconfig).result == SteamConfigurationMutationResult.CHANGED);
        assert (!read (localconfig).contains ("LaunchOptions"));
        write (localconfig, "not VDF");
        assert (service.change_game_launch_options (game, opaque, localconfig).result == SteamConfigurationMutationResult.FAILED);
        assert (read (localconfig) == "not VDF");
    }

    private void test_non_steam_launch_options_stage_and_reconcile_exactly () {
        var root = temporary_root (); string config; string localconfig;
        prepare_text_files (root, out config, out localconfig);
        var shortcut_path = Path.build_filename (root, "userdata", "1", "config", "shortcuts.vdf");
        create_shortcut_file (shortcut_path, 9, "OLD=1");
        var launcher = steam (root);
        var profile = new SteamProfile (launcher, "Fixture", "76561197960265729", Path.build_filename (root, "userdata", "1"));
        launcher.profile = profile;
        var game = new Games.Steam.non_steam (9, "Fixture shortcut", "OLD=1", "Default", launcher);
        var backend = new SessionFixture (); var target = launcher.get_steam_restart_target (); set_running (backend, target);
        SteamRestartManager manager; var service = service_for (root, backend, out manager);
        var opaque = "PROTON_LOG=1 \"two words\" %command%";
        var before = read (shortcut_path);

        var outcome = service.change_game_launch_options (game, opaque, localconfig);
        assert (outcome.result == SteamConfigurationMutationResult.STAGED);
        assert (manager.pending_count () == 1);
        assert (read (shortcut_path) == before);
        backend.native_query = new NativeProcessQuery (true);
        assert (service.reconcile_target (target).result == SteamConfigurationMutationResult.CHANGED);
        try {
            assert (ProtonPlus.Utils.VDF.Shortcuts.load (shortcut_path).get_shortcut_by_appid (9).LaunchOptions
                == opaque.replace ("\"", "\\\""));
        } catch (Error e) {
            assert_not_reached ();
        }
    }

    private void test_custom_wrapper_round_trip () {
        var root = temporary_root ();
        string config, localconfig;
        prepare_text_files (root, out config, out localconfig);
        var userdata = Path.build_filename (root, "userdata", "1");
        var shortcut_path = Path.build_filename (userdata, "config", "shortcuts.vdf");
        create_shortcut_file (shortcut_path, 9, "--shortcut");
        var launcher = steam (root);
        launcher.profile = new SteamProfile (launcher, "Fixture", "76561197960265729", userdata);
        var game = new Games.Steam (42, "Fixture", "Fixture", 0, root, launcher);
        var shortcut = new Games.Steam.non_steam (9, "Fixture shortcut", "--shortcut", "Default", launcher);
        var target = launcher.get_steam_restart_target ();
        var backend = new SessionFixture ();
        set_running (backend, target);
        SteamRestartManager manager;
        var service = service_for (root, backend, out manager);

        var path = "\"/tmp/Goverlay Config/bgmod\"";
        var writer = new LaunchCommandWriter ();
        var before = "LOCAL_SETTING='with spaces'";
        var after = "LOCAL_SETTING=argument";
        var selections = new LaunchCommandSelection[] {
            new LaunchCommandSelection ("custom-wrapper", { path }, "", {}, true),
            new LaunchCommandSelection ("custom-environment-variables", { before }, "", {}, true),
            new LaunchCommandSelection ("custom-game-arguments", { after }, "", {}, true),
            new LaunchCommandSelection ("launch-backend", {}, "gamescope"),
            new LaunchCommandSelection ("game-performance")
        };
        string[] changed = { "custom-wrapper", "custom-environment-variables", "custom-game-arguments",
            "launch-backend", "game-performance" };
        var capabilities = new LaunchCommandCapabilityContext ({
            LaunchOptionCapability.GAMESCOPE, LaunchOptionCapability.GAME_PERFORMANCE
        });
        var regular_write = writer.prepare_source ("", selections, changed, {}, capabilities);
        var shortcut_write = writer.prepare_source ("--shortcut", selections, changed, {}, capabilities,
            false, false, true, true);
        var prefix = before + " game-performance gamescope -- " + path + " %command%";
        assert (regular_write.launch_line == prefix + " " + after);
        assert (shortcut_write.launch_line == prefix + " --shortcut " + after);
        assert (service.change_game_launch_options (game, regular_write.launch_line, localconfig).result == SteamConfigurationMutationResult.STAGED);
        assert (service.change_game_launch_options (shortcut, shortcut_write.launch_line, localconfig).result == SteamConfigurationMutationResult.STAGED);
        assert (read (localconfig) == LOCALCONFIG);

        var restored = service_for (root, backend, out manager);
        var staged_profile = new SteamProfile (launcher, "Fixture", "76561197960265729", userdata);
        staged_profile.non_steam_games.append (shortcut);
        restored.overlay_profile_effective_state (staged_profile);
        assert (staged_profile.launch_options_hashtable.get (42) == regular_write.launch_line);
        assert (shortcut.launch_options == shortcut_write.launch_line);

        backend.native_query = new NativeProcessQuery (true);
        assert (restored.reconcile_target (target).result == SteamConfigurationMutationResult.CHANGED);
        var reloaded = new SteamProfile (launcher, "Fixture", "76561197960265729", userdata);
        var loop = new MainLoop ();
        reloaded.load_extra_data.begin ((object, result) => {
            assert (reloaded.load_extra_data.end (result));
            loop.quit ();
        });
        loop.run ();
        var parser = new LaunchCommandParser ();
        var paths = new string[] { reloaded.launch_options_hashtable.get (42), reloaded.non_steam_games.first ().data.launch_options };
        assert (paths[0] == regular_write.launch_line && paths[1] == shortcut_write.launch_line);
        foreach (var launch_line in paths) {
            var parsed = parser.parse (launch_line);
            assert (parsed.custom_wrapper_index == 4 && parsed.tokens[4].raw == path);
            assert (parsed.tokens[0].raw == before && parsed.get_custom_environment_indexes ().length == 1);
            assert (parsed.tokens[parsed.tokens.size - 1].raw == after);
        }
    }

    private void test_lsfg_vk_profile_round_trip () {
        var root = temporary_root ();
        string config, localconfig;
        prepare_text_files (root, out config, out localconfig);
        var userdata = Path.build_filename (root, "userdata", "1");
        var shortcut_path = Path.build_filename (userdata, "config", "shortcuts.vdf");
        create_shortcut_file (shortcut_path, 9, "--shortcut");
        var launcher = steam (root);
        launcher.profile = new SteamProfile (launcher, "Fixture", "76561197960265729", userdata);
        var game = new Games.Steam (42, "Fixture", "Fixture", 0, root, launcher);
        var shortcut = new Games.Steam.non_steam (9, "Fixture shortcut", "--shortcut", "Default", launcher);
        var target = launcher.get_steam_restart_target ();
        var backend = new SessionFixture ();
        set_running (backend, target);
        SteamRestartManager manager;
        var service = service_for (root, backend, out manager);

        var name = "  L’été 'profil' \"光\"  ";
        var writer = new LaunchCommandWriter ();
        var selections = new LaunchCommandSelection[] { new LaunchCommandSelection (LsfgVkOptions.PROFILE_ID, { name }) };
        var changed = new string[] { LsfgVkOptions.PROFILE_ID, LsfgVkOptions.DISABLE_ID };
        var context = new LaunchCommandCapabilityContext ();
        var regular_write = writer.prepare_source ("", selections, changed, {}, context);
        var shortcut_write = writer.prepare_source ("--shortcut", selections, changed, {}, context);
        assert (regular_write.writing_allowed && shortcut_write.writing_allowed);
        assert (shortcut_write.launch_line == regular_write.launch_line + " --shortcut");
        assert (service.change_game_launch_options (game, regular_write.launch_line, localconfig).result == SteamConfigurationMutationResult.STAGED);
        assert (service.change_game_launch_options (shortcut, shortcut_write.launch_line, localconfig).result == SteamConfigurationMutationResult.STAGED);
        assert (read (localconfig) == LOCALCONFIG);

        var restored = service_for (root, backend, out manager);
        var staged_profile = new SteamProfile (launcher, "Fixture", "76561197960265729", userdata);
        staged_profile.non_steam_games.append (shortcut);
        restored.overlay_profile_effective_state (staged_profile);
        assert (staged_profile.launch_options_hashtable.get (42) == regular_write.launch_line);
        assert (shortcut.launch_options == shortcut_write.launch_line);

        backend.native_query = new NativeProcessQuery (true);
        assert (restored.reconcile_target (target).result == SteamConfigurationMutationResult.CHANGED);
        var reloaded = new SteamProfile (launcher, "Fixture", "76561197960265729", userdata);
        var loop = new MainLoop ();
        reloaded.load_extra_data.begin ((object, result) => {
            assert (reloaded.load_extra_data.end (result));
            loop.quit ();
        });
        loop.run ();
        var parser = new LaunchCommandParser ();
        var paths = new string[] { reloaded.launch_options_hashtable.get (42), reloaded.non_steam_games.first ().data.launch_options };
        assert (paths[0] == regular_write.launch_line && paths[1] == shortcut_write.launch_line);
        foreach (var launch_line in paths) {
            var parsed = parser.parse (launch_line);
            assert (LsfgVkOptions.from_command (parsed).profile == name);
        }
    }

    private void test_persistence_failure_preserves_configuration_state () {
        var root = temporary_root (); string config; string localconfig;
        prepare_text_files (root, out config, out localconfig);
        var launcher = steam (root); var target = launcher.get_steam_restart_target ();
        var backend = new SessionFixture (); set_running (backend, target);
        var store = new FailingStateStore (Path.build_filename (root, "restart-state.json"));
        store.fail_saves = true;
        SteamRestartManager manager;
        var service = service_for (root, backend, out manager, null, store);
        var game = new Games.Steam (42, "Fixture", "Fixture", 0, root, launcher);
        var baseline = read (config);

        assert (service.change_game_compatibility_tool (game, "proton-b").result
            == SteamConfigurationMutationResult.PERSISTENCE_FAILED);
        assert (manager.pending_count () == 0);
        assert (read (config) == baseline);

        store.fail_saves = false;
        assert (service.change_game_compatibility_tool (game, "proton-b").result
            == SteamConfigurationMutationResult.STAGED);
        backend.native_query = new NativeProcessQuery (true);
        assert (service.reconcile_target (target).result == SteamConfigurationMutationResult.CHANGED);
        store.fail_saves = true;
        assert (!service.verify_target_after_session (target));
        assert (manager.pending_count () == 1);
        assert (manager.get_pending_changes ().get (0).receipt.configuration_intent.desired == "proton-b");
    }

    private void test_all_persisted_intents_overlay_after_service_reload () {
        var root = temporary_root (); string config; string localconfig;
        prepare_text_files (root, out config, out localconfig);
        var shortcut_path = Path.build_filename (root, "userdata", "1", "config", "shortcuts.vdf");
        create_shortcut_file (shortcut_path, 9, "OLD=1");
        var launcher = steam (root);
        var profile = new SteamProfile (launcher, "Fixture", "76561197960265729",
            Path.build_filename (root, "userdata", "1"));
        launcher.profile = profile;
        var target = launcher.get_steam_restart_target ();
        var backend = new SessionFixture (); set_running (backend, target);
        SteamRestartManager manager; var service = service_for (root, backend, out manager);
        var game = new Games.Steam (42, "Fixture", "Fixture", 0, root, launcher);
        var non_steam = new Games.Steam.non_steam (9, "Fixture shortcut", "OLD=1", "Default", launcher);
        var normal_options = "PROTON_LOG=1 \"ordinary value\" %command%";
        var shortcut_options = "PROTON_LOG=1 \"shortcut value\" %command%";
        var config_before = read (config); var localconfig_before = read (localconfig);

        assert (service.change_default_compatibility_tool (launcher, "proton-b").result
            == SteamConfigurationMutationResult.STAGED);
        assert (service.change_game_launch_options (game, normal_options, localconfig).result
            == SteamConfigurationMutationResult.STAGED);
        assert (service.change_game_launch_options (non_steam, shortcut_options, localconfig).result
            == SteamConfigurationMutationResult.STAGED);
        assert (run_shortcut_install (service, profile).result == SteamConfigurationMutationResult.STAGED);
        assert (manager.pending_count () == 4);

        var restored_backend = new SessionFixture (); set_running (restored_backend, target);
        SteamRestartManager restored_manager;
        var restored = service_for (root, restored_backend, out restored_manager);
        var restored_launcher = steam (root);
        restored_launcher.compatibility_tool_hashtable = new HashTable<uint, string> (null, null);
        var restored_profile = new SteamProfile (restored_launcher, "Fixture", "76561197960265729",
            Path.build_filename (root, "userdata", "1"));
        restored_launcher.profile = restored_profile;
        restored_profile.launch_options_hashtable = new HashTable<uint, string> (null, null);
        restored_profile.non_steam_games = new List<Games.Steam> ();
        var restored_non_steam = new Games.Steam.non_steam (9, "Fixture shortcut", "OLD=1", "Default", restored_launcher);
        restored_profile.non_steam_games.append (restored_non_steam);

        restored.overlay_launcher_effective_state (restored_launcher);
        restored.overlay_profile_effective_state (restored_profile);
        assert (restored_manager.pending_count () == 4);
        assert (restored_launcher.compatibility_tool_hashtable.get (0) == "proton-b");
        assert (restored_profile.launch_options_hashtable.get (42) == normal_options);
        assert (restored_non_steam.launch_options == shortcut_options);
        assert (restored.protonplus_shortcut_is_effectively_installed (restored_profile));
        assert (read (config) == config_before);
        assert (read (localconfig) == localconfig_before);
    }

    private void test_reopened_manager_applies_after_manual_stop_and_verifies_new_session () {
        var root = temporary_root (); string config; string localconfig;
        prepare_text_files (root, out config, out localconfig);
        var launcher = steam (root); var target = launcher.get_steam_restart_target ();
        var backend = new SessionFixture (); set_running (backend, target);
        SteamRestartManager manager; var service = service_for (root, backend, out manager);
        var game = new Games.Steam (42, "Fixture", "Fixture", 0, root, launcher);
        assert (service.change_game_compatibility_tool (game, "proton-b").result
            == SteamConfigurationMutationResult.STAGED);

        SteamRestartManager reopened_manager;
        service_for (root, backend, out reopened_manager);
        assert (reopened_manager.pending_count () == 1);
        backend.native_query = new NativeProcessQuery (true);
        reopened_manager.reconcile_target (target);
        assert (read (config).contains ("proton-b"));
        assert (reopened_manager.pending_count () == 1);

        var processes = new Gee.ArrayList<SteamProcessRecord> ();
        processes.add (new SteamProcessRecord (102, Path.build_filename (target.data_root, "steam"),
            target.data_root, 200));
        backend.native_query = new NativeProcessQuery (true, processes);
        reopened_manager.reconcile_target (target);
        assert (reopened_manager.pending_count () == 0);
    }

    private void test_effective_state_survives_service_reload_without_writing_disk () {
        var root = temporary_root (); string config; string localconfig;
        prepare_text_files (root, out config, out localconfig);
        var launcher = steam (root); var backend = new SessionFixture (); var target = launcher.get_steam_restart_target ();
        SteamRestartManager manager; var service = service_for (root, backend, out manager);
        assert (service.change_default_compatibility_tool (launcher, "proton-a").result == SteamConfigurationMutationResult.CHANGED);
        set_running (backend, target);
        assert (service.change_default_compatibility_tool (launcher, "proton-b").result == SteamConfigurationMutationResult.STAGED);
        var on_disk = read (config);

        var restored_backend = new SessionFixture (); set_running (restored_backend, target);
        SteamRestartManager restored_manager;
        var restored = service_for (root, restored_backend, out restored_manager);
        var reloaded_launcher = steam (root);
        reloaded_launcher.compatibility_tool_hashtable = new HashTable<uint, string> (null, null);
        restored.overlay_launcher_effective_state (reloaded_launcher);
        assert (reloaded_launcher.compatibility_tool_hashtable.get (0) == "proton-b");
        assert (read (config) == on_disk);
        assert (restored.change_default_compatibility_tool (reloaded_launcher, "proton-a").result == SteamConfigurationMutationResult.UNCHANGED);
        assert (restored_manager.pending_count () == 0);
        assert (read (config) == on_disk);
    }

    private void test_game_mapping_removal_overlay_clears_explicit_runtime () {
        var root = temporary_root (); string config; string localconfig;
        prepare_text_files (root, out config, out localconfig);
        var launcher = steam (root); var backend = new SessionFixture (); var target = launcher.get_steam_restart_target ();
        SteamRestartManager manager; var service = service_for (root, backend, out manager);
        var game = new Games.Steam.non_steam (42, "Fixture shortcut", "", "Default", launcher);
        assert (service.change_game_compatibility_tool (game, "proton-b").result
            == SteamConfigurationMutationResult.CHANGED);

        set_running (backend, target);
        assert (service.change_game_compatibility_tool (game, "Default").result
            == SteamConfigurationMutationResult.STAGED);
        assert (manager.pending_count () == 1);

        var restored_backend = new SessionFixture (); set_running (restored_backend, target);
        SteamRestartManager restored_manager;
        var restored = service_for (root, restored_backend, out restored_manager);
        var restored_launcher = steam (root);
        restored_launcher.compatibility_tools.clear ();
        restored_launcher.register_compatibility_tool (new CompatibilityTool (
            "Fixture Proton", "proton-b", "/tools/proton-b", CompatibilityToolRuntimeKind.PROTON
        ));
        restored_launcher.compatibility_tool_hashtable.set (42, "proton-b");
        restored_launcher.games = new List<Game> ();
        var restored_game = new Games.Steam.non_steam (
            42, "Fixture shortcut", "", "proton-b", restored_launcher
        );
        restored_launcher.games.append (restored_game);
        assert (!restored_game.is_native);

        restored.overlay_launcher_effective_state (restored_launcher);
        assert (restored_manager.pending_count () == 1);
        assert (!restored_launcher.has_explicit_compatibility_tool_mapping (42));
        assert (restored_game.compatibility_tool == "Default");
        assert (restored_game.is_native);
    }

    private void test_shortcut_presence_is_host_independent_and_coalesces () {
        var root = temporary_root (); string config; string localconfig;
        prepare_text_files (root, out config, out localconfig);
        var launcher = steam (root);
        var profile = new SteamProfile (launcher, "Fixture", "76561197960265729", Path.build_filename (root, "userdata", "1"));
        launcher.profile = profile;
        var backend = new SessionFixture (); var target = launcher.get_steam_restart_target (); set_running (backend, target);
        var shortcuts = new ShortcutFixture (); SteamRestartManager manager;
        var service = service_for (root, backend, out manager, shortcuts);
        assert (run_shortcut_install (service, profile).result == SteamConfigurationMutationResult.STAGED);
        assert (run_shortcut_install (service, profile).result == SteamConfigurationMutationResult.UNCHANGED);
        assert (manager.pending_count () == 1);
        assert (run_shortcut_remove (service, profile).result == SteamConfigurationMutationResult.UNCHANGED);
        assert (manager.pending_count () == 0);
        assert (!FileUtils.test (Path.build_filename (profile.userdata_path, "config", "shortcuts.vdf"), FileTest.EXISTS));
        backend.native_query = new NativeProcessQuery (true);
        shortcuts.install_result = false;
        assert (run_shortcut_install (service, profile).result == SteamConfigurationMutationResult.FAILED);
        assert (shortcuts.installs == 1);
        assert (!FileUtils.test (Path.build_filename (profile.userdata_path, "config", "shortcuts.vdf"), FileTest.EXISTS));
        shortcuts.install_result = true;
        assert (run_shortcut_install (service, profile).result == SteamConfigurationMutationResult.CHANGED);
        assert (shortcuts.installs == 2);
        assert (service.protonplus_shortcut_is_effectively_installed (profile));
        assert (run_shortcut_remove (service, profile).result == SteamConfigurationMutationResult.CHANGED);
        assert (shortcuts.removals == 1);
        assert (!service.protonplus_shortcut_is_effectively_installed (profile));
    }

    private void test_staged_shortcut_creates_missing_file () {
        var root = temporary_root ();
        string config, localconfig;
        prepare_text_files (root, out config, out localconfig);
        var launcher = steam (root);
        var userdata = Path.build_filename (root, "userdata", "1");
        var path = Path.build_filename (userdata, "config", "shortcuts.vdf");
        var profile = new SteamProfile (launcher, "Fixture", "76561197960265729", userdata);
        var target = launcher.get_steam_restart_target ();
        var backend = new SessionFixture ();
        set_running (backend, target);
        var shortcuts = new ShortcutFixture ();
        SteamRestartManager manager;
        var service = service_for (root, backend, out manager, shortcuts);
        assert (run_shortcut_install (service, profile).result == SteamConfigurationMutationResult.STAGED);
        assert (!FileUtils.test (path, FileTest.EXISTS));

        backend.native_query = new NativeProcessQuery (true);
        assert (service.reconcile_target (target).result == SteamConfigurationMutationResult.CHANGED);
        assert (FileUtils.test (path, FileTest.IS_REGULAR));
        assert (shortcuts.installs == 1);
        assert (service.verify_target_after_session (target));

        set_running (backend, target);
        assert (run_shortcut_remove (service, profile).result == SteamConfigurationMutationResult.STAGED);
        backend.native_query = new NativeProcessQuery (true);
        assert (run_shortcut_install (service, profile).result == SteamConfigurationMutationResult.CHANGED);
        assert (shortcuts.removals == 0);
        assert (manager.pending_count () == 0);
        assert (service.protonplus_shortcut_is_effectively_installed (profile));
    }

    private void test_duplicate_shortcut_names_and_reloaded_clear () {
        var root = temporary_root ();
        string config, localconfig;
        prepare_text_files (root, out config, out localconfig);
        var userdata = Path.build_filename (root, "userdata", "1");
        var path = Path.build_filename (userdata, "config", "shortcuts.vdf");
        append_shortcut (path, 10, "--first", "/fixture/first");
        append_shortcut (path, 20, "--second", "/fixture/second");
        var launcher = steam (root);
        launcher.profile = new SteamProfile (launcher, "Fixture", "76561197960265729", userdata);
        var game = new Games.Steam.non_steam (10, "Fixture shortcut", "--first", "Default", launcher);
        var target = launcher.get_steam_restart_target ();
        var backend = new SessionFixture ();
        set_running (backend, target);
        SteamRestartManager manager;
        var service = service_for (root, backend, out manager);
        assert (service.change_game_launch_options (game, "--staged", localconfig).result
            == SteamConfigurationMutationResult.STAGED);

        service = service_for (root, backend, out manager);
        assert (service.change_game_launch_options (game, "", localconfig).result
            == SteamConfigurationMutationResult.STAGED);
        backend.native_query = new NativeProcessQuery (true);
        assert (service.reconcile_target (target).result == SteamConfigurationMutationResult.CHANGED);
        try {
            var shortcuts = ProtonPlus.Utils.VDF.Shortcuts.load (path);
            var first = shortcuts.get_shortcut_by_appid (10);
            var second = shortcuts.get_shortcut_by_appid (20);
            assert (first.AppID == 10 && first.Exe == "/fixture/first" && first.LaunchOptions == "");
            assert (second.AppID == 20 && second.Exe == "/fixture/second" && second.LaunchOptions == "--second");
        } catch (Error e) { assert_not_reached (); }
    }

    private void test_compact_vdf_edits () {
        var root = temporary_root ();
        string config, localconfig;
        prepare_text_files (root, out config, out localconfig);
        var launcher = steam (root);
        var game = new Games.Steam (42, "Fixture", "Fixture", 0, root, launcher);
        SteamRestartManager manager;
        var service = service_for (root, new SessionFixture (), out manager);
        var compact = "\"UserLocalConfigStore\" { \"Software\" { \"Valve\" { \"Steam\" { "
            + "\"apps\" { \"42\" { \"LaunchOptions\" \"--old\" \"LastPlayed\" \"12\" } } } } } }";
        write (localconfig, compact);
        assert (service.change_game_launch_options (game, "", localconfig).result == SteamConfigurationMutationResult.CHANGED);
        assert (read (localconfig) == compact.replace ("\"LaunchOptions\" \"--old\"", ""));
        assert (service.change_game_launch_options (game, "--new", localconfig).result == SteamConfigurationMutationResult.CHANGED);
        assert (service.change_game_launch_options (game, "--newer", localconfig).result == SteamConfigurationMutationResult.CHANGED);
        assert (read (localconfig).contains ("\"LastPlayed\" \"12\""));
        assert (read (localconfig).contains ("\"--newer\""));

        var malformed = compact.replace ("\"--old\"", "{ \"nested\" \"value\" }");
        write (localconfig, malformed);
        assert (service.change_game_launch_options (game, "--new", localconfig).result == SteamConfigurationMutationResult.FAILED);
        assert (read (localconfig) == malformed);
    }

    private void test_steam_stops_during_staging () {
        var root = temporary_root ();
        string config, localconfig;
        prepare_text_files (root, out config, out localconfig);
        var launcher = steam (root);
        var target = launcher.get_steam_restart_target ();
        var backend = new SessionFixture ();
        set_running (backend, target);
        SteamRestartManager manager;
        var service = service_for (root, backend, out manager);
        var game = new Games.Steam (42, "Fixture", "Fixture", 0, root, launcher);
        backend.next_native_query = new NativeProcessQuery (true);
        assert (service.change_game_launch_options (game, "--staged", localconfig).result
            == SteamConfigurationMutationResult.STAGED);
        assert (manager.pending_count () == 1);
        assert (read (localconfig) == LOCALCONFIG);
        assert (service.reconcile_target (target).result == SteamConfigurationMutationResult.CHANGED);
        assert (read (localconfig).contains ("--staged"));

        assert (service.verify_target_after_session (target));
        assert (service.change_game_launch_options (game, "", localconfig).accepted);
        set_running (backend, target);
        assert (service.change_game_launch_options (game, "--temporary", localconfig).accepted);
        assert (service.change_game_launch_options (game, "", localconfig).result
            == SteamConfigurationMutationResult.UNCHANGED);
        assert (manager.pending_count () == 0);
    }

    private SteamConfigurationMutation run_shortcut_install (SteamConfigurationService service, SteamProfile profile) {
        var loop = new MainLoop (); SteamConfigurationMutation? result = null;
        service.install_protonplus_shortcut.begin (profile, (obj, response) => { result = service.install_protonplus_shortcut.end (response); loop.quit (); });
        loop.run (); return (!) result;
    }

    private SteamConfigurationMutation run_shortcut_remove (SteamConfigurationService service, SteamProfile profile) {
        var loop = new MainLoop (); SteamConfigurationMutation? result = null;
        service.remove_protonplus_shortcut.begin (profile, (obj, response) => { result = service.remove_protonplus_shortcut.end (response); loop.quit (); });
        loop.run (); return (!) result;
    }

    private void test_tinkergame_reassignment_preserves_launch_options () {
        var root = temporary_root (); string config; string localconfig;
        prepare_text_files (root, out config, out localconfig);
        var launcher = steam (root);
        var backend = new SessionFixture ();
        SteamRestartManager manager;
        var service = service_for (root, backend, out manager);
        var game = new Games.Steam (42, "Fixture", "Fixture", 0, root, launcher);
        assert (service.change_game_compatibility_tool (game, "Proton-stl").result == SteamConfigurationMutationResult.CHANGED);
        var raw = "steamtinkerlaunch %command% 'steamtinkerlaunch quoted'";
        assert (service.change_game_launch_options (game, raw, localconfig).result == SteamConfigurationMutationResult.CHANGED);
        var original_launch = read (localconfig);
        set_running (backend, launcher.get_steam_restart_target ());
        assert (service.change_game_compatibility_tool (game, "Proton-tg").result == SteamConfigurationMutationResult.STAGED);
        assert (read (config).contains ("Proton-stl"));
        assert (!read (config).contains ("Proton-tg"));
        // Reload persisted intents, then reconcile only after confirmed stop.
        SteamRestartManager reloaded_manager;
        var reloaded = service_for (root, backend, out reloaded_manager);
        backend.native_query = new NativeProcessQuery (true);
        assert (reloaded.reconcile_target (launcher.get_steam_restart_target ()).result == SteamConfigurationMutationResult.CHANGED);
        assert (read (config).contains ("Proton-tg"));
        assert (!read (config).contains ("Proton-stl"));
        assert (read (localconfig) == original_launch);
        SteamChangeKind legacy_kind;
        assert (SteamChangeReceipt.try_kind_from_identifier ("steamtinkerlaunch-changed", out legacy_kind));
        assert (legacy_kind == SteamChangeKind.STEAMTINKERLAUNCH_CHANGED);
    }

    private void test_shared_lifecycle_preserves_pending_edits () {
        var root = temporary_root ();
        string config;
        string localconfig;
        prepare_text_files (root, out config, out localconfig);
        var backend = new SessionFixture ();
        var launcher = steam (root);
        set_running (backend, launcher.get_steam_restart_target ());
        var sessions = new SteamSessionService (backend);
        var state_path = Path.build_filename (root, "restart-state.json");
        var lifecycle = new SteamLifecycle (sessions, new SteamRestartStateStore (state_path));
        assert (lifecycle.restarts.is_observing);
        assert (SteamConfigurationService.instance == lifecycle.configuration);

        var game = new Games.Steam (42, "Fixture", "Fixture", 0, root, launcher);
        var before = read (localconfig);
        assert (lifecycle.configuration.change_game_launch_options (game,
            "TEST=1 %command%", localconfig).result == SteamConfigurationMutationResult.STAGED);
        assert (read (localconfig) == before);
        lifecycle.stop ();
        lifecycle.stop ();
        assert (!lifecycle.restarts.is_observing);
        assert (SteamConfigurationService.instance == null);

        var reopened = new SteamLifecycle (sessions, new SteamRestartStateStore (state_path));
        assert (reopened.restarts.get_pending_changes ().size == 1);
        assert (read (localconfig) == before);
        backend.native_query = new NativeProcessQuery (true);
        assert (reopened.configuration.reconcile_target (launcher.get_steam_restart_target ()).result
            == SteamConfigurationMutationResult.CHANGED);
        assert (read (localconfig).contains ("TEST=1 %command%"));
        reopened.stop ();
    }

    private void test_optiscaler_configuration_requires_stopped_and_current_options () {
        var root = temporary_root (); string config; string localconfig;
        prepare_text_files (root, out config, out localconfig);
        var launcher = steam (root);
        var target = launcher.get_steam_restart_target ();
        var backend = new SessionFixture ();
        SteamRestartManager manager;
        var service = service_for (root, backend, out manager);
        var game = new Games.Steam (42, "Fixture", "Fixture", 0, root, launcher);
        make_directory (game.installdir);
        write (Path.build_filename (game.installdir, ".protonplus-optiscaler"), "[install]\nformat=1\nphase=preparing\n");
        assert (service.change_game_launch_options (game, "PROTON_USE_OPTISCALER=1 %command%", localconfig).result
            == SteamConfigurationMutationResult.CONFLICT);
        assert (read (localconfig) == LOCALCONFIG);
        var desired = "WINEDLLOVERRIDES=dxgi=n,b %command% --flag";
        set_running (backend, target);
        try {
            service.stopped_game_launch_options (target, localconfig, 42, "", desired);
            assert_not_reached ();
        } catch (Error error) {
            assert (error is IOError.BUSY);
        }
        assert (read (localconfig) == LOCALCONFIG);
        assert (manager.get_pending_changes ().size == 0);
        backend.next_native_query = backend.native_query;
        backend.native_query = new NativeProcessQuery (true);
        try {
            service.stopped_game_launch_options (target, localconfig, 42, "", desired);
            assert_not_reached ();
        } catch (Error error) {
            assert (error is IOError.BUSY);
        }
        assert (read (localconfig) == LOCALCONFIG);
        backend.native_query = new NativeProcessQuery (true);
        try {
            service.stopped_game_launch_options (target, localconfig, 42, "", desired);
            assert (service.stopped_game_launch_options (target, localconfig, 42) == desired);
            try {
                service.stopped_game_launch_options (target, localconfig, 42, "", "stale");
                assert_not_reached ();
            } catch (Error error) {
                assert (error is IOError.BUSY);
            }
            service.stopped_game_launch_options (target, localconfig, 42, desired, "");
            assert (read (localconfig) == LOCALCONFIG);
        } catch (Error error) {
            Test.message (error.message);
            assert_not_reached ();
        }
    }

    private void test_optiscaler_shortcut_settings () {
        var root = temporary_root ();
        string config, localconfig;
        prepare_text_files (root, out config, out localconfig);
        var user = Path.build_filename (root, "userdata", "1");
        var shortcut_path = Path.build_filename (user, "config", "shortcuts.vdf");
        var executable = "/fixture/launch.sh";
        append_shortcut (shortcut_path, 9, "--old", executable);
        append_shortcut (shortcut_path, 10, "--keep", "/fixture/other.sh");
        var target = steam (root).get_steam_restart_target ();
        var backend = new SessionFixture ();
        SteamRestartManager manager;
        var service = service_for (root, backend, out manager);
        var desired = "WINEDLLOVERRIDES=\"dxgi=n,b\" %command% --old";
        set_running (backend, target);
        try {
            service.stopped_shortcut_launch_options (target, user, 9, executable, "", "--old", desired);
            assert_not_reached ();
        } catch (Error error) {
            assert (error is IOError.BUSY);
        }
        assert (manager.pending_count () == 0);
        backend.native_query = new NativeProcessQuery (true);
        try {
            try {
                service.stopped_shortcut_launch_options (target, user, 9, "/fixture/changed.sh", "", "--old", desired);
                assert_not_reached ();
            } catch (Error error) {
                assert (error is IOError.WRONG_ETAG);
            }
            service.stopped_shortcut_launch_options (target, user, 9, executable, "", "--old", desired);
            assert (service.stopped_shortcut_launch_options (target, user, 9, executable, "") == desired);
            var shortcuts = ProtonPlus.Utils.VDF.Shortcuts.load (shortcut_path);
            assert (shortcuts.get_launch_options (10) == "--keep");
            assert (shortcuts.get_shortcut_by_appid (9).Exe == executable);
            service.stopped_shortcut_launch_options (target, user, 9, executable, "", desired, "--old");
            assert (service.stopped_shortcut_launch_options (target, user, 9, executable, "") == "--old");
            assert (read (localconfig) == LOCALCONFIG);
        } catch (Error error) {
            Test.message (error.message);
            assert_not_reached ();
        }
    }

    private void test_competing_configuration_writes (bool binary, bool same_field, bool staged) {
        var root = temporary_root ();
        string config, localconfig;
        prepare_text_files (root, out config, out localconfig);
        var launcher = steam (root);
        var target = launcher.get_steam_restart_target ();
        var userdata = Path.build_filename (root, "userdata", "1");
        launcher.profile = new SteamProfile (launcher, "Fixture", "76561197960265729", userdata);
        var shortcuts_path = Path.build_filename (userdata, "config", "shortcuts.vdf");
        var backend = new SessionFixture ();
        SteamRestartManager manager;
        var service = service_for (root, backend, out manager);
        var game = binary
            ? new Games.Steam.non_steam (42, "Fixture", "--old", "Default", launcher)
            : new Games.Steam (42, "Fixture", "Fixture", 0, root, launcher);
        if (binary) {
            append_shortcut (shortcuts_path, 42, "--old", "/fixture/a");
            append_shortcut (shortcuts_path, 43, "--other", "/fixture/b");
        } else {
            write (localconfig, "\"UserLocalConfigStore\" { \"Software\" { \"Valve\" { \"Steam\" { \"apps\" { " +
                "\"42\" { \"LaunchOptions\" \"--old\" } \"43\" { \"LaunchOptions\" \"--other\" } } } } } }");
        }
        if (staged) {
            set_running (backend, target);
            assert (service.change_game_launch_options (game, "--requested", localconfig).result == SteamConfigurationMutationResult.STAGED);
            backend.native_query = new NativeProcessQuery (true);
        }
        backend.inspections_before_hook = 1;
        backend.inspection_hook = () => {
            if (binary) {
                try {
                    var fresh = ProtonPlus.Utils.VDF.Shortcuts.load (shortcuts_path);
                    assert (fresh.set_launch_options (same_field ? 42 : 43, "--competing-writer"));
                    fresh.save ();
                } catch (Error error) { assert_not_reached (); }
            } else {
                var content = read (localconfig);
                write (localconfig, content.replace (same_field ? "--old" : "--other", "--competing-writer"));
            }
        };
        var result = staged ? service.reconcile_target (target)
            : service.change_game_launch_options (game, "--requested", localconfig);
        assert (result.result == (same_field ? SteamConfigurationMutationResult.CONFLICT : SteamConfigurationMutationResult.CHANGED));
        if (binary) {
            try {
                var shortcuts = ProtonPlus.Utils.VDF.Shortcuts.load (shortcuts_path);
                assert (shortcuts.get_launch_options (42) == (same_field ? "--competing-writer" : "--requested"));
                assert (shortcuts.get_launch_options (43) == (same_field ? "--other" : "--competing-writer"));
            } catch (Error error) { assert_not_reached (); }
        } else {
            var content = read (localconfig);
            assert (content.contains ("--competing-writer"));
            assert (content.contains ("--requested") == !same_field);
        }
        assert (manager.pending_count () == (staged ? 1 : 0));
    }

    private LaunchCommandWriteRequest logging_edit (string expected) {
        return new LaunchCommandWriteRequest (new LaunchCommandParser ().parse (expected),
            { new LaunchCommandSelection ("proton-debug-log") }, { "proton-debug-log" },
            {}, new LaunchCommandCapabilityContext ({ LaunchOptionCapability.PROTON }));
    }

    private void test_stale_launch_editor_sources () {
        var root = temporary_root ();
        string config, localconfig;
        prepare_text_files (root, out config, out localconfig);
        var launcher = steam (root);
        var first = new Games.Steam (42, "First game", "First", 0, root, launcher);
        var second = new Games.Steam (43, "Second game", "Second", 0, root, launcher);
        var backend = new SessionFixture ();
        SteamRestartManager manager;
        var service = service_for (root, backend, out manager);
        write (localconfig, "\"UserLocalConfigStore\" { \"Software\" { \"Valve\" { \"Steam\" { \"apps\" { " +
            "\"42\" {} \"43\" {} } } } } }");
        var first_source = "%command% --first --first";
        var second_source = "OTHER='quoted space' %command% --second";
        assert (service.change_game_launch_options (first, first_source, localconfig).accepted);
        assert (service.change_game_launch_options (second, second_source, localconfig).accepted);
        var first_edit = logging_edit (first_source);
        var second_edit = logging_edit (second_source);
        var newer_first = "EXTRA='raw value' mangohud " + first_source;
        assert (service.change_game_launch_options (first, newer_first, localconfig).accepted);

        string effective;
        var rebased = new LaunchCommandWriter ().prepare_against_current (first_edit, newer_first);
        assert (rebased != null);
        if (!rebased.writing_allowed) {
            foreach (var diagnostic in rebased.writer_diagnostics)
                Test.message (diagnostic);
            foreach (var diagnostic in rebased.composition_diagnostics)
                Test.message (diagnostic.message);
        }
        assert (rebased.writing_allowed);
        var applied = service.apply_launch_command (first, first_edit, localconfig, out effective);
        if (!applied.accepted)
            Test.message (applied.error ?? "No Steam configuration error reported");
        assert (applied.result == SteamConfigurationMutationResult.CHANGED);
        assert (effective.contains ("EXTRA='raw value'") && effective.contains ("PROTON_LOG=1"));
        assert (effective.has_suffix ("mangohud %command% --first --first"));
        assert (service.apply_launch_command (second, second_edit, localconfig, out effective).result ==
            SteamConfigurationMutationResult.CHANGED);
        assert (effective.contains ("OTHER='quoted space'") && effective.contains ("PROTON_LOG=1"));
        assert (effective.has_suffix ("%command% --second"));

        var before_clear = read (localconfig);
        var clear = new LaunchCommandWriteRequest (new LaunchCommandParser ().parse (first_source), {}, {},
            {}, null, true);
        assert (service.apply_launch_command (first, clear, localconfig, out effective).result ==
            SteamConfigurationMutationResult.CONFLICT);
        assert (read (localconfig) == before_clear);
        assert (service.apply_launch_command (first, first_edit, localconfig, out effective).result ==
            SteamConfigurationMutationResult.CONFLICT);
    }

    private void test_stale_launch_editor_against_pending () {
        var root = temporary_root ();
        string config, localconfig;
        prepare_text_files (root, out config, out localconfig);
        var launcher = steam (root);
        var target = launcher.get_steam_restart_target ();
        var game = new Games.Steam (42, "Fixture", "Fixture", 0, root, launcher);
        var backend = new SessionFixture ();
        set_running (backend, target);
        SteamRestartManager manager;
        var service = service_for (root, backend, out manager);

        var edit = logging_edit ("");
        assert (service.change_game_launch_options (game, "NEW='raw value' %command% --keep", localconfig).result ==
            SteamConfigurationMutationResult.STAGED);
        string effective;
        assert (service.apply_launch_command (game, edit, localconfig, out effective).result ==
            SteamConfigurationMutationResult.STAGED);
        assert (effective.contains ("NEW='raw value'") && effective.contains ("PROTON_LOG=1"));
        assert (effective.has_suffix ("%command% --keep"));
        var clear = new LaunchCommandWriteRequest (new LaunchCommandParser ().parse (""), {}, {}, {}, null, true);
        assert (service.apply_launch_command (game, clear, localconfig, out effective).result ==
            SteamConfigurationMutationResult.CONFLICT);
        assert (read (localconfig) == LOCALCONFIG);
        assert (manager.pending_count () == 1);
        assert (manager.get_pending_changes ()[0].receipt.configuration_intent.desired.contains ("--keep"));
    }

    private void test_periodic_reconciliation_requires_confirmed_stop () {
        var root = temporary_root ();
        string config, localconfig;
        prepare_text_files (root, out config, out localconfig);
        var launcher = steam (root);
        var target = launcher.get_steam_restart_target ();
        var game = new Games.Steam (42, "Fixture", "Fixture", 0, root, launcher);
        var backend = new SessionFixture ();
        set_running (backend, target);
        var sessions = new SteamSessionService (backend);
        var manager = new SteamRestartManager (sessions,
            new SteamRestartStateStore (Path.build_filename (root, "restart-state.json")));
        var service = new SteamConfigurationService (sessions, manager);
        manager.configure_configuration_reconciler (service);
        assert (service.change_game_launch_options (game, "--staged", localconfig).result ==
            SteamConfigurationMutationResult.STAGED);
        manager.start_observation ();
        var loop = new MainLoop ();
        foreach (var query in new NativeProcessQuery[] {
            backend.native_query, new NativeProcessQuery (false, null, "Fixture unavailable"),
            new NativeProcessQuery (true)
        }) {
            backend.native_query = query;
            sessions.poll_monitored_async.begin ((obj, result) => {
                sessions.poll_monitored_async.end (result);
                loop.quit ();
            });
            loop.run ();
            assert (read (localconfig).contains ("--staged") == (query.available && query.processes.is_empty));
        }
        manager.stop_observation ();
    }

    public void register_tests () {
        Test.add_func ("/steam-configuration/periodic-reconciliation-requires-confirmed-stop", test_periodic_reconciliation_requires_confirmed_stop);
        Test.add_func ("/steam-configuration/stale-launch-editor-sources", test_stale_launch_editor_sources);
        Test.add_func ("/steam-configuration/stale-launch-editor-pending", test_stale_launch_editor_against_pending);
        Test.add_func ("/steam-configuration/optiscaler-shortcut-settings", test_optiscaler_shortcut_settings);
        Test.add_func ("/steam-configuration/optiscaler-requires-stopped-and-current", test_optiscaler_configuration_requires_stopped_and_current_options);
        Test.add_func ("/steam-configuration/shared-lifecycle-preserves-pending-edits", test_shared_lifecycle_preserves_pending_edits);
        Test.add_func ("/steam-configuration/tinkergame-reassignment-preserves-launch-options", test_tinkergame_reassignment_preserves_launch_options);
        Test.add_func ("/steam-configuration/stopped-edit-replaces-pending", test_stopped_edit_replaces_pending_configuration);
        Test.add_func ("/steam-configuration/stopped-edit-persistence-failure", test_stopped_edit_cleanup_persistence_failure);
        Test.add_func ("/steam-configuration/automatic-reconciliation-diagnostics", test_automatic_reconciliation_reports_failure);
        Test.add_func ("/steam-configuration/pending-changes-key-casing", test_pending_changes_survive_steam_key_casing);
        Test.add_func ("/steam-configuration/default-and-game-compatibility-lifecycle", test_default_and_game_compatibility_lifecycle);
        Test.add_func ("/steam-configuration/async-default-tool-preserves-staged-intent", test_async_default_tool_preserves_staged_intent);
        Test.add_func ("/steam-configuration/competing-text-unrelated", () => test_competing_configuration_writes (false, false, false));
        Test.add_func ("/steam-configuration/competing-text-targeted", () => test_competing_configuration_writes (false, true, true));
        Test.add_func ("/steam-configuration/competing-binary-unrelated", () => test_competing_configuration_writes (true, false, true));
        Test.add_func ("/steam-configuration/competing-binary-targeted", () => test_competing_configuration_writes (true, true, false));
        Test.add_func ("/steam-configuration/macos-tool-only-per-game", test_macos_tool_can_only_be_assigned_per_game);
        Test.add_func ("/steam-configuration/staged-reconciliation-and-conflict", test_staged_configuration_reconciles_or_detects_conflict);
        Test.add_func ("/steam-configuration/flatpak-root-alias-preserves-staged-configuration", test_flatpak_root_alias_preserves_staged_configuration);
        Test.add_func ("/steam-configuration/replaced-executable-keeps-changes-staged", test_replaced_executable_keeps_changes_staged);
        Test.add_func ("/steam-configuration/unconfirmed-states-never-apply", test_unconfirmed_states_never_apply_pending_configuration);
        Test.add_func ("/steam-configuration/missing-and-unconfigured-entry-points-do-not-write", test_missing_and_unconfigured_entry_points_do_not_write);
        Test.add_func ("/steam-configuration/launch-options-raw-values-and-absence", test_launch_options_preserve_raw_values_and_absence);
        Test.add_func ("/steam-configuration/non-steam-launch-options-stage-and-reconcile", test_non_steam_launch_options_stage_and_reconcile_exactly);
        Test.add_func ("/steam-configuration/custom-wrapper-round-trip", test_custom_wrapper_round_trip);
        Test.add_func ("/steam-configuration/lsfg-vk-profile-round-trip", test_lsfg_vk_profile_round_trip);
        Test.add_func ("/steam-configuration/persistence-failure-preserves-configuration-state", test_persistence_failure_preserves_configuration_state);
        Test.add_func ("/steam-configuration/all-persisted-intents-overlay-after-reload", test_all_persisted_intents_overlay_after_service_reload);
        Test.add_func ("/steam-configuration/reopened-manager-manual-stop-and-new-session", test_reopened_manager_applies_after_manual_stop_and_verifies_new_session);
        Test.add_func ("/steam-configuration/effective-state-reload-does-not-write", test_effective_state_survives_service_reload_without_writing_disk);
        Test.add_func ("/steam-configuration/game-mapping-removal-overlay-clears-explicit-runtime", test_game_mapping_removal_overlay_clears_explicit_runtime);
        Test.add_func ("/steam-configuration/shortcut-presence-host-independent", test_shortcut_presence_is_host_independent_and_coalesces);
        Test.add_func ("/steam-configuration/staged-shortcut-creates-missing-file", test_staged_shortcut_creates_missing_file);
        Test.add_func ("/steam-configuration/duplicate-shortcut-names-and-reloaded-clear", test_duplicate_shortcut_names_and_reloaded_clear);
        Test.add_func ("/steam-configuration/compact-vdf-edits", test_compact_vdf_edits);
        Test.add_func ("/steam-configuration/steam-stops-during-staging", test_steam_stops_during_staging);
    }
}
