namespace AppTests.SystemPathTest {
    using GLib;
    using ProtonPlus.Utils;

    private class FixtureComponentDetectionBackend : Object, ComponentDetectionBackend {
        public Gee.HashSet<string> commands = new Gee.HashSet<string> ();
        public Gee.HashMap<string, int> command_calls = new Gee.HashMap<string, int> ();
        public CommandResult flatpaks;
        public Gee.HashMap<string, string> manifests = new Gee.HashMap<string, string> ();
        public int flatpak_calls { get; private set; default = 0; }

        public FixtureComponentDetectionBackend (CommandResult flatpaks) {
            this.flatpaks = flatpaks;
        }

        public bool has_command (string name) {
            command_calls.set (name, command_calls.get (name) + 1);
            return commands.contains (name);
        }

        public bool has_vulkan_manifest (string relative_path, string? marker = null) {
            var manifest = manifests.get (relative_path);
            return manifest != null && (marker == null || manifest.contains (marker));
        }

        public CommandResult list_flatpaks () {
            flatpak_calls++;
            return flatpaks;
        }
    }

    public void register_tests () {
        Test.add_func ("/system/file-uri-escapes-special-characters", test_file_uri_escapes_special_characters);
        Test.add_func ("/system/flatpak-dependency/installed-branches", test_flatpak_installed_branches);
        Test.add_func ("/system/flatpak-dependency/exact-id", test_flatpak_exact_id);
        Test.add_func ("/system/flatpak-dependency/command-status", test_flatpak_command_status);
        Test.add_func ("/system/flatpak-launcher/runner-probes", test_flatpak_launcher_runner_probes);
        Test.add_func ("/system/components/native-command-detection", test_native_command_detection);
        Test.add_func ("/system/components/flatpak-host-command-detection", test_flatpak_host_command_detection);
        Test.add_func ("/system/components/flatpak-snapshot", test_flatpak_snapshot);
        Test.add_func ("/system/components/scopebuddy-alias", test_scopebuddy_alias);
    }

    private const string MANGOHUD_ID = "org.freedesktop.Platform.VulkanLayer.MangoHud";

    private bool has_dependency (string stdout, string stderr = "", int exit_status = 0) {
        var backend = new FixtureComponentDetectionBackend (
            new CommandResult (stdout, stderr, exit_status)
        );
        return new InstalledComponents (true, backend).has_flatpak (MANGOHUD_ID);
    }

    private void test_flatpak_installed_branches () {
        assert (!has_dependency (""));
        assert (has_dependency (MANGOHUD_ID + "\n"));
        // Different branches/installations can produce the same application ID.
        assert (has_dependency (MANGOHUD_ID + "\n" + MANGOHUD_ID + "\n"));
        assert (has_dependency ("com.valvesoftware.Steam\n" + MANGOHUD_ID));
    }

    private void test_flatpak_exact_id () {
        assert (!has_dependency ("com.valvesoftware.Steam\n"));
        assert (!has_dependency (MANGOHUD_ID + ".Locale\n"));
        assert (!has_dependency ("prefix." + MANGOHUD_ID + "\n"));
        var backend = new FixtureComponentDetectionBackend (new CommandResult ("\n", "", 0));
        assert (!new InstalledComponents (true, backend).has_flatpak (""));
    }

    private void test_flatpak_command_status () {
        assert (!has_dependency (MANGOHUD_ID + "\n", "localized failure", 1));
        assert (!has_dependency ("", "spawn failed", -1));
        assert (!has_dependency ("", MANGOHUD_ID));
        assert (has_dependency (MANGOHUD_ID + "\n", "warning: error: diagnostic"));
    }

