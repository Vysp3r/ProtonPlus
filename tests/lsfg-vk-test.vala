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

        foreach (var evidence in new string?[] { null, "native\ndetected\nmissing", "24.08\ndetected\nmissing" }) {
            fixture.evidence = evidence;
            setup = inspect (probe, lutris, false);
            assert (setup.layer == LsfgVkAvailability.UNKNOWN && setup.dll == LsfgVkAvailability.UNKNOWN);
        }
    }

    public void register_tests () {
        Test.add_func ("/lsfg-vk/modes-and-source-preservation", modes_and_source_preservation);
        Test.add_func ("/lsfg-vk/launcher-setup", launcher_setup);
    }
}
