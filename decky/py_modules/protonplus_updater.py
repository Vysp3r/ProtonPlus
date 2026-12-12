"""Steam-user state and detached ProtonPlus updater for the Decky companion."""

import asyncio
import fcntl
import json
import os
import pwd
import re
import shlex
import shutil
import stat
import subprocess
import sys
import tempfile
import time
import uuid
from contextlib import suppress
from pathlib import Path

APP_ID = "com.vysp3r.ProtonPlus"
FLATPAK = "/usr/bin/flatpak"
LOGINCTL = "/usr/bin/loginctl"
SYSTEMCTL = "/usr/bin/systemctl"
PYTHON = "/usr/bin/python3"
STEAM = "/usr/bin/steam"
FLATPAK_APP = (FLATPAK, "run", APP_ID)
UPDATE_ACTIONS = ("capabilities", "check", "apply")
MAX_AGE_MS = 6_000
WORK_INTERVAL = 60 * 60
RETRY_INTERVAL = 30
SESSION_RETRY_INTERVAL = 5
STEAM_RESTART_TIMEOUT = 180
APPLY_PROGRESS_FILE = "apply-progress-v1.json"
PROGRESS_PREFIX = "protonplus-progress-v1 "
PROGRESS_PHASES = {"preparing", "downloading", "waiting_for_download", "installing"}


class SteamSessionUnavailable(RuntimeError):
    def __init__(self):
        super().__init__("Waiting for Steam's user session. ProtonPlus will retry shortly.")


def steam_account():
    """Decky supplies the Steam user's identity even if it ran us as root."""
    try:
        user = pwd.getpwnam(os.environ["DECKY_USER"])
    except KeyError as error:
        raise RuntimeError("Decky did not identify the Steam user. Reload Decky in Steam and retry.") from error
    if (
        os.getuid() == 0
        or os.getuid() != user.pw_uid
        or os.geteuid() != user.pw_uid
        or os.environ.get("DECKY_USER_HOME") != user.pw_dir
        or os.environ.get("HOME") != user.pw_dir
    ):
        raise RuntimeError("Decky must run ProtonPlus as the Steam user. Reinstall the unprivileged plugin.")
    return user


def wall_ms():
    return time.time_ns() // 1_000_000


def report_order(report):
    return report.get("sequence", 0), report.get("at", 0)


def valid_result_row(row):
    return isinstance(row, dict) and all(isinstance(row.get(key), str) for key in ("tool_id", "slot", "status"))


def reconcile_available_updates(previous, action, batch):
    if not batch or batch.get("reason"):
        return previous
    rows = batch.get("results", [])
    if not isinstance(rows, list) or not all(valid_result_row(row) for row in rows):
        return previous
    outcomes = {(row["tool_id"], row["slot"]): row for row in rows}
    available = {(row["tool_id"], row["slot"]): row for row in previous}
    if batch.get("status") in {"ok", "partial", "deferred", "failed"}:
        available = {key: row for key, row in available.items() if key in outcomes}
    for key, row in outcomes.items():
        status = row["status"]
        if status in {"available", "deferred", "busy"} or (action == "check" and row.get("recovery_pending")):
            available[key] = row
        elif status in {"updated", "up_to_date"} or (status == "skipped" and row.get("reason") != "canceled"):
            available.pop(key, None)
    return list(available.values())


def available_updates(reports):
    available = []
    for action in sorted(("check", "apply"), key=lambda action: report_order(reports[action])):
        report = reports[action]
        if "available_updates" in report:
            available = report["available_updates"]
        else:
            available = reconcile_available_updates(available, action, report.get("batch"))
    return available


def command_output(*argv, env=None):
    return subprocess.run(
        argv, capture_output=True, text=True, check=True, timeout=3, env=env,
    ).stdout.strip()


def loader_environment():
    env = os.environ.copy()
    # Decky is a PyInstaller application. Its runtime library path belongs to
    # the loader, so restore the original before starting host executables.
    original = env.pop("LD_LIBRARY_PATH_ORIG", None)
    if original is not None:
        env["LD_LIBRARY_PATH"] = original
    elif env.get("LD_LIBRARY_PATH", "").startswith(("/tmp/_MEI", "/var/tmp/_MEI")):
        env.pop("LD_LIBRARY_PATH")
    return env


