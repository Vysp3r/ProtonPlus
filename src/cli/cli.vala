namespace ProtonPlus.CLI {
    private const string CMD_VERSION = "version";
    private const string CMD_HELP = "help";
    private const string CMD_LIST = "list";
    private const string CMD_INSTALL = "install";
    private const string CMD_UNINSTALL = "uninstall";
    private const string CMD_UPDATE = "update";
    private const string CMD_SEARCH = "search";
    private const string CMD_OUTDATED = "outdated";
    private const string CMD_SYNC = "sync";
    private const string CMD_CLEANUP = "cleanup";
    private const string CMD_COMPANION_UPDATES = "companion-updates";
    private const string COMPANION_USAGE = "companion-updates {capabilities | check | apply | restart-status} --json [--progress]";
    private const string CMD_COMPANION_SHORTCUT = "companion-shortcut";
    private const string COMPANION_SHORTCUT_USAGE = "companion-shortcut {status | create | watch} --json";

    private const string CMD_STEAM_KEY_REPAIR = "steam-key-repair";
    private const string STEAM_KEY_REPAIR_USAGE = "steam-key-repair <steam_launcher_id> {preview | apply <preview_token> <key> <owner_directory> [<appid>=<directory> ...] | resume}";

    private const string OPT_LATEST = "latest";
    private const string OPT_ALL = "all";
    private const string OPT_JSON = "--json";

    private const string SEARCH_USAGE = "search [--json] [query]";
    private const string OUTDATED_USAGE = "outdated [--json] [launcher_id]";
    private const string SYNC_USAGE = "sync [launcher_id]";

    private const string LIST_USAGE = "list [--json] [launcher_id]";
    private const string INSTALL_USAGE = "install <launcher_id> <runner_id> [latest]";
    private const string UNINSTALL_USAGE = "uninstall <launcher_id> {all | <runner_id> [all]}";
    private const string UPDATE_USAGE = "update all | update <launcher_id> [runner_id]";

    private static bool is_version_command (string command) {
        return command == CMD_VERSION || command == "--version" || command == "-V";
    }

    private static bool is_help_option (string command) {
        return command == "--help" || command == "-h";
    }

    public static bool changes_installed_tools (string[] args) {
        return args.length >= 2 && tool_command_usage (args[1]) != null && has_valid_tool_arguments (args);
    }

    private static string? tool_command_usage (string command) {
        switch (command) {
        case CMD_INSTALL:
            return INSTALL_USAGE;
        case CMD_UNINSTALL:
            return UNINSTALL_USAGE;
        case CMD_UPDATE:
            return UPDATE_USAGE;
        default:
            return null;
        }
    }

    private static bool has_valid_tool_arguments (string[] args) {
        for (var i = 2; i < args.length; i++) {
            if (args[i].strip () == "" || args[i].has_prefix ("-"))
                return false;
        }

        switch (args[1]) {
        case CMD_INSTALL:
            return args.length == 4 || (args.length == 5 && args[4] == OPT_LATEST);
        case CMD_UNINSTALL:
            return args.length == 4 || (args.length == 5 && args[3] != OPT_ALL && args[4] == OPT_ALL);
        case CMD_UPDATE:
            return args.length == 3 || (args.length == 4 && args[2] != OPT_ALL);
        default:
            return false;
        }
    }

    public interface CliOutputSink : Object {
        public abstract void write_stdout (string text);
        public abstract void write_stderr (string text);
        public abstract void flush_stdout ();
    }

    public class TerminalCliOutputSink : Object, CliOutputSink {
        internal bool interactive_stdout { get; private set; }
        internal bool interactive_stderr { get; private set; }
        internal bool color_enabled { get; private set; }

        public TerminalCliOutputSink () {
            var supports_terminal = Environment.get_variable ("TERM") != "dumb";
            interactive_stdout = supports_terminal && Posix.isatty (stdout.fileno ());
            interactive_stderr = supports_terminal && Posix.isatty (stderr.fileno ());
            color_enabled = (Environment.get_variable ("NO_COLOR") ?? "") == "";
        }

        public void write_stdout (string text) {
            print (text);
        }

        public void write_stderr (string text) {
            printerr (text);
        }

        public void flush_stdout () {
            stdout.flush ();
        }
    }

    public class RecordingCliOutputSink : Object, CliOutputSink {
        public string stdout_text { get; private set; default = ""; }
        public string stderr_text { get; private set; default = ""; }

        public void write_stdout (string text) {
            stdout_text += text;
        }

        public void write_stderr (string text) {
            stderr_text += text;
        }

        public void flush_stdout () {
        }
    }

    private class Output {
        private const string RESET = "\033[0m";
        private const string BOLD = "\033[1m";
        private const string RED = "\033[31m";
        private const string GREEN = "\033[32m";
        private const string YELLOW = "\033[33m";
        private const string BLUE = "\033[34m";
        private CliOutputSink sink;
        private bool color_stdout;
        private bool color_stderr;
        private bool showing_progress;
        public bool interactive_stdout { get; private set; }

        public Output (CliOutputSink sink) {
            this.sink = sink;
            var terminal = sink as TerminalCliOutputSink;
            if (terminal != null) {
                interactive_stdout = terminal.interactive_stdout;
                color_stdout = interactive_stdout && terminal.color_enabled;
                color_stderr = terminal.interactive_stderr && terminal.color_enabled;
            }
        }

        public void info (string format, ...) {
            var args = va_list ();
            sink.write_stdout (format.vprintf (args));
        }

        public void bold_line (string text) {
            sink.write_stdout ((color_stdout ? BOLD + text + RESET : text) + "\n");
        }

        public void success (string format, ...) {
            var args = va_list ();
            var message = format.vprintf (args);
            sink.write_stdout (color_stdout ? GREEN + message + RESET : message);
        }

        public void error (string format, ...) {
            var args = va_list ();
            var message = format.vprintf (args);
            sink.write_stderr (color_stderr ? RED + message + RESET : message);
        }

        public void warning (string format, ...) {
            var args = va_list ();
            clear_progress ();
            var message = format.vprintf (args);
            sink.write_stdout (color_stdout ? YELLOW + message + RESET : message);
        }

        public void header (string format, ...) {
            var args = va_list ();
            var message = format.vprintf (args);
            sink.write_stdout (color_stdout ? BOLD + BLUE + message + RESET : message);
        }

        public void status (string message) {
            if (interactive_stdout)
                progress (message);
            else
                info ("%s\n", message);
        }

        public void progress (string message) {
            sink.write_stdout ("\r\033[2K" + message + "\r");
            sink.flush_stdout ();
            showing_progress = true;
        }

        public void clear_progress () {
            if (!showing_progress)
                return;
            sink.write_stdout ("\r\033[2K\r");
            showing_progress = false;
        }

        public void flush_stdout () {
            sink.flush_stdout ();
        }
    }

    // Buffer presentation rows so every column fits its header and contents.
    private class TableRow : Object {
        public string[] cells;
        public string? heading;

        public TableRow (string[] cells, string? heading = null) {
            this.cells = cells;
            this.heading = heading;
        }
    }

    private class Table : Object {
        private string[] labels;
        private int[] widths;
        private Gee.ArrayList<TableRow> rows = new Gee.ArrayList<TableRow> ();

        public Table (string[] labels) {
            this.labels = labels;
            widths = new int[labels.length];
            for (var i = 0; i < labels.length; i++)
                widths[i] = display_width (labels[i]);
        }

        public void add (string[] cells, string? heading = null) {
            assert (cells.length == labels.length);
            rows.add (new TableRow (cells, heading));
            for (var i = 0; i < cells.length; i++)
                widths[i] = int.max (widths[i], display_width (cells[i]));
        }

        public bool is_empty () {
            return rows.is_empty;
        }

        private static int display_width (string value) {
            var width = 0;
            var index = 0;
            unichar character;
            while (value.get_next_char (ref index, out character)) {
                if (!character.iszerowidth ())
                    width += character.iswide () ? 2 : 1;
            }
            return width;
        }

        private void print_row (Output output, string[] cells, bool labels = false) {
            var line = new StringBuilder ("  ");
            for (var i = 0; i < cells.length; i++) {
                line.append (cells[i]);
                if (i + 1 < cells.length)
                    line.append (string.nfill (widths[i] - display_width (cells[i]) + 2, ' '));
            }
            if (labels)
                output.bold_line (line.str);
            else
                output.info ("%s\n", line.str);
        }

        public void print (Output output, bool leading_blank = true) {
            if (rows.size == 0)
                return;
            if (rows[0].heading == null) {
                if (leading_blank)
                    output.info ("\n");
                print_row (output, labels, true);
            }
            var first_row = true;
            foreach (var row in rows) {
                if (row.heading != null) {
                    if (!first_row || leading_blank)
                        output.info ("\n");
                    output.bold_line ("%s:".printf (row.heading));
                    print_row (output, labels, true);
                }
                print_row (output, row.cells);
                first_row = false;
            }
        }
    }

    public class Handler {
        private Gee.LinkedList<Models.Launcher> launchers;
        /* Production discovers launchers at command time.  Tests may provide
         * a fully temporary collection so command routing never touches a
         * host launcher directory. */
        private Gee.LinkedList<Models.Launcher>? fixture_launchers;
        private ulong progress_updated_handler_id = 0;
        private ulong download_finished_handler_id = 0;
        private ulong steam_restart_recording_failed_handler_id = 0;
        private Output output;
        private Services.GamingUpdatePolicy? companion_policy;
        private Services.SteamRestartStateStore? companion_state_store;
        private Cancellable? companion_cancellable;
        private Services.SteamConfigurationService? fixture_shortcut_configuration;
        private bool fixture_shortcut_flatpak;
        public CliOutputSink output_sink { get; private set; }

        public Handler (Gee.LinkedList<Models.Launcher>? fixture_launchers = null,
            CliOutputSink? output_sink = null) {
            this.fixture_launchers = fixture_launchers;
            this.output_sink = output_sink ?? new TerminalCliOutputSink ();
            output = new Output (this.output_sink);
        }

        public void configure_companion_fixture (Services.GamingUpdatePolicy policy,
            Services.SteamRestartStateStore state_store, Cancellable? cancellable = null) {
            companion_policy = policy;
            companion_state_store = state_store;
            companion_cancellable = cancellable;
        }

        public void configure_companion_shortcut_fixture (Services.SteamConfigurationService configuration, bool flatpak = true) {
            fixture_shortcut_configuration = configuration;
            fixture_shortcut_flatpak = flatpak;
        }

        public static int run_process (string[] args) {
            var handler = new Handler ();
            if (args.length < 2 || !is_version_command (args[1])) {
                Globals.load_settings ();
                Globals.setupLanguage ();
            }
            var immediate_result = handler.run_immediate (args);
            if (immediate_result != null)
                return (!) immediate_result;

            var companion = args[1] == CMD_COMPANION_UPDATES;
            var shortcut = args[1] == CMD_COMPANION_SHORTCUT;
            var companion_apply = companion && args[2] == "apply" && companion_platform_supported ();
            var changes_tools = changes_installed_tools (args);
            if ((!companion && !shortcut) ||
                ((shortcut || args[2] != "capabilities") && companion_platform_supported ()))
                Globals.load (changes_tools || companion_apply);
            Services.SteamLifecycle? steam_lifecycle = null;
            if (changes_tools) {
                Services.InstallationService.instance.configure_compatibility_process_guard (
                    new Services.CompatibilityProcessGuard.for_package (Globals.IS_FLATPAK)
                );
                var migration_manager = new Services.Migrations.Manager ();
                migration_manager.check_and_migrate_sync (Config.APP_VERSION);
                steam_lifecycle = new Services.SteamLifecycle ();
            }

            Unix.SignalSource? interrupt = null;
            Unix.SignalSource? terminate = null;
            if (companion && args[2] != "capabilities") {
                handler.companion_cancellable = new Cancellable ();
                interrupt = new Unix.SignalSource ((int) Posix.Signal.INT);
                terminate = new Unix.SignalSource ((int) Posix.Signal.TERM);
                foreach (var source in new Unix.SignalSource[] { interrupt, terminate }) {
                    source.set_callback (() => {
                        handler.companion_cancellable.cancel ();
                        return Source.CONTINUE;
                    });
                    source.attach (null);
                }
            }
            var loop = new MainLoop ();
            int result = 0;
            var finished = false;
            handler.run_command.begin (args, (obj, res) => {
                result = handler.run_command.end (res);
                finished = true;
                loop.quit ();
            });
            if (!finished)
                loop.run ();
            interrupt?.destroy ();
            terminate?.destroy ();
            steam_lifecycle?.stop ();
            return result;
        }

        public async int run (string[] args) {
            var result = run_immediate (args);
            if (result != null)
                return (!) result;
            return yield run_command (args);
        }

        private int? run_immediate (string[] args) {
            if (args.length < 2) {
                print_usage ();
                return 1;
            }

            var command = args[1];
            if (is_version_command (command)) {
                output.info ("ProtonPlus %s\n", Config.APP_VERSION);
                return 0;
            }

            if (command == CMD_HELP || is_help_option (command)) {
                print_usage ();
                return 0;
            }

            var mutation_usage = tool_command_usage (command);
            var usage = mutation_usage ?? query_command_usage (command);
            if (usage == null) {
                output.error (_ ("Error: Unknown command '%s'\n"), command);
                print_usage ();
                return 1;
            }
            if (args.length == 3 && is_help_option (args[2])) {
                output.info (_ ("Usage: %s\n"), "protonplus " + usage);
                return 0;
            }
            if (mutation_usage != null) {
                if (!has_valid_tool_arguments (args))
                    return usage_error (usage);
                return null;
            }

            switch (command) {
            case CMD_COMPANION_UPDATES:
                if (args.length == 5 && args[2] == "apply" && args[3] == OPT_JSON && args[4] == "--progress")
                    break;
                if (args.length != 4 || args[3] != OPT_JSON ||
                    (args[2] != "capabilities" && args[2] != "check" && args[2] != "apply" && args[2] != "restart-status"))
                    return usage_error (usage);
                break;
            case CMD_COMPANION_SHORTCUT:
                if (args.length != 4 || args[3] != OPT_JSON ||
                    (args[2] != "status" && args[2] != "create" && args[2] != "watch"))
                    return usage_error (usage);
                break;
            case CMD_LIST:
            case CMD_SEARCH:
            case CMD_OUTDATED:
                bool json;
                string? argument;
                if (!parse_query_args (args, out json, out argument) ||
                    (command == CMD_LIST && argument?.has_prefix ("-") == true))
                    return usage_error (usage);
                break;
            case CMD_SYNC:
                if (args.length > 3 || (args.length == 3 && args[2].has_prefix ("--")))
                    return usage_error (usage);
                break;
            case CMD_CLEANUP:
                if (args.length != 2)
                    return usage_error (usage);
                break;
            case CMD_STEAM_KEY_REPAIR:
                if (args.length < 4 || (args[3] == "apply" ? args.length < 7
                    : args.length != 4 || (args[3] != "preview" && args[3] != "resume")))
                    return usage_error (usage);
                break;
            }
            return null;
        }

        private static string? query_command_usage (string command) {
            switch (command) {
            case CMD_COMPANION_UPDATES:
                return COMPANION_USAGE;
            case CMD_COMPANION_SHORTCUT:
                return COMPANION_SHORTCUT_USAGE;
            case CMD_LIST:
                return LIST_USAGE;
            case CMD_SEARCH:
                return SEARCH_USAGE;
            case CMD_OUTDATED:
                return OUTDATED_USAGE;
            case CMD_SYNC:
                return SYNC_USAGE;
            case CMD_CLEANUP:
                return CMD_CLEANUP;
            case CMD_STEAM_KEY_REPAIR:
                return STEAM_KEY_REPAIR_USAGE;
            default:
                return null;
            }
        }

        private async int run_command (string[] args) {
            var command = args[1];
            if (command == CMD_COMPANION_UPDATES)
                return yield handle_companion_updates (args[2], args.length == 5);
            if (command == CMD_COMPANION_SHORTCUT)
                return yield handle_companion_shortcut (args[2]);
            if (command == CMD_CLEANUP)
                return yield handle_cleanup ();
            if (command == CMD_STEAM_KEY_REPAIR)
                return yield handle_steam_key_repair (args);

            var changes_tools = tool_command_usage (command) != null;
            if (command == CMD_INSTALL || command == CMD_UPDATE) {
                if (output.interactive_stdout)
                    progress_updated_handler_id = Utils.DownloadManager.instance.progress_updated.connect (on_progress_updated);
                download_finished_handler_id = Utils.DownloadManager.instance.download_finished.connect ((job, success) => {
                    if (success && job.cleanup_warning != null)
                        output.warning (_ ("Warning: %s\n"), job.cleanup_warning);
                });
            }
            if (changes_tools) {
                steam_restart_recording_failed_handler_id = Services.InstallationService.instance.steam_restart_recording_failed.connect ((job, message) => {
                    output.warning (_ ("Warning: %s\n"), message);
                });
            }

            try {
                var detect_only = command == CMD_LIST && (args.length == 2 || (args.length == 3 && args[2] == OPT_JSON));
                if (!yield load_launchers (!changes_tools, detect_only))
                    return 1;

                switch (command) {
                    case CMD_LIST:
                        return handle_list (args);
                    case CMD_SEARCH:
                        return handle_search (args);
                    case CMD_OUTDATED:
                        return yield handle_outdated (args);
                    case CMD_SYNC:
                        return yield handle_sync (args);
                    case CMD_INSTALL:
                        return yield handle_install (args);
                    case CMD_UNINSTALL:
                        return yield handle_uninstall (args);
                    case CMD_UPDATE:
                        return yield handle_update (args);
                    default:
                        return 1;
                }
            } finally {
                output.clear_progress ();
                disconnect_runtime_signals ();
            }
        }

        private async int handle_steam_key_repair (string[] args) {
            if (!yield load_launchers (true))
                return 1;
            var steam = find_launcher (args[2]) as Models.Launchers.Steam;
            if (steam == null) {
                output.error (_ ("Select a Steam launcher for this repair.\n"));
                return 1;
            }
            try {
                var sessions = Services.SteamSessionService.instance;
                var manager = new Services.SteamRestartManager (sessions, new Services.SteamRestartStateStore ());
                var configuration = new Services.SteamConfigurationService (sessions, manager);
                var repair = new Services.SteamKeyRepair (steam, sessions, manager, configuration);
                switch (args[3]) {
                case "preview":
                    print_steam_key_preview (repair, repair.preview ());
                    return 0;
                case "apply":
                    var assignments = new Gee.HashMap<string, string> ();
                    for (var i = 7; i < args.length; i++) {
                        var pair = args[i].split ("=", 2);
                        if (pair.length != 2 || assignments.has_key (pair[0]))
                            return usage_error (STEAM_KEY_REPAIR_USAGE);
                        assignments.set (pair[0], pair[1]);
                    }
                    repair.apply (args[4], args[5], args[6], assignments);
                    break;
                case "resume":
                    repair.resume ();
                    break;
                }
                output.info (_ ("Steam compatibility key repair completed.\n"));
                return 0;
            } catch (Error e) {
                output.error (_ ("Steam compatibility key repair: %s\n"), e.message);
                return 1;
            }
        }

        private void print_steam_key_preview (Services.SteamKeyRepair repair, Services.SteamKeyRepairPreview preview) {
            if (preview.recovery_available) {
                output.info (_ ("An interrupted repair is available. Exit Steam and run this command with resume.\n"));
                return;
            }
            var keys = new Gee.TreeMap<string, int> ();
            foreach (var claim in preview.claims) {
                var key = claim.key.ascii_down ();
                keys.set (key, (keys.has_key (key) ? keys.get (key) : 0) + 1);
            }
            var reported = new Gee.HashSet<string> ();
            foreach (var claim in preview.claims) {
                var key = claim.key;
                if (keys.get (key.ascii_down ()) < 2 || !reported.add (key.ascii_down ()))
                    continue;
                output.info (_ ("\nShared Steam key %s\n"), Shell.quote (key));
                foreach (var slot in preview.claims) {
                    if (slot.key.ascii_down () != key.ascii_down ())
                        continue;
                    if (slot.replacement == "") {
                        output.info (_ ("  %s (external or ownership uncertain)\n"), Shell.quote (slot.path));
                        continue;
                    }
                    var dir = Path.get_basename (slot.path);
                    output.info (_ ("  %s (fresh key %s)\n"), Shell.quote (dir), Shell.quote (slot.replacement));
                    var conflict = repair.owner_conflict (preview, key, dir);
                    if (conflict == null)
                        output.info (_ ("    Can retain the historical key.\n"));
                    else
                        output.info (_ ("    Cannot retain the historical key: %s\n"), conflict);
                }
                var appids = new Gee.TreeSet<uint> ((a, b) => a < b ? -1 : a == b ? 0 : 1);
                preview.mappings.foreach ((appid, value) => {
                    if (value.ascii_down () == key.ascii_down ())
                        appids.add (appid);
                });
                foreach (var appid in appids) {
                    if (appid == 0)
                        output.info (_ ("  AppID 0 (global default, also used by games that inherit it)\n"));
                    else
                        output.info (_ ("  AppID %u\n"), appid);
                }
                foreach (var record in preview.pending) {
                    var intent = record.receipt.configuration_intent;
                    if (intent != null && intent.operation == Models.SteamConfigurationOperation.COMPATIBILITY_MAPPING
                        && (preview.affects (intent, key)
                            || (!intent.desired_present && intent.field_id != "0" && preview.mappings.get (0) == key)))
                        output.info (_ ("  Pending ProtonPlus edit for AppID %s: %s\n"),
                            intent.field_id, intent.desired_present ? Shell.quote (intent.desired) : _ ("inherit default"));
                }
            }
            if (reported.is_empty)
                output.info (_ ("No duplicate Steam compatibility keys were found.\n"));
            else
                output.info (_ ("\nPreview token %s\n"), preview.token);
        }

        private void disconnect_runtime_signals () {
            if (progress_updated_handler_id != 0) {
                Utils.DownloadManager.instance.disconnect (progress_updated_handler_id);
                progress_updated_handler_id = 0;
            }
            if (download_finished_handler_id != 0) {
                Utils.DownloadManager.instance.disconnect (download_finished_handler_id);
                download_finished_handler_id = 0;
            }
            if (steam_restart_recording_failed_handler_id != 0) {
                Services.InstallationService.instance.disconnect (steam_restart_recording_failed_handler_id);
                steam_restart_recording_failed_handler_id = 0;
            }
        }

        private int handle_list (string[] args) {
            bool json;
            string? launcher_id;
            parse_query_args (args, out json, out launcher_id);
            if (launcher_id == null) {
                if (json)
                    print_launchers_json ();
                else
                    print_launcher_table (false);
                return 0;
            }

            var launcher = find_launcher (launcher_id, !json);
            if (launcher == null) {
                return 1;
            }

            var table = new Table ({ _ ("Runner ID"), _ ("Version"), _ ("Name") });
            var packages = json ? new Json.Array () : null;
            foreach (var group in launcher.groups) {
                group.refresh_installed_state (false);
                if (group.storage_error != null)
                    output.error ("%s — %s\n", group.title, group.storage_error);
                var installed = group.get_installed_tool_snapshot ();
                var group_found = false;
                foreach (var tool in group.tools) {
                    if (!(tool is Models.Tools.TinkerGame) && !(tool is Models.Tools.SteamTinkerLaunch))
                        continue;
                    var entry = tool.resolved_installed_entry;
                    if (entry == null)
                        continue;
                    add_installed_release (table, packages, tool, entry.tag, tool.title, group_found);
                    group_found = true;
                }
                foreach (var entry in installed) {
                    // Preserve the former directory helper's runtime exclusion.
                    if (entry.directory_name == "LegacyRuntime")
                        continue;
                    var runner = group.installed_tool_inventory.get_provider_tool_for_entry (entry);
                    if (runner == null)
                        continue;
                    add_installed_release (table, packages, runner, entry.tag, entry.display_title, group_found);
                    group_found = true;
                }
            }
            if (packages != null)
                print_json_array ("packages", packages);
            else if (table.is_empty ())
                output.warning (_ ("No runners installed\n"));
            else
                table.print (output, false);
            return 0;
        }

        private void add_installed_release (Table table, Json.Array? packages, Models.Tool tool,
            string tag, string name, bool group_found) {
            if (packages != null) {
                var package = make_package (tool);
                package.set_string_member ("name", name);
                package.set_string_member ("category", tool.group.id);
                set_optional_string (package, "installed_version", tag);
                packages.add_object_element (package);
            } else {
                table.add ({ get_runner_id (tool), tag != "" ? tag : "—", name },
                    group_found ? null : tool.group.title);
            }
        }

        private void print_launchers_json () {
            var entries = new Json.Array ();
            foreach (var launcher in launchers) {
                var entry = new Json.Object ();
                entry.set_string_member ("launcher_id", get_launcher_id (launcher));
                entry.set_string_member ("tool_target_id", launcher.tool_target_id);
                entry.set_string_member ("name", launcher.title);
                entries.add_object_element (entry);
            }
            print_json_array ("launchers", entries);
        }

        private int handle_search (string[] args) {
            bool json;
            string? query;
            parse_query_args (args, out json, out query);

            var terms = (query ?? "").casefold ().split_set (" \t\r\n");
            var table = new Table ({ _ ("Package ID"), _ ("Name") });
            var packages = new Json.Array ();
            foreach (var launcher in launchers) {
                foreach (var group in launcher.groups) {
                    foreach (var tool in group.tools) {
                        if (!is_available_in_catalog (tool))
                            continue;
                        var package_id = get_package_id (tool);
                        var searchable = "%s\n%s\n%s".printf (package_id, tool.title, tool.description).casefold ();
                        if (!matches_search_terms (searchable, terms))
                            continue;
                        if (json) {
                            var package = make_package (tool);
                            package.set_string_member ("category", group.id);
                            package.set_string_member ("description", tool.description);
                            packages.add_object_element (package);
                        } else {
                            table.add ({ package_id, tool.title });
                        }
                    }
                }
            }
            if (json)
                print_json_array ("packages", packages);
            else if (table.is_empty ())
                output.info (_ ("No matching runners\n"));
            else
                table.print (output, false);
            return 0;
        }

        private bool matches_search_terms (string text, string[] terms) {
            foreach (var term in terms)
                if (term != "" && !text.contains (term))
                    return false;
            return true;
        }

        private bool is_available_in_catalog (Models.Tool tool) {
            return tool.is_visible_in_catalog (Globals.SETTINGS) &&
                !(tool is Models.Tools.SteamTinkerLaunch) &&
                (!(tool is Models.Tools.TinkerGame) || Services.TinkerGameWorkflow.is_supported_on (tool.group.launcher));
        }

        private interface FeedCheck : Object {
            public abstract async void run ();
        }

        private class UpdateCheck : Object, FeedCheck {
            public Models.Tool tool;
            public ReturnCode code;
            public Gee.List<Services.AvailableToolUpdate> updates;
            private Models.ReleaseCatalog.LatestLookupRequest request;

            public UpdateCheck (Models.Tool tool, Models.ReleaseCatalog.LatestLookupRequest request) {
                this.tool = tool;
                this.request = request;
            }

            public async void run () {
                code = yield Services.InstallationService.instance.find_available_updates_for_request (
                    tool, request, out updates);
            }
        }

        private class SyncCheck : Object {
            public Models.Tool tool;
            public Models.ReleaseCatalog catalog;
            public ReturnCode code;

            public SyncCheck (Models.Tool tool, Models.ReleaseCatalog catalog) {
                this.tool = tool;
                this.catalog = catalog;
            }
        }

        private class SyncFeed : Object, FeedCheck {
            public Gee.ArrayList<SyncCheck> checks = new Gee.ArrayList<SyncCheck> ();

            public async void run () {
                Models.ReleaseCatalog? refreshed = null;
                foreach (var check in checks) {
                    var result = yield check.catalog.sync (refreshed);
                    check.code = result.code;
                    if (result.succeeded && refreshed == null)
                        refreshed = check.catalog;
                }
            }
        }

        private async void run_feed_worker (Gee.Iterator<FeedCheck> queue) {
            // Workers share the CLI main context and claim a check before yielding.
            while (queue.next ())
                yield queue.get ().run ();
        }

        private async void run_feed_checks (Gee.List<FeedCheck> checks) {
            const int MAX_CONCURRENT_CHECKS = 4;
            var workers = int.min (checks.size, MAX_CONCURRENT_CHECKS);
            if (workers == 0)
                return;

            var queue = checks.iterator ();
            var running = workers;
            SourceFunc resume = run_feed_checks.callback;
            for (var i = 0; i < workers; i++) {
                run_feed_worker.begin (queue, (obj, result) => {
                    run_feed_worker.end (result);
                    if (--running == 0)
                        Idle.add ((owned) resume);
                });
            }
            yield;
        }

        private async int handle_outdated (string[] args) {
            bool json;
            string? launcher_id;
            parse_query_args (args, out json, out launcher_id);
            var scope = get_launcher_scope (launcher_id, !json);
            if (scope == null)
                return 1;

            var request = new Models.ReleaseCatalog.LatestLookupRequest (null, new Models.ReleaseCatalog.LatestLookupBatch ());
            var checks = new Gee.ArrayList<FeedCheck> ();
            foreach (var tool in collect_latest_runners (scope))
                checks.add (new UpdateCheck (tool, request));
            yield run_feed_checks (checks);

            var table = new Table ({ _ ("Package ID"), _ ("Installed"), _ ("Available"), _ ("Variant") });
            var packages = new Json.Array ();
            var failed = false;
            foreach (var task in checks) {
                var check = (UpdateCheck) task;
                var tool = check.tool;
                foreach (var update in check.updates) {
                    var latest = update.release.source_tag != "" ? update.release.source_tag : update.release.title;
                    if (json) {
                        var package = make_package (tool);
                        set_optional_string (package, "installed_version", update.installed_version);
                        package.set_string_member ("latest_version", latest);
                        set_optional_string (package, "variant_id", update.variant_id);
                        packages.add_object_element (package);
                    } else {
                        table.add ({ get_package_id (tool), update.installed_version != "" ? update.installed_version : "—",
                            latest, update.variant_id != "" ? update.variant_id : "—" });
                    }
                }
                if (check.code != ReturnCode.UPDATE_AVAILABLE && check.code != ReturnCode.NOTHING_TO_UPDATE) {
                    output.error (_ ("Error: Could not check %s: %s\n"), get_package_id (tool),
                        get_return_code_message (check.code));
                    failed = true;
                }
            }
            if (json)
                print_json_array ("packages", packages);
            else if (!table.is_empty ())
                table.print (output, false);
            else if (!failed)
                output.info (_ ("No updates available\n"));
            return failed ? 1 : 0;
        }

        private async int handle_sync (string[] args) {
            var scope = get_launcher_scope (args.length == 3 ? args[2] : null);
            if (scope == null)
                return 1;

            var seen = new Gee.HashSet<string> ();
            var checks = new Gee.ArrayList<SyncCheck> ();
            var feeds = new Gee.ArrayList<FeedCheck> ();
            var provider_feeds = new Gee.HashMap<Models.Providers.ProviderDefinition, SyncFeed> ();
            foreach (var launcher in scope) {
                foreach (var group in launcher.groups) {
                    foreach (var tool in group.tools) {
                        var catalog = tool.release_catalog;
                        if (catalog == null || !is_available_in_catalog (tool) || !seen.add (tool.id))
                            continue;
                        var provider = tool as Models.Tools.ProviderTool;
                        var feed = provider != null ? provider_feeds.get (provider.definition) : null;
                        if (feed == null) {
                            feed = new SyncFeed ();
                            feeds.add (feed);
                            if (provider != null)
                                provider_feeds.set (provider.definition, feed);
                        }
                        var check = new SyncCheck (tool, catalog);
                        feed.checks.add (check);
                        checks.add (check);
                    }
                }
            }
            yield run_feed_checks (feeds);

            var failed = false;
            foreach (var check in checks) {
                if (check.code != ReturnCode.RELEASES_LOADED) {
                    output.error (_ ("Error: Could not sync %s: %s\n"), get_package_id (check.tool),
                        get_return_code_message (check.code));
                    failed = true;
                }
            }
            if (!failed)
                output.success (_ ("Release cache is up to date\n"));
            return failed ? 1 : 0;
        }

        private async int handle_cleanup () {
            if (FileUtils.test (Globals.CACHE_PATH, FileTest.EXISTS | FileTest.IS_SYMLINK) &&
                !yield Utils.CacheManager.clear_cache ()) {
                output.error (_ ("Error: Could not clear the cache\n"));
                return 1;
            }
            output.success (_ ("Cache cleared\n"));
            return 0;
        }

        private static bool parse_query_args (string[] args, out bool json, out string? argument) {
            json = false;
            argument = null;
            for (var i = 2; i < args.length; i++) {
                if (args[i] == OPT_JSON && !json) {
                    json = true;
                } else if (argument == null && !args[i].has_prefix ("--")) {
                    argument = args[i];
                } else {
                    return false;
                }
            }
            return true;
        }

        private int usage_error (string usage) {
            output.error (_ ("Usage: %s\n"), "protonplus " + usage);
            return 1;
        }

        private Gee.LinkedList<Models.Launcher>? get_launcher_scope (string? launcher_id, bool show_available = true) {
            if (launcher_id == null)
                return launchers;
            var launcher = find_launcher (launcher_id, show_available);
            if (launcher == null)
                return null;
            var scope = new Gee.LinkedList<Models.Launcher> ();
            scope.add (launcher);
            return scope;
        }

        private string get_package_id (Models.Tool tool) {
            return "%s/%s".printf (get_launcher_id (tool.group.launcher), get_runner_id (tool));
        }

        private Json.Object make_package (Models.Tool tool) {
            var package = new Json.Object ();
            package.set_string_member ("id", get_package_id (tool));
            package.set_string_member ("launcher_id", get_launcher_id (tool.group.launcher));
            package.set_string_member ("tool_target_id", tool.group.launcher.tool_target_id);
            package.set_string_member ("runner_id", get_runner_id (tool));
            package.set_string_member ("name", tool.title);
            return package;
        }

        private void set_optional_string (Json.Object object, string name, string value) {
            if (value == "")
                object.set_null_member (name);
            else
                object.set_string_member (name, value);
        }

        private void print_json_array (string member, Json.Array entries) {
            var root = new Json.Object ();
            root.set_int_member ("schema_version", 1);
            root.set_array_member (member, entries);
            print_json (root);
        }

        private void print_json (Json.Object root) {
            var node = new Json.Node (Json.NodeType.OBJECT);
            node.set_object (root);
            output_sink.write_stdout (Json.to_string (node, false) + "\n");
        }

        private static bool companion_platform_supported () {
            return Posix.geteuid () != 0;
        }

        private async Services.SteamCompanionShortcutResult companion_shortcut (string action) {
            if (fixture_launchers == null && !companion_platform_supported ())
                return new Services.SteamCompanionShortcutResult ("unavailable", "unsupported_platform");
            Models.Launchers.Steam? steam = null;
            foreach (var candidate in fixture_launchers ?? (yield Models.Launcher.detect_installed ())) {
                if (candidate is Models.Launchers.Steam && candidate.instance_id == "steam-system" &&
                    Services.GamingUpdatePolicy.targets_native_steam (candidate)) {
                    steam = (Models.Launchers.Steam) candidate;
                    break;
                }
            }
            if (steam == null)
                return new Services.SteamCompanionShortcutResult ("unavailable", "launcher_unavailable");
            Models.SteamGameLibraryIssue? issue;
            var profiles = yield Models.SteamProfile.get_profiles (steam, true, out issue);
            if (profiles.length () != 1)
                return new Services.SteamCompanionShortcutResult ("unavailable", "profile_unavailable");
            var profile = profiles.nth_data (0);
            var configuration = fixture_shortcut_configuration;
            if (configuration == null) {
                if (fixture_launchers != null)
                    return new Services.SteamCompanionShortcutResult ("unavailable", "configuration_unavailable");
                if (action == "create" && (yield new Services.GamingUpdatePolicy ().session ()).mode
                    == Services.GamingUpdateSessionMode.UNKNOWN)
                    return new Services.SteamCompanionShortcutResult ("unavailable", "gaming_mode_required");
                var sessions = new Services.SteamSessionService.for_companion ();
                var restarts = new Services.SteamRestartManager (sessions, new Services.SteamRestartStateStore ());
                configuration = new Services.SteamConfigurationService (sessions, restarts);
            }
            var flatpak = fixture_shortcut_configuration != null ? fixture_shortcut_flatpak : Globals.IS_FLATPAK;
            var result = configuration.companion_shortcut (profile, action, flatpak);
            if (action == "watch") {
                var deadline = get_monotonic_time () + 10 * 60 * TimeSpan.SECOND;
                while ((result.status == "restart_required" || result.reason == "configuration_busy") &&
                    get_monotonic_time () < deadline) {
                    Timeout.add (300, companion_shortcut.callback);
                    yield;
                    result = configuration.companion_shortcut (profile, action, flatpak);
                }
                if (result.status == "restart_required")
                    result.reason = "restart_timeout";
            }
            return result;
        }

        private async int handle_companion_shortcut (string action) {
            var result = yield companion_shortcut (action);
            var root = new Json.Object ();
            root.set_int_member ("schema_version", 1);
            root.set_string_member ("launcher_id", "steam-system");
            root.set_string_member ("action", action);
            root.set_string_member ("status", result.status);
            set_optional_string (root, "reason", result.reason ?? "");
            if (result.appid == 0)
                root.set_null_member ("shortcut_app_id");
            else
                root.set_int_member ("shortcut_app_id", result.appid);
            print_json (root);
            return result.status == "unavailable" ? 1 : 0;
        }

        private async int handle_companion_updates (string action, bool show_progress) {
            var root = new Json.Object ();
            root.set_int_member ("schema_version", 1);
            root.set_string_member ("launcher_id", "steam-system");
            root.set_string_member ("app_version", Config.APP_VERSION);
            root.set_string_member ("action", action);
            var supported = fixture_launchers != null || companion_platform_supported ();
            root.set_boolean_member ("supported", supported);
            if (action == "capabilities") {
                root.set_boolean_member ("automatic_apply", supported);
                root.set_boolean_member ("manual_apply", supported);
                root.set_boolean_member ("apply_progress", supported);
                print_json (root);
                return 0;
            }

            var result = new Json.Array ();
            root.set_array_member ("results", result);
            root.set_int_member ("updated_count", 0);
            root.set_null_member ("restart_pending");
            root.set_null_member ("restart_warning");
            root.set_null_member ("reason");
            Models.Launcher? launcher = null;
            if (supported) {
                var candidates = fixture_launchers ?? (yield Models.Launcher.detect_installed ());
                foreach (var candidate in candidates) {
                    if (Services.GamingUpdatePolicy.targets_native_steam (candidate) &&
                        (fixture_launchers != null || candidate.instance_id == "steam-system")) {
                        launcher = candidate;
                        break;
                    }
                }
            }
            if (!supported || launcher == null) {
                root.set_string_member ("status", "failed");
                root.set_string_member ("reason", supported ? "launcher_unavailable" : "unsupported_platform");
                output.error ("%s\n", supported ? _ ("Native Steam was not found.") :
                    _ ("Run the ProtonPlus companion as the Steam user."));
                print_json (root);
                return 1;
            }
            var state_store = companion_state_store ?? new Services.SteamRestartStateStore ();
            var restart_manager = new Services.SteamRestartManager (
                new Services.SteamSessionService.for_companion (), state_store);
            if (action == "restart-status") {
                append_companion_restart_status (root, launcher, state_store, restart_manager);
                root.set_string_member ("status", "ok");
                print_json (root);
                return 0;
            }
            var apply = action == "apply";
            var scope = new Gee.LinkedList<Models.Launcher> ();
            if (fixture_launchers == null) {
                scope.add (launcher);
                if (!yield Models.Launcher.initialize_launcher_groups (scope, new Models.Providers.ProviderRegistry (), true)) {
                    root.set_string_member ("status", "failed");
                    root.set_string_member ("reason", "discovery_failed");
                    output.error ("%s\n", _ ("Could not discover the native Steam tool groups."));
                    print_json (root);
                    return 1;
                }
            }

            var installation = Services.InstallationService.instance;
            var cancellable = companion_cancellable ?? new Cancellable ();
            var policy = companion_policy ?? new Services.GamingUpdatePolicy ();
            var configure_recorder = apply && fixture_launchers == null;
            if (configure_recorder) {
                installation.configure_compatibility_process_guard (
                    new Services.CompatibilityProcessGuard.for_package (Globals.IS_FLATPAK));
                installation.configure_steam_change_recorder (restart_manager);
            }
            Gee.List<Services.CompanionToolSlot> slots;
            Services.InstallationService.CompanionProgress? progress = null;
            if (show_progress)
                progress = print_companion_progress;
            try {
                if (configure_recorder)
                    yield Services.ToolStorage.instance.recover_interrupted (Services.ToolStorage.collections_for (scope));
                var request = new Models.ReleaseCatalog.LatestLookupRequest (cancellable,
                    new Models.ReleaseCatalog.LatestLookupBatch ());
                slots = yield installation.companion_updates (launcher, apply, policy, request, progress);
            } finally {
                if (configure_recorder)
                    installation.reset_lifecycle_configuration ();
            }

            var updated = 0;
            var succeeded = 0;
            var failed = 0;
            var deferred = 0;
            var receipt_warning = false;
            foreach (var slot in slots) {
                var status = companion_slot_status (slot.code);
                if (status == "updated")
                    updated++;
                if (status == "failed")
                    failed++;
                else if (status == "deferred" || status == "busy")
                    deferred++;
                else if (status != "skipped")
                    succeeded++;
                var item = new Json.Object ();
                item.set_string_member ("status", status);
                set_optional_string (item, "reason", companion_slot_reason (slot.code));
                item.set_string_member ("tool_id", slot.tool.id);
                item.set_string_member ("slot", Path.get_basename (slot.path));
                set_optional_string (item, "installed_version", slot.entry.tag);
                var release = slot.release;
                set_optional_string (item, "available_version", release == null ? "" :
                    release.source_tag != "" ? release.source_tag : release.title);
                set_optional_string (item, "release_id", release?.upstream_release_id ?? "");
                set_optional_string (item, "variant_id", slot.variant_id);
                item.set_boolean_member ("recovery_pending", slot.recovery);
                set_optional_string (item, "restart_receipt_warning", slot.receipt_warning ?? "");
                result.add_object_element (item);
                if (companion_slot_reason (slot.code) != "")
                    output.error ("%s: %s\n", Path.get_basename (slot.path), slot.error ?? get_return_code_message (slot.code));
                if (slot.receipt_warning != null) {
                    receipt_warning = true;
                    output.error ("%s\n", slot.receipt_warning);
                }
            }

            append_companion_restart_status (root, launcher, state_store, restart_manager, receipt_warning);

            var canceled = cancellable.is_cancelled ();
            var batch_status = "ok";
            if (canceled)
                batch_status = "canceled";
            else if (failed + deferred > 0)
                batch_status = succeeded > 0 ? "partial" : failed > 0 ? "failed" : "deferred";
            root.set_string_member ("status", batch_status);
            root.set_int_member ("updated_count", updated);
            print_json (root);
            return canceled ? 130 : failed > 0 ? 1 : 0;
        }

        private void print_companion_progress (Services.InstallJob? job) {
            var phase = "preparing";
            int64? percent = null;
            switch (job?.step ?? Services.InstallJob.Step.NOTHING) {
            case Services.InstallJob.Step.DOWNLOADING:
                if (job.download_phase != Utils.Web.DownloadPhase.DOWNLOADING) {
                    phase = "waiting_for_download";
                } else if (job.progress != null) {
                    phase = "downloading";
                    percent = job.download_percentage;
                }
                break;
            case Services.InstallJob.Step.VERIFYING_SHARED:
            case Services.InstallJob.Step.LINKING:
            case Services.InstallJob.Step.EXTRACTING:
            case Services.InstallJob.Step.MOVING:
            case Services.InstallJob.Step.FINALIZING:
                phase = "installing";
                break;
            default:
                break;
            }
            var event = new Json.Object ();
            event.set_string_member ("phase", phase);
            set_optional_string (event, "slot", job == null || job.step == Services.InstallJob.Step.NOTHING ? "" :
                Path.get_basename (job.install_location));
            if (percent == null)
                event.set_null_member ("percent");
            else
                event.set_int_member ("percent", (!) percent);
            var node = new Json.Node (Json.NodeType.OBJECT);
            node.set_object (event);
            output_sink.write_stderr ("protonplus-progress-v1 %s\n".printf (Json.to_string (node, false)));
        }

        private void append_companion_restart_status (Json.Object root, Models.Launcher launcher,
            Services.SteamRestartStateStore state_store, Services.SteamRestartManager restart_manager,
            bool receipt_warning = false) {
            var saved = state_store.load ();
            var pending = restart_manager.companion_reports_pending (launcher.get_steam_restart_target (), saved.records);
            if (pending || (!receipt_warning && saved.error == null))
                root.set_boolean_member ("restart_pending", pending);
            if (saved.error != null) {
                root.set_string_member ("restart_warning", "restart_state_unreadable");
                output.error ("%s\n", saved.error);
            }
        }

        private static string companion_slot_status (ReturnCode code) {
            switch (code) {
            case ReturnCode.RUNNER_UPDATED: return "updated";
            case ReturnCode.NOTHING_TO_UPDATE: return "up_to_date";
            case ReturnCode.UPDATE_AVAILABLE: return "available";
            case ReturnCode.GAMING_ACTIVE:
            case ReturnCode.GAMING_STATE_UNKNOWN:
            case ReturnCode.RUNNERS_IN_USE:
            case ReturnCode.PROCESS_INSPECTION_FAILED: return "deferred";
            case ReturnCode.OPERATION_IN_PROGRESS: return "busy";
            case ReturnCode.INCOMPATIBLE_VARIANT:
            case ReturnCode.SLOT_CHANGED:
            case ReturnCode.SYMLINKED_TOOL_DIRECTORY:
            case ReturnCode.UNSUPPORTED_OPERATION:
            case ReturnCode.RELEASE_LOOKUP_CANCELLED: return "skipped";
            default: return "failed";
            }
        }

        private static string companion_slot_reason (ReturnCode code) {
            switch (code) {
            case ReturnCode.RUNNER_UPDATED:
            case ReturnCode.NOTHING_TO_UPDATE:
            case ReturnCode.UPDATE_AVAILABLE: return "";
            case ReturnCode.GAMING_ACTIVE: return "game_running";
            case ReturnCode.GAMING_STATE_UNKNOWN: return "game_state_unknown";
            case ReturnCode.RUNNERS_IN_USE: return "compatibility_process_active";
            case ReturnCode.PROCESS_INSPECTION_FAILED: return "process_state_unknown";
            case ReturnCode.OPERATION_IN_PROGRESS: return "operation_in_progress";
            case ReturnCode.INCOMPATIBLE_VARIANT: return "incompatible_variant";
            case ReturnCode.SLOT_CHANGED: return "slot_changed";
            case ReturnCode.SYMLINKED_TOOL_DIRECTORY: return "symlinked_slot";
            case ReturnCode.UNSUPPORTED_OPERATION: return "ownership_unverified";
            case ReturnCode.RELEASE_LOOKUP_CANCELLED: return "canceled";
            case ReturnCode.RELEASE_LOOKUP_TIMED_OUT: return "release_lookup_timeout";
            case ReturnCode.API_LIMIT_REACHED: return "rate_limited";
            case ReturnCode.FILESYSTEM_ERROR: return "filesystem_error";
            case ReturnCode.DOWNLOAD_FAILED: return "download_failed";
            case ReturnCode.EXTRACTION_FAILED: return "extraction_failed";
            case ReturnCode.INVALID_DATA: return "invalid_data";
            default: return "update_failed";
            }
        }

        private async int handle_install (string[] args) {
            var launcher = find_launcher (args[2]);
            if (launcher == null) {
                return 1;
            }

            var runner = find_runner (launcher, args[3]);
            if (runner == null) {
                return 1;
            }

            if (!runner.is_visible_in_catalog (Globals.SETTINGS)) {
                output.error (_ ("Enable niche tools in Preferences to install %s.\n"), runner.title);
                return 1;
            }

            if (runner is Models.Tools.TinkerGame || runner is Models.Tools.SteamTinkerLaunch)
                return yield handle_specialized_tool (runner, CMD_INSTALL);

            var provider_tool = get_provider_tool (runner, CMD_INSTALL);
            if (provider_tool == null) {
                return 1;
            }

            var use_latest = args.length >= 5 && args[4] == OPT_LATEST;
            return use_latest ? yield install_latest (provider_tool) : yield install_interactive (provider_tool);
        }

        private async int handle_uninstall (string[] args) {
            var launcher = find_launcher (args[2]);
            if (launcher == null) {
                return 1;
            }

            if (args[3] == OPT_ALL) {
                return yield uninstall_launcher_all (launcher);
            }

            var runner = find_runner (launcher, args[3]);
            if (runner == null) {
                return 1;
            }

            if (runner is Models.Tools.TinkerGame || runner is Models.Tools.SteamTinkerLaunch)
                return yield handle_specialized_tool (runner, CMD_UNINSTALL);

            var provider_tool = get_provider_tool (runner, CMD_UNINSTALL);
            if (provider_tool == null) {
                return 1;
            }

            var uninstall_all = args.length >= 5 && args[4] == OPT_ALL;
            return uninstall_all ? yield uninstall_runner_all (provider_tool) : yield uninstall_interactive (provider_tool);
        }

        private async int handle_update (string[] args) {
            if (args[2] == OPT_ALL) {
                return yield update_all ();
            }

            var launcher = find_launcher (args[2]);
            if (launcher == null) {
                return 1;
            }

            if (args.length >= 4) {
                var runner = find_runner (launcher, args[3]);
                if (runner == null) {
                    return 1;
                }

                if (runner is Models.Tools.TinkerGame || runner is Models.Tools.SteamTinkerLaunch)
                    return yield handle_specialized_tool (runner, CMD_UPDATE);

                var provider_tool = get_provider_tool (runner, CMD_UPDATE);
                if (provider_tool == null) {
                    return 1;
                }
                return yield update_runner (provider_tool);
            }
            return yield update_launcher (launcher);
        }

        private async int handle_specialized_tool (Models.Tool tool, string operation) {
            var catalog = tool.release_catalog;
            if (catalog == null)
                return 1;
            Models.Release release;
            if (tool is Models.Tools.TinkerGame && operation != CMD_INSTALL) {
                // Removal uses local ownership. The update workflow looks up its release.
                release = new Models.Release (tool.title, "", "", new Models.Assets.Asset ("", ""),
                    "", 0, "", "", Models.Release.Kind.TINKER_GAME);
            } else {
                var loaded = yield catalog.load (true);
                if (!loaded.succeeded || catalog.releases.size == 0)
                    return 1;
                release = catalog.releases[0];
            }
            var job = new Services.InstallJob (release, tool);
            // Legacy IDs always refer to the legacy product. Keep removal and
            // updates available, but direct new users to its successor.
            if (job.steam_tinker_launch_context != null) {
                if (operation == CMD_INSTALL) {
                    output.error (_("SteamTinkerLaunch is legacy. Install tinkergame for a new installation.\n"));
                    return 1;
                }
                if (operation == CMD_UPDATE)
                    yield Services.InstallationService.instance.refresh_steam_tinker_launch_release (job);
            }
            ReturnCode result;
            if (operation == CMD_UNINSTALL)
                result = yield job.remove ();
            else if (operation == CMD_UPDATE)
                result = yield job.update ();
            else
                result = yield job.install ();
            var success = result == ReturnCode.RUNNER_INSTALLED || result == ReturnCode.RUNNER_UPDATED ||
                result == ReturnCode.RUNNER_REMOVED || result == ReturnCode.NOTHING_TO_UPDATE;
            if (!success)
                output.error ("%s: %s\n", tool.title, job.error_message ?? get_return_code_message (result));
            return success ? 0 : 1;
        }

        private async int install_latest (Models.Tools.ProviderTool provider_tool) {
            var catalog = provider_tool.release_catalog;
            if (catalog == null)
                return 1;
            var result = yield catalog.fetch_latest_eligible_release ();
            if (!result.succeeded) {
                output.error (_ ("Error: Failed to load releases: %s\n"), get_return_code_message (result.code));
                return 1;
            }

            if (!result.has_release) {
                output.error (_ ("Error: No releases are available\n"));
                return 1;
            }

            output.info (_ ("Installing %s Latest...\n"), provider_tool.title);
            provider_tool.group.refresh_installed_state ();
            var job = create_install_job (
                result.require_release (), provider_tool, Services.InstallJob.Mode.LATEST
            );
            var code = yield job.install ();
            output.clear_progress ();
            var success = code == ReturnCode.RUNNER_INSTALLED;
            if (success)
                output.success (_ ("Successfully installed %s Latest\n"), provider_tool.title);
            else
                output.error (_ ("Error: Installation failed: %s\n"), get_return_code_message (code));
            return success ? 0 : 1;
        }

        private async int install_interactive (Models.Tools.ProviderTool provider_tool) {
            var catalog = provider_tool.release_catalog;
            if (catalog == null)
                return 1;
            var result = yield catalog.load (false);
            var cache_only = !result.succeeded || !NetworkMonitor.get_default ().get_network_available ();
            var stable_releases = new Gee.ArrayList<Models.Release> ();
            var cached_builds = new Gee.HashMap<Models.Release, Gee.List<Models.Variant>> ();
            foreach (var release in result.releases) {
                if (release.is_preview)
                    continue;
                if (cache_only) {
                    var variants = yield find_cached_builds (provider_tool, release);
                    if (variants.is_empty)
                        continue;
                    cached_builds.set (release, variants);
                }
                stable_releases.add (release);
            }
            if (stable_releases.is_empty) {
                if (cache_only) {
                    if (!result.succeeded)
                        output.error (_ ("Error: Failed to load releases: %s\n"), get_return_code_message (result.code));
                    output.error (_ ("Error: No cached release archives are available for this tool\n"));
                } else {
                    output.error (_ ("Error: No releases are available\n"));
                }
                return 1;
            }

            if (cache_only)
                output.warning (_ ("Showing releases with cached archives.\n"));
            output.header (_ ("Available releases for %s:\n"), provider_tool.title);
            var table = new Table ({ _ ("Number"), _ ("Release date"), _ ("Name") });
            for (var i = 0; i < stable_releases.size; i++) {
                var release = stable_releases[i];
                table.add ({ (i + 1).to_string (),
                    release.release_date != "" ? release.release_date : "—", release.title });
            }
            table.print (output);

            var index = read_user_selection (_ ("Select release number"), stable_releases.size);
            if (index < 0) {
                return 1;
            }

            var selected = stable_releases[index];
            var job = create_install_job (selected, provider_tool);
            job.require_cached_archive = cache_only;
            if (cache_only || provider_tool.definition.has_release_variant_sets) {
                var variants = cache_only ? cached_builds.get (selected)
                    : Models.VariantSelector.available_variants (selected, Globals.CPU_CAPABILITIES);
                var build_index = 0;
                if (variants.size > 1) {
                    var builds = new Table ({ _ ("Number"), _ ("Build") });
                    for (var variant_index = 0; variant_index < variants.size; variant_index++)
                        builds.add ({ (variant_index + 1).to_string (), Utils.safe_translate (variants[variant_index].name) });
                    builds.print (output);
                    build_index = read_user_selection (_ ("Select build number"), variants.size);
                    if (build_index < 0)
                        return 1;
                }
                if (cache_only || variants.size > 1) {
                    var variant = variants[build_index];
                    job.set_selected_variant (variant.name, variant.resolved_asset (), variant.id);
                }
            }
            output.info (_ ("Installing %s...\n"), selected.title);
            var code = yield job.install ();
            output.clear_progress ();
            var success = code == ReturnCode.RUNNER_INSTALLED;
            if (success)
                output.success (_ ("Successfully installed %s\n"), selected.title);
            else
                output.error (_ ("Error: Installation failed: %s\n"),
                    code == ReturnCode.DOWNLOAD_FAILED && job.error_message != null
                        ? job.error_message : get_return_code_message (code));
            return success ? 0 : 1;
        }

        private async Gee.List<Models.Variant> find_cached_builds (Models.Tools.ProviderTool tool,
            Models.Release release) {
            var cached = new Gee.ArrayList<Models.Variant> ();
            foreach (var variant in Models.VariantSelector.available_variants (release, Globals.CPU_CAPABILITIES)) {
                var asset = variant.resolved_asset ();
                if (asset != null && yield Services.ArchiveWorkflowSupport.has_cached_archive (tool.provider_id, release, asset))
                    cached.add (variant);
            }
            return cached;
        }

        private async int uninstall_interactive (Models.Tools.ProviderTool runner) {
            var installed = get_installed_entries (runner);
            if (installed.size == 0) {
                if (runner.group.storage_error != null) {
                    output.error ("%s — %s\n", runner.title, runner.group.storage_error);
                    return 1;
                }
                output.warning (_ ("No installed releases found for %s\n"), runner.title);
                return 0;
            }

            output.header (_ ("Installed releases for %s:\n"), runner.title);
            var table = new Table ({ _ ("Number"), _ ("Version"), _ ("Name") });
            for (var i = 0; i < installed.size; i++) {
                table.add ({ (i + 1).to_string (), installed[i].tag != "" ? installed[i].tag : "—",
                    installed[i].display_title });
            }
            table.print (output);

            var index = read_user_selection (_ ("Select release number"), installed.size);
            if (index < 0) {
                return 1;
            }

            return yield uninstall_single_release (runner, installed[index]);
        }

        private async int uninstall_runner_all (Models.Tools.ProviderTool runner) {
            var installed = get_installed_entries (runner);
            if (installed.size == 0) {
                if (runner.group.storage_error != null) {
                    output.error ("%s — %s\n", runner.title, runner.group.storage_error);
                    return 1;
                }
                output.warning (_ ("No installed releases found for %s\n"), runner.title);
                return 0;
            }

            output.info (_ ("Uninstalling all releases for %s...\n"), runner.title);
            var failed = runner.group.storage_error != null;
            if (failed)
                output.error ("%s — %s\n", runner.title, runner.group.storage_error);
            foreach (var entry in installed) {
                var code = yield uninstall_single_release (runner, entry);
                if (code != 0) {
                    failed = true;
                }
            }
            return failed ? 1 : 0;
        }

        private async int uninstall_launcher_all (Models.Launcher launcher) {
            output.info (_ ("Uninstalling all releases for launcher %s...\n"), launcher.title);
            var failed = false;
            foreach (var group in launcher.groups) {
                group.refresh_installed_state (false);
                if (group.storage_error != null) {
                    output.error ("%s — %s\n", group.title, group.storage_error);
                    failed = true;
                }
                foreach (var runner in group.tools) {
                    var provider_tool = runner as Models.Tools.ProviderTool;
                    if (provider_tool == null) {
                        continue;
                    }

                    var installed = get_installed_entries (provider_tool);
                    foreach (var entry in installed) {
                        var code = yield uninstall_single_release (provider_tool, entry);
                        if (code != 0) {
                            failed = true;
                        }
                    }
                }
            }
            return failed ? 1 : 0;
        }

        private async int uninstall_single_release (
            Models.Tools.ProviderTool runner,
            Models.InstalledToolEntry entry
        ) {
            var job = create_job (runner, entry);
            output.info (_ ("Uninstalling %s...\n"), entry.display_title);
            var code = yield job.remove ();
            var success = code == ReturnCode.RUNNER_REMOVED;
            if (success)
                output.success (_ ("Successfully uninstalled %s\n"), entry.display_title);
            else
                output.error (_ ("Error: Uninstallation failed: %s\n"), job.error_message ?? get_return_code_message (code));
            return success ? 0 : 1;
        }

        private async int update_all () {
            output.info (_ ("Updating all runners...\n"));
            return yield update_runner_batch (launchers, true);
        }

        private async int update_launcher (Models.Launcher launcher) {
            output.info (_ ("Updating runners for %s...\n"), launcher.title);
            var scoped = new Gee.LinkedList<Models.Launcher> ();
            scoped.add (launcher);
            return yield update_runner_batch (scoped);
        }

        private async int update_runner (Models.Tool runner) {
            var code = yield update_runner_with_progress (runner);
            switch (code) {
                case ReturnCode.RUNNER_UPDATED:
                    output.success (_ ("Successfully updated %s\n"), runner.title);
                    return 0;
                case ReturnCode.NOTHING_TO_UPDATE:
                    output.success (_ ("Already up to date: %s\n"), runner.title);
                    return 0;
                default:
                    output.error (_ ("Error: Failed to update %s: %s\n"), runner.title, get_return_code_message (code));
                    return 1;
            }
        }

        private Gee.LinkedList<Models.Tool> collect_latest_runners (Gee.LinkedList<Models.Launcher> scope) {
            var latest_runners = new Gee.LinkedList<Models.Tool> ();
            var collected_runner_ids = new Gee.HashSet<string> ();

            foreach (var launcher in scope) {
                foreach (var group in launcher.groups) {
                    group.refresh_installed_state (false);
                    foreach (var tool in Services.InstallationService.instance.get_update_candidates (group)) {
                        if (collected_runner_ids.add (tool.id))
                            latest_runners.add (tool);
                    }
                }
            }

            return latest_runners;
        }

        private async int update_runner_batch (Gee.LinkedList<Models.Launcher> scope, bool respect_schedule = false) {
            var request = new Services.ToolUpdateRequest (null, (runner) => {
                output.status (_ ("Updating %s...").printf (runner.title));
            });
            if (respect_schedule)
                request.schedule_policy = companion_policy ?? new Services.GamingUpdatePolicy ();
            var batch = yield Services.InstallationService.instance.update_batch (scope, request);
            if (batch.outcomes.is_empty && !batch.canceled) {
                output.success (_ ("Already up to date\n"));
                return 0;
            }

            output.clear_progress ();
            var failed = batch.canceled;
            foreach (var outcome in batch.outcomes) {
                if (outcome.updated)
                    output.success (_ ("Successfully updated %s\n"), outcome.tool.title);
                else if (outcome.code == ReturnCode.NOTHING_TO_UPDATE)
                    output.success (_ ("Already up to date: %s\n"), outcome.tool.title);
                else if (outcome.code == ReturnCode.INCOMPATIBLE_VARIANT || outcome.code == ReturnCode.DECKY_SCHEDULE_OWNER)
                    output.info ("%s — %s\n", outcome.tool.title, get_return_code_message (outcome.code));
                else {
                    output.error (_ ("Error: Failed to update %s: %s\n"), outcome.tool.title,
                        outcome.error ?? get_return_code_message (outcome.code));
                    failed = true;
                }
            }
            return failed ? 1 : 0;
        }

        private async ReturnCode update_runner_with_progress (Models.Tool runner) {
            output.status (_ ("Updating %s...").printf (runner.title));

            var code = yield Services.InstallationService.instance.update_installed_tool (runner);

            output.clear_progress ();
            return code;
        }

        private async bool load_launchers (bool read_only, bool detect_only = false) {
            if (fixture_launchers != null) {
                launchers = (!) fixture_launchers;
                return true;
            }
            if (detect_only) {
                launchers = yield Models.Launcher.detect_installed ();
                return true;
            }
            var success = yield Models.Launcher.get_all (read_only, out launchers);
            if (!success || launchers == null) {
                output.error (_ ("Error: Failed to load launchers\n"));
                return false;
            }
            return true;
        }

        private Models.Launcher? find_launcher (string launcher_id, bool show_available = true) {
            foreach (var launcher in launchers) {
                if (matches_launcher_id (launcher, launcher_id)) {
                    return launcher;
                }
            }
            output.error (_ ("Error: Launcher '%s' not found\n"), launcher_id);
            if (show_available)
                print_available_launchers ();
            return null;
        }

        private Models.Tool? find_runner (Models.Launcher launcher, string runner_id) {
            foreach (var group in launcher.groups) {
                foreach (var runner in group.tools) {
                    if (matches_runner_id (runner, runner_id)) {
                        return runner;
                    }
                }
            }
            output.error (_ ("Error: Tool '%s' not found\n"), runner_id);
            print_available_runners (launcher);
            return null;
        }

        private Gee.List<Models.InstalledToolEntry> get_installed_entries (
            Models.Tools.ProviderTool runner
        ) {
            runner.group.refresh_installed_state ();
            var entries = runner.group.get_installed_tool_snapshot ();
            var installed = new Gee.ArrayList<Models.InstalledToolEntry> ();

            foreach (var entry in entries) {
                if (runner.group.installed_tool_inventory.get_provider_tool_for_entry (entry) == runner)
                    installed.add (entry);
            }
            return installed;
        }

        public static string get_launcher_id (Models.Launcher launcher) {
            return launcher.instance_id;
        }

        public static string get_runner_id (Models.Tool runner) {
            return runner.provider_id;
        }

        public static bool matches_launcher_id (Models.Launcher launcher, string launcher_id) {
            return get_launcher_id (launcher) == launcher_id || get_legacy_launcher_id (launcher) == launcher_id;
        }

        public static bool matches_runner_id (Models.Tool runner, string runner_id) {
            return get_runner_id (runner) == runner_id || get_legacy_runner_id (runner) == runner_id;
        }

        private static string get_legacy_launcher_id (Models.Launcher launcher) {
            return "%s-%s".printf (launcher.title.down ().replace (" ", "-"), launcher.get_installation_type_title ().down ());
        }

        private static string get_legacy_runner_id (Models.Tool runner) {
            return runner.title.down ().replace (" ", "-");
        }

        private Services.InstallJob create_job (
            Models.Tools.ProviderTool runner,
            Models.InstalledToolEntry entry
        ) {
            var release = new Models.Release (
                entry.display_title, "", "", new Models.Assets.Asset ("", ""), "", 0, "", entry.release_id
            );
            return create_install_job (
                release, runner, Services.InstallJob.Mode.VERSIONED, entry.path
            );
        }

        /* Keep the actual CLI routing and InstallationService lifecycle in
         * place while allowing fixture jobs to cover cancellation and durable
         * transaction failures without a network request. */
        protected virtual Services.InstallJob create_install_job (
            Models.Release release,
            Models.Tools.ProviderTool provider_tool,
            Services.InstallJob.Mode mode = Services.InstallJob.Mode.VERSIONED,
            string? installation_location = null
        ) {
            return new Services.InstallJob (release, provider_tool, mode, installation_location);
        }

        private Models.Tools.ProviderTool? get_provider_tool (Models.Tool runner, string operation) {
            var provider_tool = runner as Models.Tools.ProviderTool;
            if (provider_tool == null) {
                output.error (_ ("Error: Tool '%s' does not support %s\n"), runner.title, operation);
            }
            return provider_tool;
        }

        protected virtual string? read_selection_input () {
            return stdin.read_line ();
        }

        private int read_user_selection (string prompt, int max) {
            output.info ("\n%s: ", prompt);
            output.flush_stdout ();
            var input = read_selection_input ()?.strip () ?? "";

            if (input == "") {
                return -1;
            }

            int selection;
            unowned string remainder;
            if (!int.try_parse (input, out selection, out remainder, 10) || remainder != "") {
                output.error (_ ("Error: Invalid input, please enter a number\n"));
                return -1;
            }

            if (selection <= 0 || selection > max) {
                output.error (_ ("Error: Selection out of range\n"));
                return -1;
            }
            return selection - 1;
        }

        private void print_usage () {
            output.header (_ ("Usage:\n"));
            output.info ("\n  protonplus <command> [options]\n\n");
            output.header (_ ("Commands:\n"));
            var table = new Table ({ _ ("Command"), _ ("Description") });
            table.add ({ "version, --version, -V", _ ("Show version") });
            table.add ({ "help, --help, -h", _ ("Show this help") });
            table.add ({ LIST_USAGE, _ ("List launchers or installed runners") });
            table.add ({ SEARCH_USAGE, _ ("Search available runners") });
            table.add ({ OUTDATED_USAGE, _ ("List available runner updates") });
            table.add ({ SYNC_USAGE, _ ("Refresh cached release metadata") });
            table.add ({ CMD_CLEANUP, _ ("Clear cached releases and downloads") });
            table.add ({ INSTALL_USAGE, _ ("Install runner") });
            table.add ({ UNINSTALL_USAGE, _ ("Uninstall runner") });
            table.add ({ UPDATE_USAGE, _ ("Update runner") });
            table.add ({ COMPANION_USAGE, _ ("Check or apply Decky companion updates") });
            table.add ({ COMPANION_SHORTCUT_USAGE, _ ("Show or create the ProtonPlus Steam shortcut") });
            table.add ({ STEAM_KEY_REPAIR_USAGE, _ ("Preview or resolve shared Steam compatibility keys") });
            table.print (output);
        }

        private void print_available_launchers () {
            output.header (_ ("\nAvailable launchers:\n"));
            print_launcher_table ();
        }

        private void print_launcher_table (bool leading_blank = true) {
            var table = new Table ({ _ ("Launcher ID"), _ ("Name") });
            foreach (var launcher in launchers)
                table.add ({ get_launcher_id (launcher), launcher.title });
            table.print (output, leading_blank);
        }

        private void print_available_runners (Models.Launcher launcher) {
            output.header (_ ("\nAvailable runners for %s:\n"), launcher.title);
            var table = new Table ({ _ ("Runner ID"), _ ("Name") });
            foreach (var group in launcher.groups) {
                foreach (var runner in group.tools) {
                    if (!runner.is_visible_in_catalog (Globals.SETTINGS))
                        continue;
                    table.add ({ get_runner_id (runner), runner.title });
                }
            }
            table.print (output);
        }

        private void on_progress_updated (Services.InstallJob job) {
            if (job.step == Services.InstallJob.Step.VERIFYING_SHARED || job.step == Services.InstallJob.Step.LINKING) {
                var stage = job.step == Services.InstallJob.Step.LINKING ? _("Linking") : _("Verifying shared files");
                output.progress ("%s... %s".printf (job.title, stage));
                return;
            }
            var speed = format_size ((int64) (job.speed_kbps * 1024));
            var progress = job.progress ?? "";

            string eta_text;
            if (job.seconds_remaining >= 0) {
                eta_text = _ ("ETA: %s").printf (format_time (job.seconds_remaining));
            } else {
                eta_text = _ ("ETA: --");
            }

            var label = job.state == Services.InstallJob.State.BUSY_UPDATING ? _ ("Updating") : _ ("Installing");

            output.progress ("%s %s... %s · %s (%s/s) [%s]".printf (
                label, job.title, job.download_status, progress, speed, eta_text));
        }

        private string format_time (double seconds) {
            int total_seconds = (int) seconds;
            int h = total_seconds / 3600;
            int m = (total_seconds % 3600) / 60;
            int s = total_seconds % 60;

            if (h > 0) {
                return _ ("%dh %dm %ds").printf (h, m, s);
            } else if (m > 0) {
                return _ ("%dm %ds").printf (m, s);
            } else {
                return _ ("%ds").printf (s);
            }
        }
    }
}
