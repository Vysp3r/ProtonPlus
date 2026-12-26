namespace ProtonPlus.Services {
    using ProtonPlus.Models;

    public enum SteamSessionState {
        STOPPED,
        STARTING,
        RUNNING,
        UPDATING,
        SHUTTING_DOWN,
        UNKNOWN
    }

    public enum SteamSessionBlocker {
        NONE,
        GAME_OR_COMPATIBILITY_PROCESS,
        STEAM_UPDATE_PROCESS,
        STARTUP_IN_PROGRESS,
        UNKNOWN_PROCESS_STATE
    }

    public enum SteamEvidenceLevel {
        NONE,
        HEURISTIC,
        CONFIRMED
    }

    public enum SteamSessionMode {
        UNKNOWN,
        STEAMOS_GAMING_MODE
    }

    public class SteamProcessGeneration : Object {
        public int pid { get; private set; }
        public int64 start_time_ticks { get; private set; }
        public string? boot_id { get; private set; }

        public SteamProcessGeneration (int pid, int64 start_time_ticks, string? boot_id) {
            this.pid = pid;
            this.start_time_ticks = start_time_ticks;
            this.boot_id = boot_id;
        }

        public string describe () {
            return ("%s:%" + int64.FORMAT + ":%d").printf (boot_id ?? "unknown-boot", start_time_ticks, pid);
        }
    }

    public class SteamSessionBlockerEvidence : Object {
        public SteamSessionBlocker blocker { get; private set; }
        public SteamEvidenceLevel confidence { get; private set; }
        public string detail { get; private set; }

        public SteamSessionBlockerEvidence (SteamSessionBlocker blocker, SteamEvidenceLevel confidence, string detail) {
            this.blocker = blocker;
            this.confidence = confidence;
            this.detail = detail;
        }
    }

    public class SteamRelaunchMetadata : Object {
        public string? desktop_entry_id { get; private set; }
        public string? desktop_entry_path { get; private set; }
        public string? flatpak_application_id { get; private set; }
        public bool steam_uri_handler_candidate { get; private set; }
        public string limitation { get; private set; }

        public SteamRelaunchMetadata (
            string? desktop_entry_id, string? desktop_entry_path, string? flatpak_application_id,
            bool steam_uri_handler_candidate, string limitation
        ) {
            this.desktop_entry_id = desktop_entry_id;
            this.desktop_entry_path = desktop_entry_path;
            this.flatpak_application_id = flatpak_application_id;
            this.steam_uri_handler_candidate = steam_uri_handler_candidate;
            this.limitation = limitation;
        }
    }

    public class SteamSessionSnapshot : Object {
        public string target_id { get; private set; }
        public SteamSessionState state { get; private set; }
        public bool matching_process_found { get; private set; }
        /* Zero denotes an unknown PID; it is not a valid Linux process ID. */
        public int main_process_pid { get; private set; }
        public bool main_process_pid_known { get { return main_process_pid > 0; } }
        public SteamProcessGeneration? generation { get; private set; }
        public string? flatpak_instance_id { get; private set; }
        public string? matching_executable_path { get; private set; }
        public SteamRelaunchMetadata relaunch { get; private set; }
        public Gee.List<SteamSessionBlockerEvidence> blockers { get; private set; }
        public SteamEvidenceLevel state_confidence { get; private set; }
        public SteamSessionMode session_mode { get; private set; }
        public Gee.List<string> diagnostics { get; private set; }

        public SteamSessionSnapshot (
            string target_id, SteamSessionState state, bool matching_process_found,
            int main_process_pid, SteamProcessGeneration? generation,
            string? flatpak_instance_id, string? matching_executable_path,
            SteamRelaunchMetadata relaunch, Gee.List<SteamSessionBlockerEvidence> blockers,
            SteamEvidenceLevel state_confidence, SteamSessionMode session_mode,
            Gee.List<string> diagnostics
        ) {
            this.target_id = target_id;
            this.state = state;
            this.matching_process_found = matching_process_found;
            this.main_process_pid = main_process_pid;
            this.generation = generation;
            this.flatpak_instance_id = flatpak_instance_id;
            this.matching_executable_path = matching_executable_path;
            this.relaunch = relaunch;
            this.blockers = blockers;
            this.state_confidence = state_confidence;
            this.session_mode = session_mode;
            this.diagnostics = diagnostics;
        }
    }

    /* Backends make every observation source fixtureable.  The service has no
     * process-control or filesystem-mutating member, by design. */
    public class SteamProcessRecord : Object {
        public int pid { get; private set; }
        public string executable_path { get; private set; }
        public string command_line { get; private set; }
        public int64 start_time_ticks { get; private set; }
        internal bool runtime_wrapper { get; private set; }
        internal int parent_pid { get; private set; }
        internal string? runtime_bootstrap_command { get; private set; }

        public SteamProcessRecord (int pid, string executable_path, string command_line, int64 start_time_ticks,
            int parent_pid = 0) {
            this.pid = pid;
            this.executable_path = normalize_executable_path (executable_path);
            this.command_line = command_line;
            this.start_time_ticks = start_time_ticks;
            this.parent_pid = parent_pid;
        }

        public SteamProcessRecord.from_proc (
            int pid, string executable_path, uint8[] command_line_bytes, int64 start_time_ticks,
            bool runtime_wrapper = false, int parent_pid = 0
        ) {
            this.pid = pid;
            this.executable_path = normalize_executable_path (executable_path);
            this.command_line = decode_proc_command_line (command_line_bytes);
            this.start_time_ticks = start_time_ticks;
            this.runtime_wrapper = runtime_wrapper;
            this.parent_pid = parent_pid;
            if (this.executable_path.has_suffix ("/steamrt64/steam"))
                runtime_bootstrap_command = decode_runtime_bootstrap_command (command_line_bytes);
        }

        private static string normalize_executable_path (string path) {
            /* Linux retains a running executable's path with this suffix when
             * Steam's updater replaces it. It is still the same live session. */
            const string DELETED_SUFFIX = " (deleted)";
            return path.has_suffix (DELETED_SUFFIX)
                ? path.substring (0, path.length - DELETED_SUFFIX.length) : path;
        }

        private static string decode_proc_command_line (uint8[] contents) {
            var decoded = new StringBuilder.sized (contents.length);
            foreach (var byte_value in contents)
                decoded.append_c (byte_value == 0 ? ' ' : (char) byte_value);
            return decoded.str.strip ();
        }

        private static string? decode_runtime_bootstrap_command (uint8[] contents) {
            int executable_end = 0;
            while (executable_end < contents.length && contents[executable_end] != 0)
                executable_end++;
            int flag_end = executable_end + 1;
            while (flag_end < contents.length && contents[flag_end] != 0)
                flag_end++;
            if (flag_end >= contents.length ||
                !Regex.match_simple ("^-steam-lifetime-fd=[0-9]+$",
                    decode_proc_command_line (contents[executable_end + 1:flag_end])))
                return null;
            return "%s %s".printf (decode_proc_command_line (contents[:executable_end]),
                decode_proc_command_line (contents[flag_end + 1:])).strip ();
        }
    }

    public class NativeProcessQuery : Object {
        public bool available { get; private set; }
        public Gee.List<SteamProcessRecord> processes { get; private set; }
        public string diagnostic { get; private set; }

        public NativeProcessQuery (bool available, Gee.List<SteamProcessRecord>? processes = null, string diagnostic = "") {
            this.available = available;
            this.processes = processes ?? new Gee.ArrayList<SteamProcessRecord> ();
            this.diagnostic = diagnostic;
        }

        public static NativeProcessQuery from_companion_output (string output) throws Error {
            var processes = new Gee.ArrayList<SteamProcessRecord> ();
            if (output == "")
                return new NativeProcessQuery (true, processes);
            foreach (var line in output.chomp ().split ("\n")) {
                var fields = line.split ("\t");
                int pid = 0;
                int64 started = 0;
                if (fields.length != 5 || !int.try_parse (fields[0], out pid) || pid <= 0 ||
                    !int64.try_parse (fields[1], out started) || started <= 0 ||
                    (fields[4] != "client" && fields[4] != "wrapper"))
                    throw new IOError.INVALID_DATA ("Malformed native Steam process observation.");
                var executable = Base64.decode (fields[2]);
                var command = Base64.decode (fields[3]);
                if (executable.length == 0 || command.length == 0 ||
                    Base64.encode (executable) != fields[2] || Base64.encode (command) != fields[3])
                    throw new IOError.INVALID_DATA ("Malformed native Steam executable or command line.");
                var path = Utils.bytes_to_string (executable);
                if (!Path.is_absolute (path) || path.length != executable.length)
                    throw new IOError.INVALID_DATA ("Malformed native Steam executable path.");
                processes.add (new SteamProcessRecord.from_proc (pid, path, command, started, fields[4] == "wrapper"));
            }
            return new NativeProcessQuery (true, processes);
        }
    }

    public class FlatpakProcessRecord : Object {
        public string instance_id { get; private set; }
        public string application_id { get; private set; }
        public int wrapper_pid { get; private set; }
        public int child_pid { get; private set; }
        public string app_path { get; private set; }
        public string original_app_path { get; private set; }

        public FlatpakProcessRecord (string instance_id, string application_id, int wrapper_pid, int child_pid,
            string app_path = "", string original_app_path = "") {
            this.instance_id = instance_id;
            this.application_id = application_id;
            this.wrapper_pid = wrapper_pid;
            this.child_pid = child_pid;
            this.app_path = app_path;
            this.original_app_path = original_app_path;
        }
    }

    public class FlatpakProcessQuery : Object {
        public bool available { get; private set; }
        public Gee.List<FlatpakProcessRecord> processes { get; private set; }
        public string diagnostic { get; private set; }

        public FlatpakProcessQuery (bool available, Gee.List<FlatpakProcessRecord>? processes = null, string diagnostic = "") {
            this.available = available;
            this.processes = processes ?? new Gee.ArrayList<FlatpakProcessRecord> ();
            this.diagnostic = diagnostic;
        }

        public static FlatpakProcessQuery from_command_result (Utils.CommandResult result) {
            if (result.exit_status != 0)
                return new FlatpakProcessQuery (false, null, "flatpak ps is unavailable (%d).".printf (result.exit_status));
            var processes = new Gee.ArrayList<FlatpakProcessRecord> ();
            foreach (var line in result.stdout.split ("\n")) {
                if (line.strip () == "")
                    continue;
                var fields = line.split ("\t");
                var wrapper_pid = 0;
                var child_pid = 0;
                if (fields.length < 4 || (fields.length > 5 && fields.length != 7) || fields[0] == ""
                    || !int.try_parse (fields[2], out wrapper_pid)
                    || !int.try_parse (fields[3], out child_pid))
                    return new FlatpakProcessQuery (false, processes, "flatpak ps returned incomplete process metadata.");

                // Runtime-only sandboxes have a runtime ID and no application ID.
                if (fields[1] == "") {
                    if (fields.length == 5 && fields[4] != "")
                        continue;
                    return new FlatpakProcessQuery (false, processes, "flatpak ps returned a sandbox with no application or runtime ID.");
                }
                var app_path = fields.length == 7 ? fields[5] : "";
                var original_app_path = fields.length == 7 ? fields[6] : "";
                processes.add (new FlatpakProcessRecord (fields[0], fields[1], wrapper_pid, child_pid,
                    app_path, original_app_path));
            }
            return new FlatpakProcessQuery (true, processes);
        }
    }

    public class SteamDesktopEntry : Object {
        public string id { get; private set; }
        public string path { get; private set; }
        public bool supports_steam_uri { get; private set; }

        public SteamDesktopEntry (string id, string path, bool supports_steam_uri) {
            this.id = id;
            this.path = path;
            this.supports_steam_uri = supports_steam_uri;
        }
    }

    public interface SteamSessionBackend : Object {
        public abstract string? get_boot_id ();
        public abstract int64 get_monotonic_time_usec ();
        public abstract int64 get_clock_ticks_per_second ();
        public abstract NativeProcessQuery query_native_processes ();
        public abstract FlatpakProcessQuery query_flatpak_processes ();
        public abstract SteamDesktopEntry? find_desktop_entry (string? id);
        public abstract bool is_steamos_gaming_mode ();
    }

    private class HostSteamSessionBackend : Object, SteamSessionBackend {
        private bool companion_host_probe;

        public HostSteamSessionBackend (bool companion_host_probe = false) {
            this.companion_host_probe = companion_host_probe;
        }

        public string? get_boot_id () {
            if (companion_host_probe && Globals.IS_FLATPAK) {
                try {
                    return Utils.System.query_process ({ "flatpak-spawn", "--host", "/usr/bin/cat",
                        "/proc/sys/kernel/random/boot_id" }, "Unable to read the host boot ID.", 2500).strip ();
                } catch (Error e) {
                    return null;
                }
            }

            string content;
            try {
                FileUtils.get_contents ("/proc/sys/kernel/random/boot_id", out content);
                return content.strip ();
            } catch (FileError e) {
                return null;
            }
        }

        public int64 get_monotonic_time_usec () {
            return get_monotonic_time ();
        }

        public int64 get_clock_ticks_per_second () {
            var ticks = Posix.sysconf (Posix._SC_CLK_TCK);
            return ticks > 0 ? ticks : 0;
        }

        public NativeProcessQuery query_native_processes () {
            if (companion_host_probe)
                return query_companion_native_anchors ();
            var processes = new Gee.ArrayList<SteamProcessRecord> ();
            try {
                var directory = File.new_for_path ("/proc").enumerate_children ("standard::name", FileQueryInfoFlags.NONE, null);
                FileInfo? info;
                while ((info = directory.next_file (null)) != null) {
                    var name = info.get_name ();
                    if (name.length == 0 || !name.get_char (0).isdigit ())
                        continue;
                    var pid = int.parse (name);
                    var root = "/proc/%d".printf (pid);
                    uint8[] command;
                    try {
                        FileUtils.get_data (Path.build_filename (root, "cmdline"), out command);
                    } catch (FileError e) {
                        continue;
                    }
                    string executable;
                    try {
                        executable = FileUtils.read_link (Path.build_filename (root, "exe"));
                    } catch (FileError e) {
                        continue;
                    }
                    int parent_pid;
                    var start_time = read_process_stat (Path.build_filename (root, "stat"), out parent_pid);
                    processes.add (new SteamProcessRecord.from_proc (pid, executable, command, start_time, false, parent_pid));
                }
                return new NativeProcessQuery (true, processes);
            } catch (Error e) {
                return new NativeProcessQuery (false, processes, "Unable to inspect /proc: %s".printf (e.message));
            }
        }

        // A Flatpak PID namespace cannot establish that host Steam stopped.
        // For recording tool changes, observe only same-user Steam anchors.
        // The independently scoped compatibility process guard handles games.
        internal const string COMPANION_PROCESS_QUERY = """
set -f
uid=$(/usr/bin/id -u) || exit 70
pids=$(/usr/bin/pgrep -x -u "$uid" steam)
case $? in
    0) [ -n "$pids" ] || exit 70 ;;
    1) [ -z "$pids" ] || exit 70; exit 0 ;;
    *) exit 70 ;;
esac
for pid in $pids; do
    root=/proc/$pid
    before=$(/usr/bin/cat "$root/stat") || exit 70
    set -- ${before##*) }
    case $1 in Z|X) continue ;; esac
    start=${20}
    # Encode the link target verbatim, without readlink's output delimiter.
    exe=$(/usr/bin/readlink -n "$root/exe" | /usr/bin/base64 -w0) || exit 70
    cmd=$(/usr/bin/base64 -w0 "$root/cmdline") || exit 70
    [ -n "$exe" ] && [ -n "$cmd" ] || exit 70
    role=client
    # Steam's outer Runtime process owns this direct child. The inner
    # Steam client has the same executable and command line and can restart
    # while this wrapper and its Runtime container survive.
    path=$(printf '%s' "$exe" | /usr/bin/base64 -d)
    case "$path" in
        */steamrt64/steam)
            for child in $(/usr/bin/cat "$root/task/$pid/children" 2>/dev/null); do
                helper=$(/usr/bin/readlink "/proc/$child/exe" 2>/dev/null)
                if [ "$helper" = "${path%/steam}/pv-runtime/steam-runtime-steamrt/pressure-vessel/libexec/steam-runtime-tools-0/srt-client-container" ]; then
                    role=wrapper
                    break
                fi
            done ;;
    esac
    after=$(/usr/bin/cat "$root/stat") || exit 70
    set -- ${after##*) }
    [ "$start" = "${20}" ] || exit 70
    printf '%s\t%s\t%s\t%s\t%s\n' "$pid" "$start" "$exe" "$cmd" "$role"
done
""";

        private NativeProcessQuery query_companion_native_anchors () {
            try {
                string[] command = Globals.IS_FLATPAK
                    ? new string[] { "flatpak-spawn", "--host", "/bin/sh", "-c", COMPANION_PROCESS_QUERY }
                    : new string[] { "/bin/sh", "-c", COMPANION_PROCESS_QUERY };
                var output = Utils.System.query_process (command, "Unable to observe native Steam.", 2500);
                return NativeProcessQuery.from_companion_output (output);
            } catch (Error e) {
                return new NativeProcessQuery (false, null, e.message);
            }
        }

        private int64 read_process_stat (string path, out int parent_pid) {
            parent_pid = 0;
            string stat;
            try {
                FileUtils.get_contents (path, out stat);
                var closing = stat.last_index_of_char (')');
                if (closing < 0)
                    return 0;
                var fields = stat.substring (closing + 1).strip ().split (" ");
                if (fields.length <= 19)
                    return 0;
                parent_pid = int.parse (fields[1]);
                return int64.parse (fields[19]);
            } catch (FileError e) {
                return 0;
            }
        }

        public FlatpakProcessQuery query_flatpak_processes () {
            return FlatpakProcessQuery.from_command_result (Utils.System.query_flatpak_application_processes ());
        }

        public SteamDesktopEntry? find_desktop_entry (string? id) {
            if (id == null || id == "")
                return null;
            var paths = new string[] {
                Path.build_filename (Environment.get_user_data_dir (), "applications", id),
                Path.build_filename ("/usr/share/applications", id)
            };
            foreach (var path in paths) {
                if (!FileUtils.test (path, FileTest.IS_REGULAR))
                    continue;
                string content;
                try {
                    FileUtils.get_contents (path, out content);
                    return new SteamDesktopEntry (id, path, content.contains ("x-scheme-handler/steam"));
                } catch (FileError e) {
                    continue;
                }
            }
            return null;
        }

        public bool is_steamos_gaming_mode () {
            return Utils.System.is_gamescope_session (Environment.get_variable ("XDG_CURRENT_DESKTOP"),
                Environment.get_variable ("XDG_SESSION_DESKTOP"), Environment.get_variable ("DESKTOP_SESSION"));
        }
    }

    public class SteamSessionService : Object {
        private const int64 STARTING_WINDOW_USEC = 5 * 1000 * 1000;
        private SteamSessionBackend backend;
        private Gee.ArrayList<SteamRestartTarget> monitored_targets = new Gee.ArrayList<SteamRestartTarget> ();
        private Gee.HashMap<string, SteamSessionSnapshot> previous_monitored_snapshots = new Gee.HashMap<string, SteamSessionSnapshot> ();
        private uint monitoring_source_id = 0;
        private uint monitoring_generation;
        private bool poll_in_flight;

        private class ProcessEvidence : Object {
            private SteamSessionBackend backend;
            private NativeProcessQuery? native_query;
            private FlatpakProcessQuery? flatpak_query;
            private bool boot_id_read;
            private string? boot_id;

            public ProcessEvidence (SteamSessionBackend backend) {
                this.backend = backend;
            }

            public NativeProcessQuery native_processes () {
                if (native_query == null)
                    native_query = backend.query_native_processes ();
                return (!) native_query;
            }

            public FlatpakProcessQuery flatpak_processes () {
                if (flatpak_query == null)
                    flatpak_query = backend.query_flatpak_processes ();
                return (!) flatpak_query;
            }

            public string? get_boot_id () {
                if (!boot_id_read) {
                    boot_id = backend.get_boot_id ();
                    boot_id_read = true;
                }
                return boot_id;
            }
        }

        private static SteamSessionService? _instance;
        public static SteamSessionService instance {
            get {
                if (_instance == null)
                    _instance = new SteamSessionService ();
                return (!) _instance;
            }
        }

        public signal void state_changed (SteamRestartTarget target, SteamSessionSnapshot snapshot);

        public SteamSessionService (SteamSessionBackend? backend = null) {
            this.backend = backend ?? new HostSteamSessionBackend ();
        }

        internal SteamSessionService.for_companion () {
            this (new HostSteamSessionBackend (true));
        }

        internal SteamSessionService create_unmonitored_session () {
            return new SteamSessionService (backend);
        }

        public bool is_monitoring { get { return monitoring_source_id != 0; } }

        public void watch_target (SteamRestartTarget target) {
            foreach (var existing in monitored_targets) {
                if (existing.id == target.id)
                    return;
            }
            monitored_targets.add (target);
        }

        public SteamSessionSnapshot inspect (SteamRestartTarget target) {
            return inspect_with_evidence (target, new ProcessEvidence (backend));
        }

        private SteamSessionSnapshot inspect_with_evidence (SteamRestartTarget target, ProcessEvidence evidence) {
            var diagnostics = new Gee.ArrayList<string> ();
            var blockers = new Gee.ArrayList<SteamSessionBlockerEvidence> ();
            var relaunch = get_relaunch_metadata (target);
            var session_mode = backend.is_steamos_gaming_mode ()
                ? SteamSessionMode.STEAMOS_GAMING_MODE : SteamSessionMode.UNKNOWN;

            switch (target.installation_kind) {
            case SteamInstallationKind.FLATPAK:
                return inspect_flatpak (target, relaunch, blockers, diagnostics, session_mode, evidence);
            case SteamInstallationKind.NATIVE:
            case SteamInstallationKind.SNAP:
                return inspect_native (target, relaunch, blockers, diagnostics, session_mode, evidence);
            default:
                diagnostics.add ("This target has no reliable process observation strategy.");
                blockers.add (new SteamSessionBlockerEvidence (SteamSessionBlocker.UNKNOWN_PROCESS_STATE, SteamEvidenceLevel.CONFIRMED, diagnostics[0]));
                return snapshot (target, SteamSessionState.UNKNOWN, false, 0, null, null, null, relaunch, blockers, SteamEvidenceLevel.NONE, session_mode, diagnostics);
            }
        }

        public void start_monitoring () {
            if (monitoring_source_id != 0)
                return;
            monitoring_source_id = Timeout.add_seconds (5, () => {
                poll_monitored_async.begin ();
                return Source.CONTINUE;
            });
        }

        public void stop_monitoring () {
            if (monitoring_source_id != 0) {
                Source.remove (monitoring_source_id);
                monitoring_source_id = 0;
            }
            monitoring_generation++;
            previous_monitored_snapshots.clear ();
        }

        public async void poll_monitored_async () {
            if (!is_monitoring || poll_in_flight || monitored_targets.is_empty)
                return;
            poll_in_flight = true;
            var generation = monitoring_generation;
            var targets = monitored_targets.to_array ();
            var observations = new Gee.ArrayList<SteamSessionSnapshot> ();
            var context = MainContext.ref_thread_default ();
            SourceFunc resume = poll_monitored_async.callback;
            new Thread<void> ("steam-session-poll", () => {
                var evidence = new ProcessEvidence (backend);
                foreach (var target in targets)
                    observations.add (inspect_with_evidence (target, evidence));
                var dispatch = new IdleSource ();
                dispatch.set_callback ((owned) resume);
                dispatch.attach (context);
            });
            yield;
            for (var index = 0; index < targets.length; index++) {
                if (generation != monitoring_generation)
                    break;
                publish_observation (targets[index], observations[index]);
            }
            poll_in_flight = false;
        }

        public void poll_monitored () {
            if (is_monitoring) {
                poll_monitored_async.begin ();
                return;
            }
            var evidence = new ProcessEvidence (backend);
            foreach (var target in monitored_targets.to_array ())
                publish_observation (target, inspect_with_evidence (target, evidence));
        }

        private void publish_observation (SteamRestartTarget target, SteamSessionSnapshot snapshot) {
            var observed = snapshot;
            var previous = previous_monitored_snapshots.get (target.id);
            if (previous != null && previous.matching_process_found
                && observed.state == SteamSessionState.STOPPED) {
                observed = new SteamSessionSnapshot (
                    observed.target_id, SteamSessionState.SHUTTING_DOWN, false, 0, null,
                    observed.flatpak_instance_id, observed.matching_executable_path,
                    observed.relaunch, observed.blockers, SteamEvidenceLevel.HEURISTIC,
                    observed.session_mode,
                    observed.diagnostics
                );
                observed.diagnostics.add ("A previously observed Steam anchor disappeared during monitoring.");
            }
            previous_monitored_snapshots.set (target.id, observed);
            state_changed (target, observed);
        }

        private SteamSessionSnapshot inspect_native (
            SteamRestartTarget target, SteamRelaunchMetadata relaunch,
            Gee.List<SteamSessionBlockerEvidence> blockers, Gee.List<string> diagnostics,
            SteamSessionMode session_mode, ProcessEvidence evidence
        ) {
            var query = evidence.native_processes ();
            if (!query.available) {
                diagnostics.add (query.diagnostic);
                blockers.add (new SteamSessionBlockerEvidence (SteamSessionBlocker.UNKNOWN_PROCESS_STATE, SteamEvidenceLevel.CONFIRMED, query.diagnostic));
                return snapshot (target, SteamSessionState.UNKNOWN, false, 0, null, null, null, relaunch, blockers, SteamEvidenceLevel.NONE, session_mode, diagnostics);
            }

            var anchors = new Gee.ArrayList<SteamProcessRecord> ();
            foreach (var process in query.processes) {
                if (is_associated (target, process))
                    collect_blocker (target, process, blockers);
                if (process.runtime_wrapper || !is_anchor (target, process))
                    continue;
                anchors.add (process);
            }

            SteamProcessRecord? anchor = null;
            var runtime_update_transition = false;
            var runtime_lifetime_pair = false;
            if (anchors.size == 1)
                anchor = anchors[0];
            else if (anchors.size > 1) {
                anchor = select_runtime_duplicate_anchor (anchors);
                if (anchor == null) {
                    anchor = select_runtime_lifetime_anchor (anchors, query.processes);
                    runtime_lifetime_pair = anchor != null;
                }
                if (anchor == null) {
                    anchor = select_runtime_update_anchor (anchors);
                    runtime_update_transition = anchor != null;
                }
                if (anchor == null) {
                    diagnostics.add ("More than one native Steam anchor matched this physical target.");
                    blockers.add (new SteamSessionBlockerEvidence (SteamSessionBlocker.UNKNOWN_PROCESS_STATE, SteamEvidenceLevel.CONFIRMED, diagnostics[diagnostics.size - 1]));
                    return snapshot (target, SteamSessionState.UNKNOWN, true, 0, null, null, null, relaunch, blockers, SteamEvidenceLevel.NONE, session_mode, diagnostics);
                }
                diagnostics.add (runtime_update_transition
                    ? "Native Steam Runtime client and update UI anchors were identified during an update handoff."
                    : runtime_lifetime_pair
                        ? "Native Steam Runtime bootstrap and client matched by their arguments and process ancestry."
                        : "Multiple native Steam Runtime anchors shared the same executable and command line; selected the earliest process generation.");
            }
            if (anchor == null) {
                diagnostics.add ("No native Steam anchor matched the target root.");
                return snapshot (target, SteamSessionState.STOPPED, false, 0, null, null, null, relaunch, blockers, SteamEvidenceLevel.CONFIRMED, session_mode, diagnostics);
            }

            var boot_id = evidence.get_boot_id ();
            if (anchor.start_time_ticks <= 0 || boot_id == null) {
                diagnostics.add ("Steam anchor was found, but generation metadata is incomplete.");
                blockers.add (new SteamSessionBlockerEvidence (SteamSessionBlocker.UNKNOWN_PROCESS_STATE, SteamEvidenceLevel.CONFIRMED, diagnostics[diagnostics.size - 1]));
                return snapshot (target, SteamSessionState.UNKNOWN, true, anchor.pid, null, null, anchor.executable_path, relaunch, blockers, SteamEvidenceLevel.HEURISTIC, session_mode, diagnostics);
            }

            var generation = new SteamProcessGeneration (anchor.pid, anchor.start_time_ticks, boot_id);
            var state = SteamSessionState.RUNNING;
            if (runtime_update_transition || is_explicit_updater (anchor)) {
                state = SteamSessionState.UPDATING;
                blockers.add (new SteamSessionBlockerEvidence (SteamSessionBlocker.STEAM_UPDATE_PROCESS, SteamEvidenceLevel.HEURISTIC, "Steam anchor command identifies update/bootstrap activity."));
            } else if (is_recent (anchor)) {
                state = SteamSessionState.STARTING;
                blockers.add (new SteamSessionBlockerEvidence (SteamSessionBlocker.STARTUP_IN_PROGRESS, SteamEvidenceLevel.HEURISTIC, "Steam anchor has not passed the configured stabilization window."));
            }
            diagnostics.add ("Native Steam anchor identified from executable and target-root evidence.");
            return snapshot (target, state, true, anchor.pid, generation, null, anchor.executable_path, relaunch, blockers, SteamEvidenceLevel.CONFIRMED, session_mode, diagnostics);
        }

        private SteamSessionSnapshot inspect_flatpak (
            SteamRestartTarget target, SteamRelaunchMetadata relaunch,
            Gee.List<SteamSessionBlockerEvidence> blockers, Gee.List<string> diagnostics,
            SteamSessionMode session_mode, ProcessEvidence evidence
        ) {
            var query = evidence.flatpak_processes ();
            if (!query.available) {
                diagnostics.add (query.diagnostic);
                blockers.add (new SteamSessionBlockerEvidence (SteamSessionBlocker.UNKNOWN_PROCESS_STATE, SteamEvidenceLevel.CONFIRMED, query.diagnostic));
                return snapshot (target, SteamSessionState.UNKNOWN, false, 0, null, null, null, relaunch, blockers, SteamEvidenceLevel.NONE, session_mode, diagnostics);
            }
            FlatpakProcessRecord? match = null;
            var runtime_processes = new Gee.ArrayList<FlatpakProcessRecord> ();
            foreach (var process in query.processes) {
                if (process.application_id != target.flatpak_application_id)
                    continue;
                if (is_flatpak_steam_runtime (process, target)) {
                    runtime_processes.add (process);
                    continue;
                }
                if (match != null) {
                    diagnostics.add ("More than one Flatpak Steam instance matched the exact application ID.");
                    return snapshot (target, SteamSessionState.UNKNOWN, true, 0, null, null, null, relaunch, blockers, SteamEvidenceLevel.NONE, session_mode, diagnostics);
                }
                match = process;
            }
            foreach (var process in runtime_processes) {
                // Pressure Vessel inherits Steam's app ID. Keep the launcher
                // instance as the identity and wait for every sandbox to exit.
                if (match == null || process.original_app_path == "" || process.original_app_path != match.app_path) {
                    diagnostics.add ("A Steam Runtime sandbox has no matching Flatpak Steam launcher instance.");
                    return snapshot (target, SteamSessionState.UNKNOWN, true, 0, null, null, null, relaunch, blockers, SteamEvidenceLevel.NONE, session_mode, diagnostics);
                }
            }
            if (match == null) {
                diagnostics.add ("No Flatpak Steam process matched the exact application ID.");
                return snapshot (target, SteamSessionState.STOPPED, false, 0, null, null, null, relaunch, blockers, SteamEvidenceLevel.CONFIRMED, session_mode, diagnostics);
            }
            var pid = match.child_pid > 0 ? match.child_pid : match.wrapper_pid;
            var generation = new SteamProcessGeneration (pid, 0, evidence.get_boot_id ());
            diagnostics.add ("Flatpak Steam process matched the exact application ID; UI readiness is not inferred.");
            return snapshot (target, SteamSessionState.RUNNING, true, pid, generation, match.instance_id, null, relaunch, blockers, SteamEvidenceLevel.CONFIRMED, session_mode, diagnostics);
        }

        private bool is_flatpak_steam_runtime (FlatpakProcessRecord process, SteamRestartTarget target) {
            if (!process.app_path.has_suffix ("/app") || Filename.canonicalize (process.app_path) != process.app_path)
                return false;
            var sandbox = Path.get_dirname (process.app_path);
            return Path.get_basename (sandbox).has_prefix ("tmp-")
                && Path.get_dirname (sandbox) == Path.build_filename (target.data_root,
                    "steamrt64", "pv-runtime", "steam-runtime-steamrt", "var");
        }

        private SteamSessionSnapshot snapshot (
            SteamRestartTarget target, SteamSessionState state, bool found, int pid,
            SteamProcessGeneration? generation, string? instance, string? executable,
            SteamRelaunchMetadata relaunch, Gee.List<SteamSessionBlockerEvidence> blockers,
            SteamEvidenceLevel confidence, SteamSessionMode session_mode,
            Gee.List<string> diagnostics
        ) {
            return new SteamSessionSnapshot (target.id, state, found, pid, generation, instance, executable,
                                             relaunch, blockers, confidence, session_mode, diagnostics);
        }

        private SteamRelaunchMetadata get_relaunch_metadata (SteamRestartTarget target) {
            var entry = backend.find_desktop_entry (target.desktop_entry_id);
            var limitation = "Candidate metadata only; this phase does not execute a relaunch strategy.";
            if (target.installation_kind == SteamInstallationKind.CUSTOM || target.installation_kind == SteamInstallationKind.UNKNOWN)
                limitation = "Custom or unknown Steam environments have no supported relaunch inference.";
            return new SteamRelaunchMetadata (entry != null ? entry.id : target.desktop_entry_id,
                                               entry != null ? entry.path : null,
                                               target.flatpak_application_id,
                                               entry != null && entry.supports_steam_uri,
                                               limitation);
        }

        private bool is_anchor (SteamRestartTarget target, SteamProcessRecord process) {
            if (!is_associated (target, process))
                return false;
            return Path.get_basename (process.executable_path).down () == "steam";
        }

        /* Current native Steam Runtime can retain a bootstrap Steam process
         * alongside the client process.  It is safe to collapse only this
         * exact, documented shape: every candidate must be the same executable
         * with the same Runtime invocation.  Any other multiplicity remains
         * ambiguous rather than risking a restart against the wrong client. */
        private SteamProcessRecord? select_runtime_duplicate_anchor (Gee.List<SteamProcessRecord> candidates) {
            SteamProcessRecord? selected = null;
            foreach (var candidate in candidates) {
                if (!candidate.command_line.contains ("-srt-logger-opened"))
                    return null;
                if (selected != null) {
                    var current = (!) selected;
                    if (candidate.executable_path != current.executable_path
                        || candidate.command_line != current.command_line)
                        return null;
                    if (candidate.start_time_ticks > current.start_time_ticks
                        || (candidate.start_time_ticks == current.start_time_ticks && candidate.pid > current.pid))
                        continue;
                }
                selected = candidate;
            }
            return selected;
        }

        // Newer Steam Runtime clients add a lifetime FD to the bootstrap's
        // arguments. The process tree must tie the pair to the same session.
        private SteamProcessRecord? select_runtime_lifetime_anchor (Gee.List<SteamProcessRecord> candidates,
            Gee.List<SteamProcessRecord> processes) {
            if (candidates.size != 2)
                return null;
            var bootstrap = candidates[0];
            var client = candidates[1];
            if (bootstrap.runtime_bootstrap_command != null) {
                bootstrap = candidates[1];
                client = candidates[0];
            }
            if (bootstrap.executable_path != client.executable_path ||
                !bootstrap.command_line.contains ("-srt-logger-opened") ||
                client.runtime_bootstrap_command != bootstrap.command_line)
                return null;

            var by_pid = new Gee.HashMap<int, SteamProcessRecord> ();
            foreach (var process in processes)
                by_pid.set (process.pid, process);
            var descendant = client;
            for (int remaining = by_pid.size; remaining > 0; remaining--) {
                var parent = by_pid.get (descendant.parent_pid);
                if (parent == null || parent.start_time_ticks <= 0 ||
                    parent.start_time_ticks > descendant.start_time_ticks)
                    return null;
                if (parent == bootstrap)
                    return bootstrap;
                descendant = parent;
            }
            return null;
        }

        /* During a self-update Steam can run its ordinary Runtime anchor and a
         * child update-UI anchor from the same executable.  This shape is not
         * a stable running client, but it is specific enough to classify as an
         * update instead of losing the lifecycle in generic ambiguity. */
        private SteamProcessRecord? select_runtime_update_anchor (Gee.List<SteamProcessRecord> candidates) {
            var regular = new Gee.ArrayList<SteamProcessRecord> ();
            string? executable = null;
            var updater_found = false;
            foreach (var candidate in candidates) {
                if (!candidate.command_line.contains ("-srt-logger-opened"))
                    return null;
                if (executable != null && candidate.executable_path != (!) executable)
                    return null;
                executable = candidate.executable_path;
                if (is_explicit_updater (candidate))
                    updater_found = true;
                else
                    regular.add (candidate);
            }
            if (!updater_found)
                return null;
            if (regular.size == 1)
                return regular[0];
            if (regular.size > 1)
                return select_runtime_duplicate_anchor (regular);

            SteamProcessRecord? selected = null;
            foreach (var candidate in candidates) {
                if (selected == null
                    || candidate.start_time_ticks < ((!) selected).start_time_ticks
                    || (candidate.start_time_ticks == ((!) selected).start_time_ticks
                        && candidate.pid < ((!) selected).pid))
                    selected = candidate;
            }
            return selected;
        }

        private bool is_associated (SteamRestartTarget target, SteamProcessRecord process) {
            return process.executable_path == target.data_root
                   || process.executable_path.has_prefix (target.data_root + "/")
                   || process.command_line.contains (target.data_root);
        }

        private void collect_blocker (SteamRestartTarget target, SteamProcessRecord process, Gee.List<SteamSessionBlockerEvidence> blockers) {
            var executable = Path.get_basename (process.executable_path).down ();
            var command = process.command_line.down ();
            if (executable == "proton" || executable == "umu" || executable == "wine" || executable == "wine64") {
                blockers.add (new SteamSessionBlockerEvidence (SteamSessionBlocker.GAME_OR_COMPATIBILITY_PROCESS, SteamEvidenceLevel.CONFIRMED, "A compatibility runner is associated with this Steam target."));
            } else if (command.contains (".exe")) {
                blockers.add (new SteamSessionBlockerEvidence (SteamSessionBlocker.GAME_OR_COMPATIBILITY_PROCESS, SteamEvidenceLevel.HEURISTIC, "An associated command includes a Windows executable marker."));
            }
        }

        private bool is_explicit_updater (SteamProcessRecord process) {
            var command = process.command_line.down ();
            return command.contains ("-update") || command.contains ("steambootstrapper");
        }

        private bool is_recent (SteamProcessRecord process) {
            var ticks_per_second = backend.get_clock_ticks_per_second ();
            if (ticks_per_second <= 0)
                return false;
            var now = backend.get_monotonic_time_usec ();
            var started_usec = process.start_time_ticks * 1000 * 1000 / ticks_per_second;
            return process.start_time_ticks > 0 && now >= started_usec
                   && now - started_usec < STARTING_WINDOW_USEC;
        }
    }
}