def host_environment():
    """Use the Steam user's manager environment independently of Decky's service."""
    user = steam_account()
    env = loader_environment()
    try:
        runtime_path = command_output(LOGINCTL, "show-user", str(user.pw_uid), "-p", "RuntimePath", "--value", env=env)
    except (OSError, subprocess.SubprocessError) as error:
        print(f"Steam runtime lookup failed: {getattr(error, 'stderr', None) or error}", file=sys.stderr)
        runtime_path = ""
    runtime = Path(runtime_path or f"/run/user/{user.pw_uid}")
    bus = runtime / "bus"
    try:
        runtime_info = runtime.stat() if runtime.is_absolute() else None
        if runtime_info is None or not stat.S_ISDIR(runtime_info.st_mode) or runtime_info.st_uid != user.pw_uid:
            raise RuntimeError(f"Invalid Steam runtime directory: {runtime}")
        bus_info = bus.stat()
        if not stat.S_ISSOCK(bus_info.st_mode) or bus_info.st_uid != user.pw_uid:
            raise RuntimeError(f"Invalid Steam user session bus: {bus}")
    except OSError as error:
        print(error, file=sys.stderr)
        raise SteamSessionUnavailable() from error
    env["XDG_RUNTIME_DIR"] = str(runtime)
    env["DBUS_SESSION_BUS_ADDRESS"] = f"unix:path={bus}"
    try:
        session_env = command_output(SYSTEMCTL, "--user", "show-environment", env=env)
    except (OSError, subprocess.SubprocessError) as error:
        print(f"Steam user environment lookup failed: {getattr(error, 'stderr', None) or error}", file=sys.stderr)
        raise SteamSessionUnavailable() from error
    for line in session_env.splitlines():
        try:
            tokens = shlex.split(line)
        except ValueError:
            continue
        if len(tokens) == 1:
            key, separator, value = tokens[0].partition("=")
            if separator and key not in {
                "HOME", "USER", "DECKY_USER", "DECKY_USER_HOME", "XDG_RUNTIME_DIR", "DBUS_SESSION_BUS_ADDRESS",
            }:
                env[key] = value
    return env


async def session_probe(*argv):
    process = await asyncio.create_subprocess_exec(
        *argv, stdout=asyncio.subprocess.PIPE, stderr=asyncio.subprocess.DEVNULL, env=loader_environment(),
    )
    try:
        stdout, _ = await asyncio.wait_for(process.communicate(), timeout=3)
    except (TimeoutError, asyncio.CancelledError):
        if process.returncode is None:
            with suppress(ProcessLookupError):
                process.kill()
        await process.wait()
        raise
    return stdout.decode(errors="replace").strip() if process.returncode == 0 else ""


async def steam_session(uid):
    try:
        session = await session_probe(LOGINCTL, "show-user", str(uid), "-p", "Display", "--value")
        if not re.fullmatch(r"[A-Za-z0-9_-]+", session):
            return None, None
        properties = await session_probe(
            LOGINCTL, "show-session", "-p", "Desktop", "-p", "Active", "-p", "Type", "-p", "User", "--", session,
        )
        fields = set(properties.lower().splitlines())
        if {"active=yes", f"user={uid}"} <= fields:
            if {"desktop=gamescope", "desktop=gamescope-wayland"} & fields:
                return session, True
            if {"type=x11", "type=wayland"} & fields:
                return session, False
    except (OSError, TimeoutError):
        pass
    return None, None


def steam_process_identity(pid, root):
    try:
        proc = Path(f"/proc/{pid}")
        executable = (proc / "exe").resolve(strict=True)
        if executable.name != "steam" or not executable.is_relative_to(root) or proc.stat().st_uid != os.geteuid():
            return None
        fields = (proc / "stat").read_text(encoding="utf-8").rsplit(")", 1)[1].split()
        if fields[0] not in {"Z", "X"}:
            return pid, int(fields[19])
    except (OSError, ValueError, IndexError):
        pass
    return None


def steam_client_identity(home, root):
    try:
        pid = int((home / ".steam" / "steam.pid").read_text(encoding="utf-8"))
        if pid > 0:
            return steam_process_identity(pid, root)
    except (OSError, ValueError):
        pass
    return None


