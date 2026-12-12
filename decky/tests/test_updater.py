import asyncio
import fcntl
import io
import json
import os
import stat
import subprocess
import tempfile
import unittest
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import patch

from py_modules import protonplus_updater as updater


def batch(*rows, updated=0):
    return {"results": rows, "updated_count": updated, "restart_pending": True}


def report(value):
    return {"error": None, "batch": value}


class FakeUpdater:
    def __init__(self, *results):
        self.results = iter(results)
        self.calls = []
        self.pending = None

    async def run(self, operation):
        self.calls.append(operation)
        if self.pending:
            await self.pending.wait()
        return next(self.results)


class SchedulerTest(unittest.IsolatedAsyncioTestCase):
    def setUp(self):
        root = tempfile.TemporaryDirectory()
        self.addCleanup(root.cleanup)
        self.state = updater.StateDirectory(Path(root.name) / "state")
        self.now = 0

    async def finish(self, scheduler):
        if scheduler.task:
            await scheduler.task

    async def test_session_probe_recognizes_graphical_desktops_on_linux(self):
        for properties, expected in (
            ("Desktop=GNOME\nType=wayland\nActive=yes\nUser=1000", ("7", False)),
            ("Desktop=gamescope\nType=wayland\nActive=yes\nUser=1000", ("7", True)),
            ("Type=x11\nActive=yes\nUser=1001", (None, None)),
            ("Type=tty\nActive=yes\nUser=1000", (None, None)),
        ):
            with (
                self.subTest(properties=properties),
                patch.object(updater, "session_probe", side_effect=("7", properties)),
            ):
                self.assertEqual(await updater.steam_session(1000), expected)

    async def test_desktop_restart_reopens_big_picture_only_in_the_original_session(self):
        home = self.state.path.parent
        steam_root = home / ".steam" / "root"
        old, new = (100, 500), (200, 800)
        for session, gaming, should_reopen in (("7", False, True), ("8", False, False), ("7", True, False)):
            with (
                self.subTest(session=session, gaming=gaming),
                patch.object(updater.asyncio, "sleep"),
                patch.object(updater, "steam_client_identity", side_effect=(old, new, new, new)),
                patch.object(updater, "steam_process_identity", return_value=None),
                patch.object(updater.asyncio, "to_thread", return_value={"DISPLAY": ":0"}),
                patch.object(updater, "steam_session", return_value=(session, False)),
                patch.object(updater.asyncio, "create_subprocess_exec") as spawn,
            ):
                await updater.watch_steam_restart(home, steam_root, old, "7", gaming)
            if should_reopen:
                spawn.assert_awaited_once()
                self.assertEqual(spawn.call_args.args, (updater.STEAM, "steam://open/bigpicture"))
            else:
                spawn.assert_not_awaited()

    async def test_desktop_restart_retries_temporarily_unavailable_session(self):
        home = self.state.path.parent
        old, replacement = (100, 500), (200, 800)
        env = {"DISPLAY": ":0"}
        with (
            patch.object(updater.asyncio, "sleep"),
            patch.object(updater, "steam_client_identity", return_value=replacement),
            patch.object(updater, "steam_process_identity", return_value=None),
            patch.object(updater.asyncio, "to_thread", side_effect=[updater.SteamSessionUnavailable(), env, env]),
            patch.object(updater, "steam_session", side_effect=[(None, None), ("7", False)]) as probe,
            patch.object(updater.asyncio, "create_subprocess_exec") as spawn,
        ):
            await updater.watch_steam_restart(home, home / "Steam", old, "7", False)

        self.assertEqual(probe.await_count, 2)
        spawn.assert_awaited_once()
        self.assertEqual(spawn.call_args.args, (updater.STEAM, "steam://open/bigpicture"))

    async def test_manual_and_periodic_requests_coalesce_and_defer(self):
        fake = FakeUpdater(report(batch({"status": "available"})), report(batch({"status": "updated"}, updated=1)))
        fake.pending = asyncio.Event()
        scheduler = updater.Scheduler(self.state, fake, lambda: self.now)
        scheduler.tick("idle")
        self.assertIsNone(scheduler.task)

        scheduler.configure(True)
        scheduler.tick("playing")
        await asyncio.sleep(0)
        scheduler.request("check")
        scheduler.tick("idle")
        self.assertEqual(fake.calls, ["check"])
        fake.pending.set()
        await self.finish(scheduler)

        scheduler.tick("playing")
        scheduler.tick("unknown")
        self.assertEqual(fake.calls, ["check"])
        scheduler.tick("idle")
        await self.finish(scheduler)
        self.assertEqual(fake.calls, ["check", "apply"])

        self.now = updater.WORK_INTERVAL - 1
        scheduler.tick("idle")
        self.assertIsNone(scheduler.operation)

    async def test_startup_retries_user_session_discovery_even_with_automatic_updates_off(self):
        self.state.set_automatic(False)
        unavailable = {"batch": None, "error": str(updater.SteamSessionUnavailable()), "session_unavailable": True}
        fake = FakeUpdater(unavailable, report(None))
        scheduler = updater.Scheduler(self.state, fake, lambda: self.now)
        scheduler.request("capabilities")
        await self.finish(scheduler)
        self.assertEqual(scheduler.error, unavailable["error"])

        self.now = updater.SESSION_RETRY_INTERVAL - 1
        scheduler.tick("unknown")
        self.assertEqual(fake.calls, ["capabilities"])
        self.now += 1
        scheduler.tick("unknown")
        await self.finish(scheduler)
        self.assertEqual(fake.calls, ["capabilities", "capabilities"])
        self.assertIsNone(scheduler.error)
        self.assertFalse(self.state.automatic)

    async def test_apply_deferral_retries_when_idle_and_disable_drops_ownership(self):
        fake = FakeUpdater(
            report(batch({"status": "available"})),
            report(batch({"status": "deferred", "reason": "game_running"})),
            report(batch({"status": "updated"}, updated=1)),
        )
        scheduler = updater.Scheduler(self.state, fake, lambda: self.now)
        scheduler.configure(True)
        scheduler.tick("playing")
        await self.finish(scheduler)
        scheduler.tick("idle")
        await self.finish(scheduler)
        scheduler.tick("playing")
        scheduler.tick("unknown")
        self.assertEqual(fake.calls, ["check", "apply"])
        scheduler.tick("idle")
        await self.finish(scheduler)
        self.assertEqual(fake.calls, ["check", "apply", "apply"])
        scheduler.configure(False)
        self.assertFalse(self.state.automatic)

    async def test_unchanged_idle_keeps_apply_deferral_backoff(self):
        deferred = report(batch({"status": "deferred", "reason": "game_state_unknown"}))
        fake = FakeUpdater(report(batch({"status": "available"})), deferred, deferred, deferred)
        scheduler = updater.Scheduler(self.state, fake, lambda: self.now)
        scheduler.configure(True)
        scheduler.tick("idle")
        await self.finish(scheduler)
        scheduler.tick("idle")
        await self.finish(scheduler)

        self.now = updater.RETRY_INTERVAL - 1
        scheduler.tick("idle")
        await self.finish(scheduler)
        self.assertEqual(fake.calls, ["check", "apply"])

        self.now += 1
        scheduler.tick("idle")
        await self.finish(scheduler)
        self.assertEqual(fake.calls, ["check", "apply", "apply"])

        scheduler.tick("unknown")
        scheduler.tick("idle")
        await self.finish(scheduler)
        self.assertEqual(fake.calls, ["check", "apply", "apply", "apply"])

    async def test_automatic_apply_retries_a_temporary_process_launch_failure(self):
        capabilities = {"supported": True, "automatic_apply": True}
        slot = {"tool_id": "steam-system/proton/fixture", "slot": "Fixture Latest", "status": "available"}
        checked = {**batch(slot), "status": "ok"}
        applied = {**batch({**slot, "status": "updated"}), "status": "ok"}
        state = self.state

        class FixtureUpdater:
            async def run(self, action):
                return updater.run_operation(state, action)

        scheduler = updater.Scheduler(state, FixtureUpdater(), lambda: self.now)
        scheduler.configure(True)
        with (
            patch.object(updater, "host_environment", return_value={}),
            patch.object(updater, "find_protonplus", return_value=updater.FLATPAK_APP),
            patch.object(updater, "invoke", side_effect=(
                capabilities, checked, capabilities, BlockingIOError("Resource temporarily unavailable"),
                capabilities, applied,
            )) as invoke,
        ):
            scheduler.tick("idle")
            await self.finish(scheduler)
            scheduler.tick("idle")
            await self.finish(scheduler)
            self.assertEqual(invoke.call_count, 4)
            self.now = updater.RETRY_INTERVAL - 1
            scheduler.tick("idle")
            await self.finish(scheduler)
            self.assertEqual(invoke.call_count, 4)
            self.now += 1
            scheduler.tick("idle")
            await self.finish(scheduler)
            self.assertEqual(invoke.call_count, 6)
            self.assertFalse(scheduler.apply_pending)

    async def test_reloaded_scheduler_keeps_setting_and_waits_for_old_worker(self):
        first = updater.Scheduler(self.state, FakeUpdater(), lambda: self.now)
        first.configure(True)
        first.stop()
        second_updater = FakeUpdater(None, report(batch()))
        second = updater.Scheduler(self.state, second_updater, lambda: self.now)
        self.assertTrue(self.state.automatic)
        second.tick("unknown")
        self.assertIsNone(second.task)
        second.tick("idle")
        await self.finish(second)
        second.tick("idle")
        self.assertEqual(second_updater.calls, ["check"])
        self.now = updater.RETRY_INTERVAL
        second.tick("idle")
        await self.finish(second)
        self.assertEqual(second_updater.calls, ["check", "check"])

    async def test_detached_updater_respects_another_workers_lock(self):
        lock_path = self.state.path / "worker.lock"
        with lock_path.open("w") as lock:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
            with patch.object(updater.asyncio, "create_subprocess_exec") as start:
                def unexpected_observation():
                    self.fail("A busy worker must not receive the new request's manual observation.")

                self.assertIsNone(await updater.DetachedUpdater(self.state).run("apply", unexpected_observation))
                start.assert_not_called()
        self.assertFalse((self.state.path / "manual-observation-v1").exists())

    async def test_shortcut_watcher_reuses_a_previous_workers_lock(self):
        async def inherit_lock(*_args, pass_fds, **_kwargs):
            self.assertEqual(len(pass_fds), 1)
            worker_lease = os.dup(pass_fds[0])
            self.addCleanup(os.close, worker_lease)

        with (
            patch.dict(os.environ, {"DECKY_PLUGIN_LOG_DIR": str(self.state.path)}),
            patch.object(updater.asyncio, "create_subprocess_exec", side_effect=inherit_lock) as spawn,
        ):
            await updater.arm_shortcut_watch(self.state)
            await updater.arm_shortcut_watch(self.state)
        spawn.assert_awaited_once()
        self.assertEqual(spawn.call_args.args, (updater.PYTHON, str(Path(updater.__file__).resolve()), "shortcut-watch"))
        self.assertTrue(spawn.call_args.kwargs["start_new_session"])

    async def test_monitor_cancellation_keeps_ownership(self):
        fake = FakeUpdater()
        fake.pending = asyncio.Event()
        scheduler = updater.Scheduler(self.state, fake, lambda: self.now)
        scheduler.configure(True)
        scheduler.tick("idle")
        await asyncio.sleep(0)
        scheduler.stop()
        with self.assertRaises(asyncio.CancelledError):
            await scheduler.task
        self.assertTrue(self.state.automatic)


