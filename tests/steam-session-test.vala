namespace AppTests.SteamSessionTest {
    using GLib;
    using ProtonPlus.Models;
    using ProtonPlus.Models.Launchers;
    using ProtonPlus.Services;

    private class FakeBackend : Object, SteamSessionBackend {
        public NativeProcessQuery native_query = new NativeProcessQuery (true);
        public FlatpakProcessQuery flatpak_query = new FlatpakProcessQuery (true);
        public string? boot_id = "fixture-boot";
        public int64 now_usec = 100 * 1000 * 1000;
        public SteamDesktopEntry? desktop_entry = new SteamDesktopEntry ("steam.desktop", "/fixture/steam.desktop", true);
        public int native_calls = 0;
        public ulong native_delay_usec;
        public int flatpak_calls = 0;
        public bool gaming_mode = false;

        public string? get_boot_id () { return boot_id; }
        public int64 get_monotonic_time_usec () { return now_usec; }
        public int64 get_clock_ticks_per_second () { return 1000 * 1000; }
        public NativeProcessQuery query_native_processes () {
            native_calls++;
            if (native_delay_usec > 0)
                Thread.usleep (native_delay_usec);
            return native_query;
        }
        public FlatpakProcessQuery query_flatpak_processes () { flatpak_calls++; return flatpak_query; }
        public SteamDesktopEntry? find_desktop_entry (string? id) { return desktop_entry; }
        public bool is_steamos_gaming_mode () { return gaming_mode; }
    }

    public void register_tests () {
        Test.add_func ("/steam-session/target-identity-and-launcher-capability", test_target_identity_and_launcher_capability);
        Test.add_func ("/steam-session/proc-command-line-decoding", test_proc_command_line_decoding);
        Test.add_func ("/steam-session/companion-host-runtime-generation", test_companion_host_runtime_generation);
        Test.add_func ("/steam-session/companion-host-process-unavailable", test_companion_host_process_unavailable);
        Test.add_func ("/steam-session/native-stopped-running-and-starting", test_native_states);
        Test.add_func ("/steam-session/replaced-running-executable", test_replaced_running_executable);
        Test.add_func ("/steam-session/steamos-gaming-mode-detection", test_steamos_gaming_mode_detection);
        Test.add_func ("/steam-session/native-ambiguity-and-blocker-evidence", test_native_ambiguity_and_blockers);
        Test.add_func ("/steam-session/native-runtime-lifetime-client", test_native_runtime_lifetime_client);
        Test.add_func ("/steam-session/flatpak-exact-match-and-unavailable", test_flatpak_states);
        Test.add_func ("/steam-session/flatpak-runtime-only-rows", test_flatpak_runtime_only_rows);
        Test.add_func ("/steam-session/worker-poll-overlap-and-stop", test_worker_poll);
        Test.add_func ("/steam-session/generation-and-monitor-lifecycle", test_generation_and_monitor_lifecycle);
    }

    private string temporary_directory () {
        try {
            return DirUtils.make_tmp ("protonplus-steam-session-test-XXXXXX");
        } catch (FileError e) {
            critical ("Could not create temporary directory: %s", e.message);
            assert_not_reached ();
        }
    }

    private SteamRestartTarget native_target (string root) {
        return SteamRestartTarget.for_native (root);
    }

    private SteamProcessRecord anchor (string root, int pid = 42, int64 start = 1 * 1000 * 1000, string extra = "") {
        return new SteamProcessRecord (pid, Path.build_filename (root, "ubuntu12_32", "steam"),
                                       "%s %s".printf (root, extra), start);
    }

    private SteamProcessRecord runtime_anchor (string root, int pid, int64 start) {
        var executable = Path.build_filename (root, "steamrt64", "steam");
        return new SteamProcessRecord (pid, executable, "%s -srt-logger-opened".printf (executable), start);
    }

    private void test_proc_command_line_decoding () {
        var executable = "/fixture/Steam/steamrt64/steam";
        var argument = "-srt-logger-opened";
        var bytes = new uint8[executable.length + argument.length + 2];
        for (var index = 0; index < executable.length; index++)
            bytes[index] = executable.data[index];
        bytes[executable.length] = 0;
        for (var index = 0; index < argument.length; index++)
            bytes[executable.length + 1 + index] = argument.data[index];
        bytes[bytes.length - 1] = 0;

        var record = new SteamProcessRecord.from_proc (42, executable, bytes, 100);
        assert (record.command_line == "%s %s".printf (executable, argument));
    }

    private string companion_process_row (int pid, int started, string role) {
        var path = "/fixture/Steam/steamrt64/steam";
        var args = path + " -srt-logger-opened -gamepadui";
        return "%d\t%d\t%s\t%s\t%s\n".printf (pid, started,
            Base64.encode (path.data), Base64.encode (args.data), role);
    }

    private void test_companion_host_runtime_generation () {
        var target = native_target ("/fixture/Steam");
        var backend = new FakeBackend ();
        var service = new SteamSessionService (backend);
        var wrapper = companion_process_row (6030, 100, "wrapper");
        try {
            backend.native_query = NativeProcessQuery.from_companion_output (wrapper +
                companion_process_row (6253, 110, "client"));
            var before = service.inspect (target);
            assert (before.state == SteamSessionState.RUNNING && before.main_process_pid == 6253);
            assert (before.generation.start_time_ticks == 110);

            backend.native_query = NativeProcessQuery.from_companion_output (wrapper);
            var stopped = service.inspect (target);
            assert (stopped.state == SteamSessionState.STOPPED);
            assert (stopped.state_confidence == SteamEvidenceLevel.CONFIRMED);

            backend.native_query = NativeProcessQuery.from_companion_output (wrapper +
                companion_process_row (10096, 120, "client"));
            var after = service.inspect (target);
            assert (after.state == SteamSessionState.RUNNING && after.main_process_pid == 10096);
            assert (after.generation.start_time_ticks == 120);

            backend.native_query = NativeProcessQuery.from_companion_output ("");
            assert (service.inspect (target).state == SteamSessionState.STOPPED);
        } catch (Error error) {
            Test.fail_printf ("%s", error.message);
        }
    }

    private void test_companion_host_process_unavailable () {
        try {
            NativeProcessQuery.from_companion_output ("6253\t110\t!\t!\tclient\n");
            Test.fail ();
        } catch (IOError.INVALID_DATA error) {
            var backend = new FakeBackend ();
            backend.native_query = new NativeProcessQuery (false, null, error.message);
            var snapshot = new SteamSessionService (backend).inspect (native_target ("/fixture/Steam"));
            assert (snapshot.state == SteamSessionState.UNKNOWN);
            assert (snapshot.state_confidence == SteamEvidenceLevel.NONE);
        } catch (Error error) {
            Test.fail_printf ("%s", error.message);
        }
    }

    private void test_target_identity_and_launcher_capability () {
        var root = temporary_directory ();
        var steam_root = Path.build_filename (root, "Steam");
        assert (ProtonPlus.Utils.Filesystem.create_directory (steam_root));
        var spelling = Path.build_filename (root, "Steam", "..", "Steam");
        var direct = native_target (steam_root);
        var equivalent = native_target (spelling);
        assert (direct.id == equivalent.id);

        var link_path = Path.build_filename (root, "steam-link");
        assert (Posix.symlink (steam_root, link_path) == 0);
        assert (direct.id == native_target (link_path).id);
        assert (direct.id != native_target (Path.build_filename (root, "OtherSteam")).id);
        assert (direct.id != SteamRestartTarget.for_flatpak (Path.build_filename (root, "FlatpakSteam")).id);

        var steam = new ProtonPlus.Models.Launchers.Steam (Launcher.InstallationTypes.SYSTEM);
        steam.directory = steam_root;
        var steam_target = steam.get_steam_restart_target ();
        assert (steam_target != null);
        assert (((!) steam_target).id == direct.id);

        var faugus = new FaugusLauncher (
            Launcher.InstallationTypes.SYSTEM,
            Path.build_filename (root, "home"), root,
            Path.build_filename (root, "config"), Path.build_filename (root, "data"), Path.build_filename (root, "state")
        );
        var faugus_target = faugus.get_steam_restart_target ();
        assert (faugus_target != null);
        assert (((!) faugus_target).id == direct.id);
        var unrelated = new Launcher ("Other", Launcher.InstallationTypes.SYSTEM, "", {}, "other");
        assert (unrelated.get_steam_restart_target () == null);

        assert (FileUtils.remove (link_path) == 0);
        assert (DirUtils.remove (steam_root) == 0);
        assert (DirUtils.remove (root) == 0);
    }

    private void test_native_states () {
        var target = native_target ("/fixture/Steam");
        var backend = new FakeBackend ();
        var service = new SteamSessionService (backend);
        var stopped = service.inspect (target);
        assert (stopped.state == SteamSessionState.STOPPED);
        assert (!stopped.matching_process_found);
        assert (backend.native_calls == 1);

        var processes = new Gee.ArrayList<SteamProcessRecord> ();
        processes.add (anchor (target.data_root, 42, 1 * 1000 * 1000));
        backend.native_query = new NativeProcessQuery (true, processes);
        var running = service.inspect (target);
        assert (running.state == SteamSessionState.RUNNING);
        assert (running.main_process_pid == 42);
        assert (running.generation != null);
        assert (((!) running.generation).describe () == "fixture-boot:1000000:42");
        assert (running.relaunch.desktop_entry_path == "/fixture/steam.desktop");

        backend.now_usec = 6 * 1000 * 1000 - 1;
        processes.clear ();
        processes.add (anchor (target.data_root, 43, 1 * 1000 * 1000));
        var starting = service.inspect (target);
        assert (starting.state == SteamSessionState.STARTING);
        assert (starting.blockers.size == 1);

        backend.now_usec = 6 * 1000 * 1000;
        var stabilized = service.inspect (target);
        assert (stabilized.state == SteamSessionState.RUNNING);
        assert (stabilized.blockers.size == 0);

        processes.clear ();
        processes.add (anchor (target.data_root, 44, 1 * 1000 * 1000, "-update"));
        var updating = service.inspect (target);
        assert (updating.state == SteamSessionState.UPDATING);
    }

    private void test_replaced_running_executable () {
        var target = native_target ("/fixture/Steam");
        var backend = new FakeBackend ();
        var processes = new Gee.ArrayList<SteamProcessRecord> ();
        var executable = Path.build_filename (target.data_root, "steamrt64", "steam");
        processes.add (new SteamProcessRecord.from_proc (
            42, executable + " (deleted)", executable.data, 100));
        backend.native_query = new NativeProcessQuery (true, processes);
        var service = new SteamSessionService (backend);
        var observed = service.inspect (target);
        assert (observed.state == SteamSessionState.RUNNING);
        assert (observed.matching_executable_path == executable);
        assert (observed.generation != null);
        assert (((!) observed.generation).pid == 42);
        assert (((!) observed.generation).start_time_ticks == 100);

        /* A replaced executable belonging to another installation is not ours. */
        assert (service.inspect (native_target ("/fixture/OtherSteam")).state == SteamSessionState.STOPPED);
        processes.clear ();
        assert (service.inspect (target).state == SteamSessionState.STOPPED);
    }

    private void test_steamos_gaming_mode_detection () {
        var target = native_target ("/fixture/Steam");
        var backend = new FakeBackend ();
        var processes = new Gee.ArrayList<SteamProcessRecord> ();
        processes.add (anchor (target.data_root, 42, 1 * 1000 * 1000, "-gamepadui -steamos3 -steamdeck"));
        backend.native_query = new NativeProcessQuery (true, processes);
        var service = new SteamSessionService (backend);
        /* Steam's UI flags are also valid in ordinary desktop sessions; only
         * the session environment proves that a Gaming Mode handoff is safe. */
        assert (service.inspect (target).session_mode == SteamSessionMode.UNKNOWN);

        backend.gaming_mode = true;
        assert (service.inspect (target).session_mode == SteamSessionMode.STEAMOS_GAMING_MODE);

        processes.clear ();
        backend.native_query = new NativeProcessQuery (true);
        assert (service.inspect (target).session_mode == SteamSessionMode.STEAMOS_GAMING_MODE);
    }

    private void test_native_ambiguity_and_blockers () {
        var target = native_target ("/fixture/Steam");
        var backend = new FakeBackend ();
        var processes = new Gee.ArrayList<SteamProcessRecord> ();
        processes.add (anchor (target.data_root, 42));
        processes.add (anchor (target.data_root, 43));
        backend.native_query = new NativeProcessQuery (true, processes);
        var service = new SteamSessionService (backend);
        assert (service.inspect (target).state == SteamSessionState.UNKNOWN);

        /* Steam Runtime runs both a bootstrap and client process with this
         * exact invocation.  The earliest generation is a stable session
         * identity while unrelated duplicate anchors remain ambiguous. */
        processes.clear ();
        processes.add (runtime_anchor (target.data_root, 43, 101));
        processes.add (runtime_anchor (target.data_root, 42, 100));
        var runtime = service.inspect (target);
        assert (runtime.state == SteamSessionState.RUNNING);
        assert (runtime.main_process_pid == 42);
        assert (runtime.generation != null);
        assert (((!) runtime.generation).start_time_ticks == 100);
        assert (runtime.diagnostics.size == 2);

        processes.add (new SteamProcessRecord (44,
            Path.build_filename (target.data_root, "steamrt64", "steam"),
            "%s -child-update-ui -child-update-ui-socket 9 -srt-logger-opened".printf (
                Path.build_filename (target.data_root, "steamrt64", "steam")), 102));
        var updating = service.inspect (target);
        assert (updating.state == SteamSessionState.UPDATING);
        assert (updating.main_process_pid == 42);

        processes.clear ();
        processes.add (anchor (target.data_root));
        processes.add (new SteamProcessRecord (80, "/usr/bin/proton", target.data_root, 2 * 1000 * 1000));
        processes.add (new SteamProcessRecord (81, "/usr/bin/bash", "%s game.exe".printf (target.data_root), 2 * 1000 * 1000));
        var blocked = service.inspect (target);
        assert (blocked.state == SteamSessionState.RUNNING);
        assert (blocked.blockers.size == 2);
        assert (blocked.blockers[0].blocker == SteamSessionBlocker.GAME_OR_COMPATIBILITY_PROCESS);
        assert (blocked.blockers[0].confidence == SteamEvidenceLevel.CONFIRMED);

        backend.boot_id = null;
        assert (service.inspect (target).state == SteamSessionState.UNKNOWN);
    }

    private SteamProcessRecord lifetime_client (string executable, int parent_pid, string flag) {
        var bytes = new ByteArray ();
        foreach (var argument in new string[] { executable, flag, "-srt-logger-opened", "-forcedesktopscaling", "1.25" }) {
            bytes.append (argument.data);
            bytes.append ({ 0 });
        }
        return new SteamProcessRecord.from_proc (44, executable, bytes.data, 103, false, parent_pid);
    }

    private void test_native_runtime_lifetime_client () {
        var target = native_target ("/fixture/Steam");
        var executable = Path.build_filename (target.data_root, "steamrt64", "steam");
        var backend = new FakeBackend ();
        var processes = new Gee.ArrayList<SteamProcessRecord> ();
        processes.add (new SteamProcessRecord (42, executable,
            executable + " -srt-logger-opened -forcedesktopscaling 1.25", 100));
        processes.add (new SteamProcessRecord (43, "/fixture/pv-adverb", "pv-adverb", 102, 42));
        processes.add (lifetime_client (executable, 43, "-steam-lifetime-fd=3"));
        backend.native_query = new NativeProcessQuery (true, processes);
        var service = new SteamSessionService (backend);
        var running = service.inspect (target);
        assert (running.state == SteamSessionState.RUNNING && running.main_process_pid == 42);

        processes[2] = lifetime_client (executable, 99, "-steam-lifetime-fd=3");
        assert (service.inspect (target).state == SteamSessionState.UNKNOWN);
        processes[2] = lifetime_client (executable, 43, "-steam-lifetime-fd=unknown");
        assert (service.inspect (target).state == SteamSessionState.UNKNOWN);
    }

    private void test_flatpak_states () {
        var target = SteamRestartTarget.for_flatpak ("/fixture/FlatpakSteam");
        var backend = new FakeBackend ();
        var records = new Gee.ArrayList<FlatpakProcessRecord> ();
        records.add (new FlatpakProcessRecord ("wrong", "org.example.Other", 9, 10));
        backend.flatpak_query = new FlatpakProcessQuery (true, records);
        var service = new SteamSessionService (backend);
        assert (service.inspect (target).state == SteamSessionState.STOPPED);
        assert (backend.native_calls == 0);

        records.add (new FlatpakProcessRecord ("steam-instance", "com.valvesoftware.Steam", 20, 21));
        var running = service.inspect (target);
        assert (running.state == SteamSessionState.RUNNING);
        assert (running.main_process_pid == 21);
        assert (running.flatpak_instance_id == "steam-instance");

        backend.flatpak_query = new FlatpakProcessQuery (false, null, "flatpak ps unavailable");
        var unavailable = service.inspect (target);
        assert (unavailable.state == SteamSessionState.UNKNOWN);
        assert (unavailable.blockers[0].blocker == SteamSessionBlocker.UNKNOWN_PROCESS_STATE);
    }

    private void test_flatpak_runtime_only_rows () {
        var backend = new FakeBackend ();
        var service = new SteamSessionService (backend);
        var target = SteamRestartTarget.for_flatpak ("/fixture/FlatpakSteam");
        var runtime_row = "1000\t\t10\t11\torg.gnome.Platform\n";
        var steam_row = "2000\tcom.valvesoftware.Steam\t20\t21\torg.freedesktop.Platform\n";
        backend.flatpak_query = FlatpakProcessQuery.from_command_result (new ProtonPlus.Utils.CommandResult (
            runtime_row + steam_row, "", 0));
        assert (service.inspect (target).flatpak_instance_id == "2000");
        backend.flatpak_query = FlatpakProcessQuery.from_command_result (new ProtonPlus.Utils.CommandResult (
            runtime_row, "", 0));
        assert (service.inspect (target).state == SteamSessionState.STOPPED);
        backend.flatpak_query = FlatpakProcessQuery.from_command_result (new ProtonPlus.Utils.CommandResult (
            "3000\t\t30\t31\n", "", 0));
        assert (service.inspect (target).state == SteamSessionState.UNKNOWN);
    }

    private void test_worker_poll () {
        var backend = new FakeBackend ();
        backend.native_delay_usec = 80000;
        backend.native_query = new NativeProcessQuery (false, null, "Fixture unavailable");
        var service = new SteamSessionService (backend);
        service.watch_target (native_target ("/fixture/native"));
        service.watch_target (SteamRestartTarget.for_snap ("/fixture/snap"));
        service.watch_target (SteamRestartTarget.for_flatpak ("/fixture/flatpak"));
        var main_thread = Thread.self<void*> ();
        var emissions = 0;
        service.state_changed.connect ((target, snapshot) => {
            assert (Thread.self<void*> () == main_thread);
            if (target.installation_kind != SteamInstallationKind.FLATPAK) {
                assert (snapshot.state == SteamSessionState.UNKNOWN);
                assert (snapshot.state_confidence == SteamEvidenceLevel.NONE);
            } else {
                assert (snapshot.state == SteamSessionState.STOPPED);
                assert (snapshot.state_confidence == SteamEvidenceLevel.CONFIRMED);
            }
            emissions++;
        });
        service.start_monitoring ();
        var loop = new MainLoop ();
        var ran_while_polling = false;
        service.poll_monitored_async.begin ((obj, result) => {
            service.poll_monitored_async.end (result);
            loop.quit ();
        });
        Idle.add (() => {
            assert (emissions == 0);
            service.poll_monitored_async.begin ();
            ran_while_polling = true;
            return Source.REMOVE;
        });
        loop.run ();
        assert (ran_while_polling && emissions == 3);
        assert (backend.native_calls == 1 && backend.flatpak_calls == 1);

        service.poll_monitored_async.begin ((obj, result) => {
            service.poll_monitored_async.end (result);
            loop.quit ();
        });
        service.stop_monitoring ();
        service.start_monitoring ();
        service.poll_monitored_async.begin ();
        loop.run ();
        assert (emissions == 3);
        assert (backend.native_calls == 2 && backend.flatpak_calls == 2);
        service.stop_monitoring ();
    }

    private void test_generation_and_monitor_lifecycle () {
        var first = new SteamProcessGeneration (42, 100, "boot-a");
        var reused = new SteamProcessGeneration (42, 101, "boot-a");
        var rebooted = new SteamProcessGeneration (42, 100, "boot-b");
        assert (first.describe () != reused.describe ());
        assert (first.describe () != rebooted.describe ());

        var backend = new FakeBackend ();
        var service = new SteamSessionService (backend);
        var target = native_target ("/fixture/Steam");
        service.watch_target (target);
        var emissions = 0;
        SteamSessionState last_state = SteamSessionState.UNKNOWN;
        service.state_changed.connect ((changed_target, snapshot) => { emissions++; last_state = snapshot.state; });
        service.poll_monitored ();
        assert (emissions == 1);
        var processes = new Gee.ArrayList<SteamProcessRecord> ();
        processes.add (anchor (target.data_root));
        backend.native_query = new NativeProcessQuery (true, processes);
        service.poll_monitored ();
        processes.clear ();
        service.poll_monitored ();
        assert (last_state == SteamSessionState.SHUTTING_DOWN);
        service.start_monitoring ();
        assert (service.is_monitoring);
        service.stop_monitoring ();
        assert (!service.is_monitoring);
        assert (backend.native_calls == 3);
    }
}