async def watch_steam_restart(home, root, previous, session, gaming):
    """Wait for the replacement client and reopen Big Picture on the desktop."""
    if previous is None:
        # Gaming Mode can restart without a PID file. Keep the apply guard until the timeout.
        await asyncio.sleep(STEAM_RESTART_TIMEOUT)
        return
    candidate = None
    try:
        async with asyncio.timeout(STEAM_RESTART_TIMEOUT):
            while True:
                await asyncio.sleep(2)
                current = steam_client_identity(home, root)
                if current is None or current[1] <= previous[1] or steam_process_identity(previous[0], root) == previous:
                    candidate = None
                    continue
                if current != candidate:
                    candidate = current
                    continue
                if gaming:
                    return
                try:
                    env = await asyncio.to_thread(host_environment)
                except SteamSessionUnavailable:
                    continue
                active_session, active_gaming = await steam_session(os.geteuid())
                if active_session is None:
                    continue
                if (active_session, active_gaming) != (session, False):
                    return
                if steam_client_identity(home, root) != candidate:
                    candidate = None
                    continue
                await asyncio.create_subprocess_exec(
                    STEAM, "steam://open/bigpicture", env=env, start_new_session=True,
                    stdin=asyncio.subprocess.DEVNULL, stdout=asyncio.subprocess.DEVNULL,
                )
                return
    except (OSError, RuntimeError, TimeoutError) as error:
        print(f"Could not complete the Steam restart check: {error}", file=sys.stderr)


class StateDirectory:
    def __init__(self, path):
        self.path = path
        path.mkdir(mode=0o700, exist_ok=True)
        mode = path.lstat()
        if not stat.S_ISDIR(mode.st_mode) or mode.st_uid != os.geteuid() or mode.st_mode & 0o022:
            raise RuntimeError("ProtonPlus companion state directory must belong to the Steam user.")

    def write(self, name, value, *, durable=False):
        fd, temporary = tempfile.mkstemp(dir=self.path)
        try:
            with os.fdopen(fd, "w", encoding="utf-8") as stream:
                stream.write(value)
                if durable:
                    stream.flush()
                    os.fsync(stream.fileno())
            os.replace(temporary, self.path / name)
            if durable:
                self.sync_directory()
        finally:
            Path(temporary).unlink(missing_ok=True)

    def sync_directory(self):
        directory = os.open(self.path, os.O_RDONLY | os.O_DIRECTORY)
        try:
            os.fsync(directory)
        finally:
            os.close(directory)

    def write_json(self, name, value):
        self.write(name, json.dumps(value), durable=True)

    def read_json(self, name):
        try:
            return json.loads((self.path / name).read_text())
        except (ValueError, OSError):
            return None

    def read_reports(self):
        return {action: self.read_json(action + ".json") or {} for action in UPDATE_ACTIONS}

    def remove(self, name, *, durable=False):
        try:
            (self.path / name).unlink()
        except FileNotFoundError:
            return
        if durable:
            self.sync_directory()

    @property
    def automatic(self):
        return (self.path / "automatic-v1").is_file()

    def set_automatic(self, enabled):
        if enabled:
            self.write("automatic-v1", "1\n", durable=True)
        else:
            self.remove("automatic-v1", durable=True)

    def claim_notification(self):
        for path in sorted(self.path.glob("notice-*.json")):
            notice = self.read_json(path.name)
            try:
                path.unlink()
            except FileNotFoundError:
                continue
            if notice:
                self.sync_directory()
                return notice
        return None

    def apply_progress(self):
        # A detached worker owns this lock even if Decky reloads. Ignore a
        # progress snapshot left behind by a worker that stopped unexpectedly.
        progress = self.read_json(APPLY_PROGRESS_FILE)
        if not progress:
            return None
        try:
            with (self.path / "worker.lock").open("rb") as worker:
                try:
                    fcntl.flock(worker, fcntl.LOCK_EX | fcntl.LOCK_NB)
                except BlockingIOError:
                    return progress
        except OSError:
            pass
        return None