    private void test_flatpak_launcher_runner_probes () {
        if (!Test.subprocess ()) {
            Test.trap_subprocess (null, 5000000, TestSubprocessFlags.DEFAULT);
            Test.trap_assert_passed ();
            return;
        }

        try {
            var root = DirUtils.make_tmp ("protonplus-flatpak-launcher-test-XXXXXX");
            var flatpak = Path.build_filename (root, "flatpak");
            var spawn = Path.build_filename (root, "flatpak-spawn");
            var instances = Path.build_filename (root, ".flatpak");
            var probe = Path.build_filename (instances, "101");
            var running = Path.build_filename (instances, "102");
            var snapshot = Path.build_filename (root, "snapshot");
            assert (DirUtils.create_with_parents (probe, 0700) == 0);
            assert (DirUtils.create_with_parents (running, 0700) == 0);

            var marker = "PROTONPLUS_READ_ONLY_RUNNER_PROBE=1";
            FileUtils.set_contents (Path.build_filename (probe, "info"), "[Environment]\n" + marker + "\n");
            FileUtils.set_contents (Path.build_filename (running, "info"),
                "[Application]\nname=com.valvesoftware.Steam\n[Instance]\ninstance-id=102\n" + marker +
                "\napp-path=/fixture/steam-runtime/app\noriginal-app-path=/fixture/steam-deployment/files\n");
            FileUtils.set_contents (flatpak, """#!/bin/sh
[ "$1" = ps ] || exit 2
case "$2" in
    --columns=instance,application|--columns=instance,application,pid,child-pid,runtime) ;;
    *) exit 2 ;;
esac
cat "$PROTONPLUS_TEST_FLATPAK_SNAPSHOT"
""");
            FileUtils.set_contents (spawn, """#!/bin/sh
[ "$1" = --host ] || exit 2
shift
exec "$@"
""");
            assert (Posix.chmod (flatpak, 0700) == 0 && Posix.chmod (spawn, 0700) == 0);
            Environment.set_variable ("PATH", root + ":" + Environment.get_variable ("PATH"), true);
            Environment.set_variable ("XDG_RUNTIME_DIR", root, true);
            Environment.set_variable ("PROTONPLUS_TEST_FLATPAK_SNAPSHOT", snapshot, true);

            var lutris = new ProtonPlus.Services.HostLutrisBackend ();
            var faugus = new ProtonPlus.Services.HostFaugusBackend ();
            foreach (var through_host in new bool[] { false, true }) {
                ProtonPlus.Globals.IS_FLATPAK = through_host;
                FileUtils.set_contents (snapshot, "101\tnet.lutris.Lutris\n104\tio.github.Faugus.faugus-launcher\n");
                assert (lutris.is_closed (true));
                assert (!faugus.is_closed (true));
                FileUtils.set_contents (snapshot, "101\tnet.lutris.Lutris\n102\tnet.lutris.Lutris\n");
                assert (!lutris.is_closed (true));
                FileUtils.set_contents (snapshot, "101\tio.github.Faugus.faugus-launcher\n");
                assert (faugus.is_closed (true));
                FileUtils.set_contents (snapshot, "103\tnet.lutris.Lutris\n");
                assert (!lutris.is_closed (true));

                FileUtils.set_contents (snapshot, "101\tcom.valvesoftware.Steam\t1001\t1002\tplatform\n" +
                    "102\tcom.valvesoftware.Steam\t2001\t2002\tplatform\n");
                var processes = ProtonPlus.Services.FlatpakProcessQuery.from_command_result (
                    ProtonPlus.Utils.System.query_flatpak_application_processes ());
                assert (processes.available && processes.processes.size == 1);
                assert (processes.processes[0].instance_id == "102");
                assert (processes.processes[0].app_path == "/fixture/steam-runtime/app");
                assert (processes.processes[0].original_app_path == "/fixture/steam-deployment/files");
                FileUtils.set_contents (snapshot, "101\tcom.valvesoftware.Steam\tbad\t1002\tplatform\n");
                processes = ProtonPlus.Services.FlatpakProcessQuery.from_command_result (
                    ProtonPlus.Utils.System.query_flatpak_application_processes ());
                assert (!processes.available);
            }
            FileUtils.unlink (snapshot);
            try {
                lutris.is_closed (true);
                assert_not_reached ();
            } catch (IOError.FAILED e) {
                assert (e.message != "");
            }

            FileUtils.unlink (Path.build_filename (probe, "info"));
            FileUtils.unlink (Path.build_filename (running, "info"));
            DirUtils.remove (probe);
            DirUtils.remove (running);
            DirUtils.remove (instances);
            FileUtils.unlink (flatpak);
            FileUtils.unlink (spawn);
            DirUtils.remove (root);
        } catch (Error e) {
            error ("%s", e.message);
        }
    }

    private void test_native_command_detection () {
        var backend = new FixtureComponentDetectionBackend (new CommandResult (MANGOHUD_ID, "", 0));
        backend.commands.add ("protontricks");
        backend.commands.add ("gamemoderun");
        backend.commands.add ("obs-gamecapture");
        backend.commands.add ("mangoapp");
        backend.commands.add ("scopebuddy");
        var components = new InstalledComponents (false, backend);

        assert (components.protontricks && components.gamemode && components.obs_gamecapture);
        assert (!components.obs_vkcapture && !components.amd_vulkan_switcher);
        backend.command_calls.clear ();
        backend.commands.remove ("obs-gamecapture");
        backend.manifests.set ("implicit_layer.d/obs_vkcapture_64.json", "");
        backend.manifests.set ("implicit_layer.d/amd_icd64.json", "VK_LAYER_AMD_switchable_graphics_64");
        var vulkan_components = new InstalledComponents (false, backend);
        assert (vulkan_components.obs_vkcapture && vulkan_components.amd_vulkan_switcher);
        assert (!vulkan_components.obs_gamecapture);
        assert (components.scopebuddy && components.scopebuddy_command == "scopebuddy"
            && !backend.command_calls.has_key ("scb"));
        assert (components.mangoapp);
        assert (!components.mangohud && !components.gamescope && !components.game_performance);
        assert (!components.vkbasalt && !components.has_flatpak (MANGOHUD_ID));
        assert (backend.flatpak_calls == 0);
        foreach (var calls in backend.command_calls.values)
            assert (calls == 1);
    }

