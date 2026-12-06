namespace AppTests.LsfgVkTest {
    using ProtonPlus.LaunchOptions;
    using ProtonPlus.Models;
    using ProtonPlus.Services;

    private const string PROFILE = "  Camille’s 'test' \"écran\"  ";

    private void modes_and_source_preservation () {
        var parser = new LaunchCommandParser ();
        var writer = new LaunchCommandWriter ();
        var context = new LaunchCommandCapabilityContext ();
        var source = "OTHER=\"keep this\" LSFGVK_PROFILE='old value' DISABLE_LSFGVK=0 LSFGVK_CONFIG='custom config' LSFGVK_ENV=1 LSFG_MULTIPLIER=3 /tmp/wrapper %command% --x --x";
        var saved = LsfgVkOptions.from_command (parser.parse (source));
        assert (saved.mode == LsfgVkMode.DISABLED && saved.disable == "0" && saved.profile == "old value");
        assert (saved.custom_environment);
        assert (LsfgVkOptions.from_command (parser.parse ("DISABLE_LSFGVK= %command%")).mode == LsfgVkMode.DISABLED);
        var normal = writer.prepare_source (source, { new LaunchCommandSelection ("desktop-game-profile") },
            { "desktop-game-profile" }, {}, context);
        assert (normal.writing_allowed && normal.launch_line.replace (" SteamDeck=0", "") == source);

        string[] ids = { LsfgVkOptions.PROFILE_ID, LsfgVkOptions.DISABLE_ID };
        var automatic = writer.prepare_source (source, {}, ids, {}, context);
        assert (automatic.writing_allowed && automatic.launch_line ==
            source.replace (" LSFGVK_PROFILE='old value' DISABLE_LSFGVK=0", ""));
        var forced = writer.prepare_source (source, {
            new LaunchCommandSelection (LsfgVkOptions.PROFILE_ID, { PROFILE })
        }, ids, {}, context);
        assert (forced.writing_allowed);
        var result = LsfgVkOptions.from_command (parser.parse (forced.launch_line));
        assert (result.mode == LsfgVkMode.PROFILE && result.profile == PROFILE && result.disable == null);
        var disabled = writer.prepare_source (forced.launch_line, {
            new LaunchCommandSelection (LsfgVkOptions.DISABLE_ID, { "1" })
        }, ids, {}, context);
        result = LsfgVkOptions.from_command (parser.parse (disabled.launch_line));
        assert (result.mode == LsfgVkMode.DISABLED && result.disable == "1" && result.profile == null);

        var batch = new Gee.ArrayList<LsfgVkOptions> ();
        batch.add (saved);
        batch.add (LsfgVkOptions.from_command (parser.parse (automatic.launch_line)));
        assert (LsfgVkOptions.shared_mode (batch) == LsfgVkMode.MIXED);
        assert (writer.prepare_source (automatic.launch_line, {}, ids).launch_line == automatic.launch_line);
        assert (!writer.prepare_source ("LSFGVK_PROFILE=one LSFGVK_PROFILE=two %command%", {}, ids).writing_allowed);
        assert (!writer.prepare_source ("LSFGVK_PROFILE=$(cat example) %command%", {}, ids).writing_allowed);

        foreach (var invalid in new string[] { "", "  ", "\u00a0", "first\nsecond", "first\rsecond", "first\u2028second" }) {
            assert (!LsfgVkOptions.valid_profile (invalid));
            assert (!writer.prepare_source ("", { new LaunchCommandSelection (LsfgVkOptions.PROFILE_ID, { invalid }) },
                { LsfgVkOptions.PROFILE_ID }, {}, context).writing_allowed);
        }
    }

    private class SetupFixture : Object, LsfgVkProbeBackend {
        public string? evidence;
        public string[] command = {};

        public async string? inspect (string[] argv, Cancellable cancellable) {
            command = argv;
            return evidence;
        }
    }

    private LsfgVkSetup inspect (LsfgVkSetupProbe probe, Launcher launcher, bool through_host) {
        var loop = new MainLoop ();
        LsfgVkSetup? setup = null;
        probe.inspect.begin (launcher, through_host, new Cancellable (), (obj, result) => {
            setup = probe.inspect.end (result);
            loop.quit ();
        });
        if (setup == null)
            loop.run ();
        return (!) setup;
    }

    private void launcher_setup () {
        var fixture = new SetupFixture ();
        var probe = new LsfgVkSetupProbe (fixture);
        var steam = new Launchers.Steam (Launcher.InstallationTypes.SYSTEM);
        steam.directory = "/fixture/Steam";
        fixture.evidence = "native\ndetected\nmissing\n";
        var setup = inspect (probe, steam, true);
        assert (setup.layer == LsfgVkAvailability.DETECTED && setup.dll == LsfgVkAvailability.MISSING);
        assert (fixture.command[0] == "flatpak-spawn" && fixture.command[1] == "--host");
        assert (fixture.command[3] == "/bin/sh" && fixture.command[fixture.command.length - 1] == steam.directory);

        fixture.evidence = "native\nlegacy\ndetected\n";
        setup = inspect (probe, steam, false);
        assert (setup.layer == LsfgVkAvailability.LEGACY_LAYER && setup.dll == LsfgVkAvailability.DETECTED);

        var lutris = new Launchers.Lutris (Launcher.InstallationTypes.FLATPAK);
        // The launcher runs on 25.08. A 24.08 installation did not mount.
        fixture.evidence = "org.freedesktop.Platform/x86_64/25.08\nmissing\ndetected\n";
        setup = inspect (probe, lutris, false);
        assert (fixture.command[0] == "flatpak" && fixture.command[2] == "--command=sh");
        assert (fixture.command[3] == "--env=PROTONPLUS_READ_ONLY_RUNNER_PROBE=1");
        assert (fixture.command[4] == "net.lutris.Lutris");
        assert (setup.layer == LsfgVkAvailability.MISSING && setup.dll == LsfgVkAvailability.DETECTED);

        fixture.evidence = "org.freedesktop.Platform/x86_64/24.08\ndetected\nunknown\n";
        setup = inspect (probe, lutris, true);
        assert (fixture.command[3] == "flatpak" && fixture.command[7] == "net.lutris.Lutris");
        assert (setup.layer == LsfgVkAvailability.DETECTED && setup.dll == LsfgVkAvailability.UNKNOWN);

        fixture.evidence = "org.freedesktop.Platform/x86_64/24.08\nlegacy\nunknown\n";
        setup = inspect (probe, lutris, false);
        assert (setup.layer == LsfgVkAvailability.LEGACY_LAYER && setup.dll == LsfgVkAvailability.UNKNOWN);

        foreach (var evidence in new string?[] { null, "native\ndetected\nmissing", "24.08\ndetected\nmissing" }) {
            fixture.evidence = evidence;
            setup = inspect (probe, lutris, false);
            assert (setup.layer == LsfgVkAvailability.UNKNOWN && setup.dll == LsfgVkAvailability.UNKNOWN);
        }
    }

    private async void exercise_profile_store () throws Error {
        var directory = DirUtils.make_tmp ("protonplus lsfg-profiles-XXXXXX");
        var probe = new SetupFixture ();
        var store = new LsfgVkProfileStore (directory, probe);
        var profile = store.create_profile (PROFILE, 3, 85, true, false);
        var legacy = Path.build_filename (directory, Uuid.string_random () + ".toml");
        FileUtils.set_contents (legacy, "# ProtonPlus 2 T2xk\nversion = 2\n\n[global]\n\n[[profile]]\nname = \"Old\"\nactive_in = []\nmultiplier = 2\n");
        var decoy = Path.build_filename (directory, Uuid.string_random () + ".toml");
        assert (FileUtils.symlink (profile.path, decoy) == 0);
        try {
            // Reproduce the same modification timestamp on both profile revisions.
            var timestamp = Posix.timespec () { tv_sec = 946684800 };
            Posix.timespec[] times = { timestamp, timestamp };
            assert (Posix.utimensat (Posix.AT_FDCWD, legacy, times) == 0);
            var legacy_file = File.new_for_path (legacy);
            var old_etag = legacy_file.query_info (FileAttribute.ETAG_VALUE, FileQueryInfoFlags.NOFOLLOW_SYMLINKS).get_etag ();
            assert (old_etag != null);

            string contents;
            FileUtils.get_contents (profile.path, out contents);
            assert (contents.contains ("[global]\nallow_fp16 = false"));
            assert (contents.contains ("flow_scale = 0.85\nperformance_mode = true\n"));
            var profiles = new LsfgVkProfileStore (directory).list_profiles ();
            assert (profiles.size == 2);
            var reloaded = profiles.first_match ((entry) => entry.path == profile.path);
            assert (reloaded != null && reloaded.name == PROFILE && reloaded.multiplier == 3);
            assert (reloaded.flow_scale_percent == 85 && reloaded.performance_mode && !reloaded.allow_half_precision);
            var old = profiles.first_match ((entry) => entry.path == legacy);
            assert (old != null && old.flow_scale_percent == 100 && !old.performance_mode && old.allow_half_precision);
            var edited = store.edit_profile (old, 4, 70, true, false);
            assert (edited.path == old.path && edited.name == old.name);
            assert (Posix.utimensat (Posix.AT_FDCWD, legacy, times) == 0);
            assert (legacy_file.query_info (FileAttribute.ETAG_VALUE, FileQueryInfoFlags.NOFOLLOW_SYMLINKS).get_etag () == old_etag);
            try {
                store.edit_profile (old, 2, 90, false, true);
                assert_not_reached ();
            } catch (IOError.WRONG_ETAG error) {
                var persisted = store.list_profiles ().first_match ((entry) => entry.path == legacy);
                assert (persisted != null && persisted.multiplier == 4 && persisted.flow_scale_percent == 70);
                assert (persisted.performance_mode && !persisted.allow_half_precision);
            }
            try {
                store.delete_profile (old);
                assert_not_reached ();
            } catch (IOError.WRONG_ETAG error) {
                assert (FileUtils.test (legacy, FileTest.IS_REGULAR));
            }
            assert (store.owns_path (profile.path) && !store.owns_path ("/fixture/external.toml"));
            var steam = new Launchers.Steam (Launcher.InstallationTypes.SYSTEM);
            assert (yield store.can_read (steam, profile.path, new Cancellable ()));
            var lutris = new Launchers.Lutris (Launcher.InstallationTypes.FLATPAK);
            probe.evidence = "blocked";
            assert (!(yield store.can_read (lutris, profile.path, new Cancellable ())));
            assert (probe.command[probe.command.length - 1] == profile.path);
            assert (probe.command[probe.command.length - 5] == "net.lutris.Lutris");
            probe.evidence = "";
            assert (yield store.grant_read_access (lutris, new Cancellable ()));
            assert (probe.command[probe.command.length - 2] == "--filesystem=" + directory + ":ro");
            assert (probe.command[probe.command.length - 1] == "net.lutris.Lutris");

            var writer = new LaunchCommandWriter ();
            var selections = new LaunchCommandSelection[] {
                new LaunchCommandSelection (LsfgVkOptions.PROFILE_ID, { profile.name }),
                new LaunchCommandSelection (LsfgVkOptions.CONFIG_ID, { profile.path })
            };
            var ids = new string[] { LsfgVkOptions.PROFILE_ID, LsfgVkOptions.CONFIG_ID };
            var written = writer.prepare_source ("OTHER='keep this' %command% --x", selections, ids, {},
                new LaunchCommandCapabilityContext ());
            foreach (var diagnostic in written.writer_diagnostics)
                Test.message ("%s", diagnostic);
            foreach (var diagnostic in written.composition_diagnostics)
                Test.message ("%s", diagnostic.message);
            assert (written.writing_allowed);
            var options = LsfgVkOptions.from_command (new LaunchCommandParser ().parse (written.launch_line));
            assert (options.profile == profile.name && options.config_path == profile.path);
            assert (writer.prepare_source (written.launch_line, {}, ids).launch_line == "OTHER='keep this' %command% --x");
        } finally {
            assert (FileUtils.unlink (decoy) == 0);
            assert (FileUtils.unlink (legacy) == 0);
            assert (FileUtils.unlink (profile.path) == 0);
            assert (DirUtils.remove (directory) == 0);
        }
    }

    public void register_tests () {
        Test.add_func ("/lsfg-vk/modes-and-source-preservation", modes_and_source_preservation);
        Test.add_func ("/lsfg-vk/launcher-setup", launcher_setup);
        Test.add_func ("/lsfg-vk/managed-profiles", () => {
            var loop = new MainLoop ();
            exercise_profile_store.begin ((source, result) => {
                try {
                    exercise_profile_store.end (result);
                } catch (Error error) {
                    GLib.error ("%s", error.message);
                }
                loop.quit ();
            });
            loop.run ();
        });
    }
}