def native_app(env):
    path = shutil.which("protonplus", path=env.get("PATH", os.defpath))
    if path is None:
        raise RuntimeError("Install a recent ProtonPlus package or Flatpak, then try again.")
    return (os.path.abspath(path),)


def find_protonplus(env):
    try:
        installed = subprocess.run(
            (FLATPAK, "list", "--app", "--columns=application"),
            capture_output=True, text=True, check=True, timeout=10, env=env,
        ).stdout.splitlines()
    except FileNotFoundError:
        return native_app(env)
    except subprocess.CalledProcessError as error:
        if error.stderr:
            print(error.stderr.rstrip(), file=sys.stderr)
        raise RuntimeError("Flatpak could not list installed apps. See the ProtonPlus updater log and retry.") from error
    return FLATPAK_APP if APP_ID in installed else native_app(env)


def shortcut_unavailable(reason, message):
    return {"status": "unavailable", "shortcut_app_id": None, "reason": reason, "message": message}


def invoke_shortcut(action, env, application):
    # The watch command observes Steam shutdown without managing Steam's
    # process. Its own lifetime is bounded independently of Decky.
    result = subprocess.run(
        (*application, "companion-shortcut", action, "--json"), capture_output=True, text=True, env=env,
        timeout=None if action == "watch" else 30,
    )
    if result.stderr:
        print(result.stderr.rstrip(), file=sys.stderr)
    try:
        data = json.loads(result.stdout)
        if (not isinstance(data, dict) or type(data.get("schema_version")) is not int or data["schema_version"] != 1
                or data.get("launcher_id") != "steam-system" or data.get("action") != action):
            raise ValueError("unsupported shortcut response")
        status = data["status"]
        app_id = data["shortcut_app_id"]
        reason = data["reason"]
        if (status not in {"ready", "missing", "restart_required", "unavailable"}
                or (reason is not None and not isinstance(reason, str))):
            raise ValueError("invalid shortcut status")
        if status == "ready":
            if type(app_id) is not int or not 0 < app_id <= 0xFFFFFFFF or result.returncode != 0:
                raise ValueError("invalid Steam shortcut app ID")
        elif app_id is not None:
            raise ValueError("unexpected Steam shortcut app ID")
    except (KeyError, ValueError, TypeError):
        return shortcut_unavailable(
            "shortcut_incompatible", "Update ProtonPlus to manage its Steam shortcut.",
        )
    return {"status": status, "shortcut_app_id": app_id, "reason": reason}


def request_shortcut(action):
    try:
        env = host_environment()
        return invoke_shortcut(action, env, find_protonplus(env))
    except SteamSessionUnavailable:
        return shortcut_unavailable("shortcut_unavailable", "Steam's user session is starting. Try opening ProtonPlus again shortly.")
    except (KeyError, OSError, RuntimeError, subprocess.SubprocessError) as error:
        print(str(error), file=sys.stderr)
        return shortcut_unavailable("shortcut_unavailable", str(error))


def restart_is_clear(native=False):
    """Confirm that a previously reported reminder is no longer pending."""
    try:
        env = host_environment()
        application = native_app(env) if native else FLATPAK_APP
        result = subprocess.run(
            (*application, "companion-updates", "restart-status", "--json"),
            capture_output=True, text=True, check=True, timeout=15, env=env,
        )
        data = json.loads(result.stdout)
        return (
            isinstance(data, dict) and type(data.get("schema_version")) is int and data["schema_version"] == 1
            and data.get("launcher_id") == "steam-system" and data.get("action") == "restart-status"
            and data.get("status") == "ok" and data.get("restart_pending") is False
            and data.get("restart_warning") is None
        )
    except (KeyError, OSError, RuntimeError, subprocess.SubprocessError, ValueError):
        return False


async def arm_shortcut_watch(state):
    # The worker retains this lock across Decky reloads and a Steam restart.
    # A second backend can rearm an outstanding receipt without double polling.
    lock = os.open(state.path / "shortcut-watch.lock", os.O_RDWR | os.O_CREAT | os.O_NOFOLLOW, 0o600)
    try:
        try:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            return
        path = Path(os.environ["DECKY_PLUGIN_LOG_DIR"]) / "protonplus-shortcut.log"
        path.parent.mkdir(parents=True, exist_ok=True)
        with path.open("w", encoding="utf-8") as log:
            await asyncio.create_subprocess_exec(
                PYTHON, str(Path(__file__).resolve()), "shortcut-watch",
                start_new_session=True, pass_fds=(lock,), stdin=subprocess.DEVNULL,
                stdout=subprocess.DEVNULL, stderr=log, env=loader_environment(),
            )
    finally:
        os.close(lock)