    private void test_flatpak_host_command_detection () {
        if (!Test.subprocess ()) {
            Test.trap_subprocess (null, 5000000, TestSubprocessFlags.DEFAULT);
            Test.trap_assert_passed ();
            return;
        }

        // Exercise the real host probe with a fixture on the child's PATH.
        try {
            var root = DirUtils.make_tmp ("protonplus-host-command-test-XXXXXX");
            var spawn = Path.build_filename (root, "flatpak-spawn");
            FileUtils.set_contents (spawn, """#!/bin/sh
[ "$1" = --host ] && [ "$2" = which ] || exit 2
case "$3" in
    present) printf '/usr/bin/present\n'; printf 'host warning\n' >&2 ;;
    spawn-error) printf 'host command could not start\n' >&2; exit 1 ;;
    command-error) printf 'host command failed\n'; exit 1 ;;
esac
""");
            assert (Posix.chmod (spawn, 0700) == 0);
            Environment.set_variable ("PATH", root, true);
            ProtonPlus.Globals.IS_FLATPAK = true;
            var present = ProtonPlus.Utils.System.check_dependency_sync ("present");
            var found_after_spawn_error = ProtonPlus.Utils.System.check_dependency_sync ("spawn-error");
            var found_after_command_error = ProtonPlus.Utils.System.check_dependency_sync ("command-error");

            FileUtils.unlink (spawn);
            DirUtils.remove (root);
            assert (present);
            assert (!found_after_spawn_error);
            assert (!found_after_command_error);
        } catch (Error e) {
            error ("%s", e.message);
        }
    }

    private void test_flatpak_snapshot () {
        var backend = new FixtureComponentDetectionBackend (new CommandResult (
            MANGOHUD_ID + "\n" + MANGOHUD_ID + "\ncom.github.Matoking.protontricks\n" +
            "org.freedesktop.Platform.VulkanLayer.OBSVkCapture\n" +
            "com.obsproject.Studio.Plugin.OBSVkCapture\n", "", 0
        ));
        backend.commands.add ("gamescope");
        var components = new InstalledComponents (true, backend);
        assert (components.gamescope);
        assert (components.has_flatpak (MANGOHUD_ID));
        assert (components.has_flatpak ("com.github.Matoking.protontricks"));
        assert (components.has_flatpak ("org.freedesktop.Platform.VulkanLayer.OBSVkCapture"));
        assert (components.has_flatpak ("com.obsproject.Studio.Plugin.OBSVkCapture"));
        assert (!components.has_flatpak (MANGOHUD_ID + ".Locale"));
        assert (backend.flatpak_calls == 1);

        // Looking up several components reads the snapshot, never another host query.
        backend.flatpaks = new CommandResult ("", "", 0);
        backend.commands.clear ();
        assert (components.gamescope && components.has_flatpak (MANGOHUD_ID));
        assert (backend.flatpak_calls == 1);

        var failed = new FixtureComponentDetectionBackend (new CommandResult (MANGOHUD_ID, "failed", 1));
        failed.commands.add ("gamescope");
        var unavailable = new InstalledComponents (true, failed);
        assert (unavailable.gamescope && !unavailable.has_flatpak (MANGOHUD_ID));
        assert (failed.flatpak_calls == 1);
    }

    private void test_scopebuddy_alias () {
        var backend = new FixtureComponentDetectionBackend (new CommandResult ("", "", 0));
        backend.commands.add ("scb");
        var components = new InstalledComponents (false, backend);
        assert (components.scopebuddy && components.scopebuddy_command == "scb");
        assert (backend.command_calls.get ("scopebuddy") == 1);
        assert (backend.command_calls.get ("scb") == 1);
    }

    private void test_file_uri_escapes_special_characters () {
        var path = Path.build_filename (
            Environment.get_tmp_dir (), "ProtonPlus folder", "#100%", "café"
        );
        var uri = ProtonPlus.Utils.System.file_uri_for_path (path);

        assert (uri.has_prefix ("file://"));
        assert (uri.contains ("%20"));
        assert (uri.contains ("%23"));
        assert (uri.contains ("%25"));
        assert (uri.contains ("%C3%A9"));
        assert (File.new_for_uri (uri).get_path () == path);
    }
}