class UpdaterTest(unittest.TestCase):
    def setUp(self):
        root = tempfile.TemporaryDirectory()
        self.addCleanup(root.cleanup)
        self.state = updater.StateDirectory(Path(root.name) / "state")

    def test_check_uses_steam_user_bus_when_logind_runtime_lookup_fails(self):
        loginctl = (updater.LOGINCTL, "show-user", "1000", "-p", "RuntimePath", "--value")
        runtime = "/run/user/1000"
        bus = f"unix:path={runtime}/bus"
        capabilities = {"supported": True}
        result = batch()

        def path_info(path):
            modes = {Path(runtime): stat.S_IFDIR, Path(runtime) / "bus": stat.S_IFSOCK}
            return SimpleNamespace(st_uid=1000, st_mode=modes[path])

        def command(*args, env):
            if args == loginctl:
                raise subprocess.CalledProcessError(1, args, stderr="Failed to get user")
            self.assertEqual(args, (updater.SYSTEMCTL, "--user", "show-environment"))
            self.assertEqual(env, {"XDG_RUNTIME_DIR": runtime, "DBUS_SESSION_BUS_ADDRESS": bus})
            return "XDG_DATA_HOME=/fixture/data\nDBUS_SESSION_BUS_ADDRESS=unix:path=/stale/bus"

        with (
            patch.object(updater, "steam_account", return_value=SimpleNamespace(pw_uid=1000)),
            patch.object(updater, "loader_environment", return_value={"XDG_RUNTIME_DIR": "/stale"}),
            patch.object(Path, "stat", path_info),
            patch.object(updater, "command_output", side_effect=command),
            patch.object(updater, "find_protonplus", return_value=updater.FLATPAK_APP),
            patch.object(updater, "invoke", side_effect=(capabilities, result)) as invoke,
            patch("sys.stderr", new_callable=io.StringIO) as diagnostics,
        ):
            updater.run_operation(self.state, "check")
        self.assertIn("Failed to get user", diagnostics.getvalue())
        invoke.assert_called_with("check", {
            "XDG_RUNTIME_DIR": runtime, "DBUS_SESSION_BUS_ADDRESS": bus, "XDG_DATA_HOME": "/fixture/data",
        }, updater.FLATPAK_APP)
        self.assertIsNone(self.state.read_json("check.json")["error"])

    def test_check_reports_unavailable_session_bus_instead_of_running_flatpak(self):
        runtime = Path("/run/user/1000")

        def path_info(path):
            if path == runtime:
                return SimpleNamespace(st_uid=1000, st_mode=stat.S_IFDIR)
            self.assertEqual(path, runtime / "bus")
            raise FileNotFoundError(str(path))

        with (
            patch.object(updater, "steam_account", return_value=SimpleNamespace(pw_uid=1000)),
            patch.object(Path, "stat", path_info),
            patch.object(updater, "command_output", return_value="") as command,
            patch.object(updater, "find_protonplus") as find_protonplus,
            patch("sys.stderr", new_callable=io.StringIO),
        ):
            result = updater.run_operation(self.state, "check")
        command.assert_called_once()
        find_protonplus.assert_not_called()
        self.assertTrue(result["session_unavailable"])
        self.assertEqual(result["error"], str(updater.SteamSessionUnavailable()))

    def test_partial_batch_notice_is_claimed_once_across_reloads(self):
        capabilities = {"supported": True, "automatic_apply": True}
        result = batch(
            {"status": "updated", "restart_receipt_warning": "Could not persist reminder"},
            {"status": "failed"},
            updated=1,
        )
        with (
            patch.object(updater, "host_environment", return_value={}),
            patch.object(updater, "find_protonplus", return_value=updater.FLATPAK_APP),
            patch.object(updater, "invoke", side_effect=(capabilities, result)),
        ):
            saved = updater.run_operation(self.state, "apply")
        reloaded = updater.StateDirectory(self.state.path)
        self.assertEqual(reloaded.claim_notification(), {
            "count": 1, "restart_pending": True, "receipt_warning": True,
            "source_report": {key: saved[key] for key in ("at", "sequence", "native")},
        })
        self.assertIsNone(self.state.claim_notification())
        self.assertEqual(reloaded.read_json("apply.json")["batch"]["updated_count"], 1)

    def test_failed_notification_write_preserves_a_successful_apply_report(self):
        capabilities = {"supported": True, "automatic_apply": True}
        result = {**batch({"status": "updated"}, updated=1), "status": "ok"}
        write_json = self.state.write_json

        def write(name, value):
            if name.startswith("notice-"):
                raise OSError("Notification spool unavailable")
            write_json(name, value)

        with (
            patch.object(updater, "host_environment", return_value={}),
            patch.object(updater, "find_protonplus", return_value=updater.FLATPAK_APP),
            patch.object(updater, "invoke", side_effect=(capabilities, result)),
            patch.object(self.state, "write_json", side_effect=write),
            patch("sys.stderr", new_callable=io.StringIO) as diagnostics,
        ):
            saved = updater.run_operation(self.state, "apply")

        self.assertIsNone(saved["error"])
        self.assertEqual(saved["batch"], result)
        self.assertEqual(self.state.read_json("apply.json")["batch"]["results"], [{"status": "updated"}])
        self.assertTrue(self.state.read_json("apply.json")["batch"]["restart_pending"])
        self.assertIn("Notification spool unavailable", diagnostics.getvalue())
        self.assertIsNone(self.state.claim_notification())
        self.assertFalse((self.state.path / updater.APPLY_PROGRESS_FILE).exists())

    def test_incompatible_and_missing_protonplus_are_actionable(self):
        missing = subprocess.CompletedProcess([updater.FLATPAK], 0, "com.vysp3r.ProtonPlus.Beta\n", "")
        with (
            patch.object(updater.subprocess, "run", return_value=missing),
            patch.object(updater.shutil, "which", return_value=None),
        ):
            with self.assertRaisesRegex(RuntimeError, "Install a recent ProtonPlus"):
                updater.find_protonplus({})
        broken = subprocess.CalledProcessError(1, [updater.FLATPAK], stderr="Repository read failed")
        with (
            patch.object(updater.subprocess, "run", side_effect=broken),
            patch("sys.stderr", new_callable=io.StringIO) as diagnostics,
        ):
            with self.assertRaisesRegex(RuntimeError, "Flatpak could not list installed apps"):
                updater.find_protonplus({})
        self.assertIn("Repository read failed", diagnostics.getvalue())
        obsolete = subprocess.CompletedProcess((*updater.FLATPAK_APP, "companion-updates", "capabilities", "--json"), 1, "Usage", "")
        with patch.object(updater.subprocess, "run", return_value=obsolete):
            with self.assertRaisesRegex(RuntimeError, "Update ProtonPlus"):
                updater.invoke("capabilities", {}, updater.FLATPAK_APP)

    def test_existing_flatpak_takes_precedence_over_native_installation(self):
        args = ("/usr/bin/flatpak", "list", "--app", "--columns=application")
        installed = subprocess.CompletedProcess(args, 0, "com.vysp3r.ProtonPlus\norg.other.App\n", "")
        env = {"XDG_DATA_HOME": "/fixture/data"}
        with (
            patch.object(updater.subprocess, "run", return_value=installed) as run,
            patch.object(updater.shutil, "which") as which,
        ):
            self.assertEqual(updater.find_protonplus(env), updater.FLATPAK_APP)
        run.assert_called_once_with(args, capture_output=True, text=True, check=True, timeout=10, env=env)
        which.assert_not_called()

    def test_worker_uses_native_package_when_flatpak_is_unavailable(self):
        application = ("/usr/bin/protonplus",)
        capabilities = {"supported": True}
        result = batch()
        with (
            patch.object(updater, "host_environment", return_value={"PATH": "/usr/bin"}),
            patch.object(updater.subprocess, "run", side_effect=FileNotFoundError),
            patch.object(updater.shutil, "which", return_value=application[0]),
            patch.object(updater, "invoke", side_effect=(capabilities, result)) as invoke,
        ):
            updater.run_operation(self.state, "check")
        invoke.assert_called_with("check", {"PATH": "/usr/bin"}, application)
        self.assertTrue(self.state.read_json("check.json")["native"])

    def test_fixed_arguments_and_partial_nonzero_json(self):
        result = {"schema_version": 1, "launcher_id": "steam-system", "results": [], "updated_count": 1}
        completed = subprocess.CompletedProcess((*updater.FLATPAK_APP, "companion-updates", "apply", "--json"), 1, json.dumps(result), "")
        env = {"XDG_CACHE_HOME": "/fixture/cache", "XDG_STATE_HOME": "/fixture/state"}
        with patch.object(updater.subprocess, "run", return_value=completed) as run:
            self.assertEqual(updater.invoke("apply", env, updater.FLATPAK_APP), result)
        run.assert_called_once_with(
            ("/usr/bin/flatpak", "run", "com.vysp3r.ProtonPlus", "companion-updates", "apply", "--json"),
            capture_output=True, text=True, env=env, timeout=None,
        )

    def test_update_response_requires_slot_identity(self):
        result = {"schema_version": 1, "launcher_id": "steam-system", "results": [{"status": "updated"}],
                  "updated_count": 1}
        completed = subprocess.CompletedProcess([], 0, json.dumps(result), "")
        with patch.object(updater.subprocess, "run", return_value=completed):
            with self.assertRaisesRegex(RuntimeError, "did not return update results"):
                updater.invoke("apply", {}, updater.FLATPAK_APP)

    def test_streamed_apply_keeps_progress_separate_from_results_and_logs(self):
        result = {"schema_version": 1, "launcher_id": "steam-system", "results": [], "updated_count": 1}
        events = []

        def worker(args, *, stdout, **_kwargs):
            self.assertEqual(args, (*updater.FLATPAK_APP, "companion-updates", "apply", "--json", "--progress"))
            stdout.write(json.dumps(result))
            child = unittest.mock.MagicMock()
            child.__enter__.return_value.stderr = io.StringIO(
                'diagnostic\nprotonplus-progress-v1 {"phase":"downloading","slot":"Latest","percent":42}\n'
                'protonplus-progress-v1 {"phase":"installing","slot":"Latest","percent":null}\n'
            )
            return child

        with (
            patch.object(updater.subprocess, "Popen", side_effect=worker),
            patch("sys.stderr", new_callable=io.StringIO) as diagnostics,
        ):
            self.assertEqual(updater.invoke("apply", {}, updater.FLATPAK_APP, events.append), result)
        self.assertEqual(diagnostics.getvalue(), "diagnostic\n")
        self.assertEqual(events, [
            {"phase": "downloading", "slot": "Latest", "percent": 42},
            {"phase": "installing", "slot": "Latest", "percent": None},
        ])

    def test_apply_progress_requires_a_live_worker_lock(self):
        event = {"phase": "installing", "slot": "Latest", "percent": None}
        self.state.write_json(updater.APPLY_PROGRESS_FILE, event)
        with (self.state.path / "worker.lock").open("w") as worker:
            self.assertIsNone(self.state.apply_progress())
            fcntl.flock(worker, fcntl.LOCK_EX)
            self.assertEqual(self.state.apply_progress(), event)
        self.assertIsNone(self.state.apply_progress())

    def test_shortcut_status_uses_fixed_arguments_and_requires_trusted_app_id(self):
        args = ("/usr/bin/flatpak", "run", "com.vysp3r.ProtonPlus", "companion-shortcut", "status", "--json")
        status = {"status": "ready", "shortcut_app_id": 4000000000, "reason": None}
        response = {"schema_version": 1, "launcher_id": "steam-system", "action": "status", **status}
        valid = subprocess.CompletedProcess(args, 0, json.dumps(response), "")
        forged = subprocess.CompletedProcess(
            args, 0, json.dumps({**response, "shortcut_app_id": True}), "",
        )
        with patch.object(updater.subprocess, "run", side_effect=[valid, forged]) as run:
            self.assertEqual(updater.invoke_shortcut("status", {}, updater.FLATPAK_APP), status)
            self.assertEqual(updater.invoke_shortcut("status", {}, updater.FLATPAK_APP)["reason"], "shortcut_incompatible")
        self.assertEqual(run.call_args.args[0], args)

    def test_restart_reminder_clears_only_for_a_confirmed_read(self):
        response = {"schema_version": 1, "launcher_id": "steam-system", "action": "restart-status",
                    "status": "ok", "restart_pending": False, "restart_warning": None}
        command = (*updater.FLATPAK_APP, "companion-updates", "restart-status", "--json")
        replies = [
            subprocess.CompletedProcess(command, 0, json.dumps(reply), "")
            for reply in (response, {**response, "restart_pending": None}, {**response, "restart_pending": 0},
                          {**response, "restart_warning": "restart_state_unreadable"})
        ]
        replies.append(subprocess.CalledProcessError(1, command))
        with (
            patch.object(updater, "host_environment", return_value={}),
            patch.object(updater.subprocess, "run", side_effect=replies) as run,
        ):
            self.assertTrue(updater.restart_is_clear())
            for _ in replies[1:]:
                self.assertFalse(updater.restart_is_clear())
        self.assertEqual(run.call_args.args[0], command)

    def test_native_restart_reminder_queries_the_native_package(self):
        response = {"schema_version": 1, "launcher_id": "steam-system", "action": "restart-status",
                    "status": "ok", "restart_pending": False, "restart_warning": None}
        command = ("/usr/bin/protonplus", "companion-updates", "restart-status", "--json")
        result = subprocess.CompletedProcess(command, 0, json.dumps(response), "")
        with (
            patch.object(updater, "host_environment", return_value={}),
            patch.object(updater.shutil, "which", return_value=command[0]),
            patch.object(updater.subprocess, "run", return_value=result) as run,
        ):
            self.assertTrue(updater.restart_is_clear(native=True))
        self.assertEqual(run.call_args.args[0], command)

    def test_logged_in_steam_user_must_match(self):
        account = type("Account", (), {"pw_uid": 1000, "pw_dir": "/home/deck"})()
        with (
            patch.dict(os.environ, {"DECKY_USER": "deck", "DECKY_USER_HOME": "/home/deck", "HOME": "/home/deck"}),
            patch.object(updater.pwd, "getpwnam", return_value=account),
            patch.object(updater.os, "getuid", return_value=0),
            patch.object(updater.os, "geteuid", return_value=0),
        ):
            with self.assertRaisesRegex(RuntimeError, "unprivileged"):
                updater.steam_account()