def stream_apply(command, env, update_progress):
    # Stdout contains the final reply. Keep it in a temporary file so it
    # cannot fill a second pipe while we read stderr progress and diagnostics.
    with tempfile.TemporaryFile(mode="w+t", encoding="utf-8") as response:
        with subprocess.Popen(
            (*command, "--progress"), stdout=response, stderr=subprocess.PIPE,
            text=True, encoding="utf-8", errors="replace", env=env,
        ) as child:
            for line in child.stderr:
                if line.startswith(PROGRESS_PREFIX):
                    try:
                        event = json.loads(line[len(PROGRESS_PREFIX):])
                        if isinstance(event, dict) and event.get("phase") in PROGRESS_PHASES:
                            slot = event.get("slot")
                            percent = event.get("percent")
                            update_progress({
                                "phase": event["phase"],
                                "slot": slot if isinstance(slot, str) else None,
                                "percent": percent if type(percent) is int and 0 <= percent <= 100 else None,
                            })
                            continue
                    except (OSError, TypeError, ValueError):
                        pass
                print(line.rstrip(), file=sys.stderr)
        response.seek(0)
        return response.read()


def invoke(action, env, application, update_progress=None):
    # Apply may be inside a journaled filesystem transaction. Keep the worker
    # alive through receipt recording and rollback even if Decky exits.
    command = (*application, "companion-updates", action, "--json")
    if update_progress:
        stdout = stream_apply(command, env, update_progress)
    else:
        result = subprocess.run(command, capture_output=True, text=True, env=env,
                                timeout=None if action == "apply" else 120)
        stdout = result.stdout
        if result.stderr:
            print(result.stderr.rstrip(), file=sys.stderr)
    try:
        data = json.loads(stdout)
        if not isinstance(data, dict) or data.get("schema_version") != 1 or data.get("launcher_id") != "steam-system":
            raise ValueError("unsupported response")
        if action == "capabilities":
            if type(data.get("supported")) is not bool or type(data.get("automatic_apply")) is not bool:
                raise ValueError("missing capabilities")
        elif (not isinstance(data.get("results"), list) or not all(valid_result_row(row) for row in data["results"])
              or type(data.get("updated_count")) is not int):
            raise ValueError("missing batch results")
    except (ValueError, TypeError) as error:
        if action == "capabilities":
            raise RuntimeError("Update ProtonPlus to a release that supports the Decky companion.") from error
        raise RuntimeError("ProtonPlus did not return update results. Open ProtonPlus in Desktop Mode and retry.") from error
    return data


def run_operation(state, operation):
    """Worker entry point. Its inherited lock covers ProtonPlus and report persistence."""
    checked_at = wall_ms()

    def update_progress(progress):
        try:
            state.write(APPLY_PROGRESS_FILE, json.dumps(progress))
        except OSError as error:
            print(str(error), file=sys.stderr)

    capabilities = None
    try:
        if operation == "apply":
            update_progress({"phase": None, "slot": None, "percent": None})
        env = host_environment()
        application = find_protonplus(env)
        capabilities = invoke("capabilities", env, application)
        if not capabilities["supported"]:
            raise RuntimeError("Update ProtonPlus to a release that supports the companion on this Linux system.")
        if operation == "apply" and not capabilities["automatic_apply"]:
            raise RuntimeError("Update ProtonPlus to a release with companion auto-apply.")
        if operation == "apply" and capabilities.get("apply_progress") is True:
            update_progress({"phase": "preparing", "slot": None, "percent": None})
            batch = invoke(operation, env, application, update_progress)
        else:
            batch = invoke(operation, env, application) if operation != "capabilities" else None
        report = {"capabilities": capabilities, "batch": batch, "error": None, "at": checked_at,
                  "native": application != FLATPAK_APP}
    except (OSError, RuntimeError, subprocess.SubprocessError, ValueError) as error:
        report = {"capabilities": capabilities, "batch": None, "error": str(error), "at": checked_at,
                  "session_unavailable": isinstance(error, SteamSessionUnavailable),
                  "retryable": isinstance(error, (BlockingIOError, subprocess.TimeoutExpired))}
    batch = report["batch"] or {}
    try:
        # The worker lock serializes report writes. Keep their order independent of the display clock.
        reports = state.read_reports()
        report["sequence"] = max(reports.values(), key=report_order).get("sequence", 0) + 1
        if operation in ("check", "apply"):
            report["available_updates"] = reconcile_available_updates(available_updates(reports), operation, batch)
        if operation in ("check", "apply") and batch.get("restart_pending") is None:
            # Preserve the original observation so newer known reports can supersede it.
            previous = reports[operation]
            restart_key = "last_restart_" + operation
            last_restart = previous.get(restart_key)
            previous_pending = (previous.get("batch") or {}).get("restart_pending")
            if type(previous_pending) is bool:
                last_restart = {"at": previous["at"], "native": previous.get("native") is True,
                                "batch": {"restart_pending": previous_pending}}
                if "sequence" in previous:
                    last_restart["sequence"] = previous["sequence"]
            if last_restart:
                report[restart_key] = last_restart
        state.write_json(operation + ".json", report)
        if operation == "apply" and batch.get("updated_count", 0) > 0:
            try:
                state.write_json(f"notice-{uuid.uuid4().hex}.json", {
                    "count": batch["updated_count"],
                    "restart_pending": batch.get("restart_pending"),
                    "source_report": {key: report[key] for key in ("at", "sequence", "native")},
                    "receipt_warning": bool(batch.get("restart_warning") or any(
                        row.get("restart_receipt_warning") for row in batch["results"]
                    )),
                })
            except OSError as error:
                print(f"Could not save the ProtonPlus update notification: {error}", file=sys.stderr)
    finally:
        if operation == "apply":
            state.remove(APPLY_PROGRESS_FILE)
    return report


class DetachedUpdater:
    def __init__(self, state):
        self.state = state

    async def run(self, operation, begin_manual=None):
        # Retain one worker across frontend and Decky reloads. Pass the held
        # open-file description to the detached worker before launching it.
        lock = os.open(self.state.path / "worker.lock", os.O_RDWR | os.O_CREAT | os.O_NOFOLLOW, 0o600)
        try:
            try:
                fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
            except BlockingIOError:
                return None
            try:
                self.state.remove(APPLY_PROGRESS_FILE)
                if begin_manual:
                    self.state.write("manual-observation-v1", begin_manual())
                log_path = Path(os.environ["DECKY_PLUGIN_LOG_DIR"]) / "protonplus-updater.log"
                log_path.parent.mkdir(parents=True, exist_ok=True)
                with log_path.open("w", encoding="utf-8") as diagnostics:
                    child = await asyncio.create_subprocess_exec(
                        PYTHON, str(Path(__file__).resolve()), operation,
                        start_new_session=True, pass_fds=(lock,), stdin=subprocess.DEVNULL,
                        stdout=subprocess.DEVNULL, stderr=diagnostics, env=loader_environment(),
                    )
                if await child.wait() != 0:
                    raise RuntimeError("The ProtonPlus updater stopped unexpectedly. Check the Decky logs and retry.")
                return self.state.read_json(operation + ".json")
            finally:
                if begin_manual:
                    self.state.remove("manual-observation-v1")
        finally:
            os.close(lock)


class Scheduler:
    """Coalesces requests and retries deferred work on fresh idle observations."""
    def __init__(self, state, updater, clock=time.monotonic):
        self.state = state
        self.updater = updater
        self.clock = clock
        self.operation = None
        self.task = None
        self.next_check = 0
        self.next_capabilities = None
        self.next_apply = 0
        self.apply_pending = False
        self.game_blocked = False
        self.game_state = "unknown"
        self.idle_generation = 0
        self.apply_idle_generation = 0
        self.error = None
        self.manual_epoch = None

    def configure(self, enabled):
        self.state.set_automatic(enabled)
        if enabled:
            self.next_check = 0
        else:
            self.apply_pending = False
            self.game_blocked = False

    def request(self, operation, manual_observation=None):
        if self.task and not self.task.done():
            return
        if operation == "apply":
            self.apply_idle_generation = self.idle_generation
        self.operation = operation
        self.error = None
        self.task = asyncio.create_task(self._run(operation, manual_observation))

    def _retry_temporary_failure(self, operation):
        deadline = self.clock() + RETRY_INTERVAL
        if operation == "capabilities":
            self.next_capabilities = deadline
        elif operation == "check":
            self.next_check = deadline
            self.apply_pending = False
        elif operation == "apply":
            self.next_apply = deadline
            self.apply_pending = self.state.automatic
            self.game_blocked = False

    async def _run(self, operation, manual_observation):
        def begin_manual():
            self.manual_epoch, observation = manual_observation()
            return observation

        try:
            result = (await self.updater.run(operation, begin_manual)
                      if manual_observation else await self.updater.run(operation))
            if result is None:
                if operation == "capabilities":
                    self.next_capabilities = self.clock() + SESSION_RETRY_INTERVAL
                elif operation == "check":
                    self.error = "Another ProtonPlus batch is finishing."
                    self.next_check = self.clock() + RETRY_INTERVAL
                elif operation == "apply":
                    self.next_apply = self.clock() + RETRY_INTERVAL
                    if manual_observation:
                        self.error = "Another ProtonPlus batch is finishing. Try applying again shortly."
                return
            self.error = result["error"]
            if result.get("retryable") is True:
                self._retry_temporary_failure(operation)
                return
            batch = result["batch"]
            session_unavailable = result.get("session_unavailable") is True
            self.next_capabilities = self.clock() + SESSION_RETRY_INTERVAL if session_unavailable else None
            if operation == "check":
                self.next_check = self.clock() + (SESSION_RETRY_INTERVAL if session_unavailable else WORK_INTERVAL)
                self.apply_pending = self.state.automatic and bool(batch and any(
                    row["status"] == "available" or row.get("recovery_pending")
                    for row in batch["results"]
                ))
                self.next_apply = 0
                self.game_blocked = False
            elif operation == "apply":
                rows = batch["results"] if batch else []
                self.apply_pending = self.state.automatic and (session_unavailable or any(
                    row["status"] in {"deferred", "busy"} for row in rows
                ))
                self.game_blocked = any(row.get("reason") in {"game_running", "game_state_unknown"} for row in rows)
                self.next_apply = self.clock() + RETRY_INTERVAL
        except BlockingIOError as error:
            self.error = str(error)
            self._retry_temporary_failure(operation)
        except (OSError, RuntimeError) as error:
            self.error = str(error)
            self.next_capabilities = None
            self.next_check = self.clock() + WORK_INTERVAL
            self.apply_pending = False
        finally:
            self.manual_epoch = None
            self.operation = None

    def tick(self, game_state, *, allow_apply=True):
        if game_state == "idle" and self.game_state != "idle":
            self.idle_generation += 1
        self.game_state = game_state
        if self.operation:
            return
        if self.next_capabilities is not None and self.clock() >= self.next_capabilities:
            self.request("capabilities")
            return
        if not self.state.automatic:
            return
        if (self.apply_pending and self.game_blocked and game_state == "idle"
                and self.idle_generation != self.apply_idle_generation):
            self.game_blocked = False
            self.next_apply = 0
        if game_state == "unknown":
            return
        if self.clock() >= self.next_check:
            self.request("check")
        elif allow_apply and game_state == "idle" and self.apply_pending and self.clock() >= self.next_apply:
            self.request("apply")

    def stop(self):
        if self.task and not self.task.done():
            self.task.cancel()


if __name__ == "__main__":
    account = steam_account()
    if len(sys.argv) == 2 and sys.argv[1] == "shortcut-watch":
        outcome = request_shortcut("watch")
        if outcome["status"] == "unavailable":
            print(outcome.get("message") or outcome["reason"], file=sys.stderr)
    elif len(sys.argv) == 2 and sys.argv[1] in UPDATE_ACTIONS:
        run_operation(StateDirectory(Path(account.pw_dir) / ".protonplus-decky"), sys.argv[1])
    else:
        raise SystemExit(2)
