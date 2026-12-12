import asyncio
import errno
import importlib
import os
import sys
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

# Decky adds each plugin's py_modules directory before importing main.py.
plugin_modules = Path(__file__).resolve().parents[1] / "py_modules"
with patch.object(sys, "path", [str(plugin_modules), *sys.path]):
    backend = importlib.import_module("main")
    protonplus_updater = importlib.import_module("protonplus_updater")


class NoUpdates:
    async def run(self, _operation):
        return {"batch": {"results": []}, "error": None}


class ObserverLifecycleTest(unittest.IsolatedAsyncioTestCase):
    def setUp(self):
        root = tempfile.TemporaryDirectory()
        self.addCleanup(root.cleanup)
        self.state = protonplus_updater.StateDirectory(Path(root.name) / "state")
        self.state.set_automatic(True)
        self.plugin = backend.Plugin()
        self.plugin.state = self.state
        self.plugin.scheduler = protonplus_updater.Scheduler(self.state, NoUpdates())
        self.now = 100_000
        self.session = "7"
        clock = patch.object(backend, "wall_ms", side_effect=lambda: self.now)
        session = patch.object(backend, "steam_session", side_effect=lambda _uid: (
            self.session, True if self.session is not None else None
        ))
        clock.start()
        session.start()
        self.addCleanup(clock.stop)
        self.addCleanup(session.stop)

    def recorded(self):
        return (self.state.path / "observation-v1").read_text().splitlines()

    async def test_freshness_suspend_and_session_transition_roll_apply_epoch(self):
        token = await self.plugin.open_observer()
        self.assertTrue(await self.plugin.observe(token, 1, self.now, "idle"))
        old_epoch = self.plugin.epoch
        self.assertEqual(self.recorded(), ["7", old_epoch, "100000", "idle"])

        self.now += 7000
        self.assertEqual(self.plugin._current_state(), "unknown")
        self.assertFalse(await self.plugin.observe(token, 2, 100_000, "idle"))
        self.assertTrue(await self.plugin.observe(token, 3, self.now, "playing"))
        self.assertNotEqual(self.plugin.epoch, old_epoch)
        self.assertEqual(self.recorded()[3], "playing")

        self.session = None
        self.assertTrue(await self.plugin.observe(token, 4, self.now, "idle"))
        self.assertFalse((self.state.path / "observation-v1").exists())
        self.assertTrue(self.state.automatic)

        self.session = "9"
        self.assertTrue(await self.plugin.observe(token, 5, self.now, "unknown"))
        self.assertEqual(self.recorded()[0], "9")
        self.assertFalse(await self.plugin.observe(token, 4, self.now, "idle"))
        self.assertEqual(self.recorded()[3], "unknown")

    async def test_reload_invalidates_observer_without_releasing_ownership(self):
        first = await self.plugin.open_observer()
        await self.plugin.observe(first, 1, self.now, "idle")
        first_epoch = self.plugin.epoch
        second = await self.plugin.open_observer()
        await self.plugin.close_observer(first)
        self.assertFalse(await self.plugin.observe(first, 2, self.now, "idle"))
        self.assertTrue(await self.plugin.observe(second, 1, self.now, "playing"))
        self.assertNotEqual(self.recorded()[1], first_epoch)
        await self.plugin._unload()
        self.assertFalse((self.state.path / "observation-v1").exists())
        self.assertTrue(self.state.automatic)
        await self.plugin._uninstall()
        self.assertFalse(self.state.automatic)

    def available_update(self):
        slot = {"tool_id": "steam-system/proton/proton-ge", "slot": "GE-Proton Latest", "status": "available"}
        capabilities = {"supported": True, "automatic_apply": True, "manual_apply": True}
        self.state.write_json("check.json", {
            "at": self.now, "batch": {"results": [slot]}, "capabilities": capabilities, "error": None,
        })
        return slot, capabilities

    async def test_apply_once_revokes_observation_when_game_starts_and_releases_it_at_completion(self):
        self.state.set_automatic(False)
        slot, capabilities = self.available_update()
        token = await self.plugin.open_observer()
        await self.plugin.observe(token, 1, self.now, "idle")
        resume = asyncio.Event()
        started = asyncio.Event()
        observation_path = self.state.path / "manual-observation-v1"
        state = self.state

        class Child:
            async def wait(self):
                started.set()
                await resume.wait()
                state.write_json("apply.json", {
                    "at": 100_001, "capabilities": capabilities, "error": None,
                    "batch": {"results": [{**slot, "status": "deferred", "reason": "game_running"}]},
                })
                return 0

        self.plugin.scheduler.updater = protonplus_updater.DetachedUpdater(state)
        with (
            patch.dict(os.environ, {"DECKY_PLUGIN_LOG_DIR": str(state.path)}),
            patch.object(protonplus_updater.asyncio, "create_subprocess_exec", return_value=Child()) as spawn,
        ):
            self.assertTrue((await self.plugin.get_status())["can_apply_once"])
            self.assertEqual((await self.plugin.apply_updates_once())["operation"], "apply")
            await asyncio.wait_for(started.wait(), timeout=1)
            self.assertEqual(observation_path.read_text().splitlines()[3], "idle")
            self.assertFalse(state.automatic)
            self.assertFalse((state.path / "observation-v1").exists())
            await self.plugin.apply_updates_once()
            self.assertEqual(spawn.await_count, 1)

            await self.plugin.observe(token, 2, self.now, "playing")
            self.assertEqual(observation_path.read_text().splitlines()[3], "playing")
            self.assertEqual((await self.plugin.get_status())["apply_once_reason"], "game_running")
            resume.set()
            await self.plugin.scheduler.task

        self.assertFalse(observation_path.exists())
        self.assertFalse(state.automatic)
        self.assertEqual((await self.plugin.get_status())["last_apply_report"]["results"][0]["status"], "deferred")

    async def test_desktop_big_picture_requires_current_idle_state_for_apply_once(self):
        self.state.set_automatic(False)
        slot, capabilities = self.available_update()
        self.state.write_json("apply.json", {
            "at": self.now - 1, "capabilities": capabilities, "error": None,
            "batch": {"results": [{**slot, "status": "updated"}]},
        })
        token = await self.plugin.open_observer()
        with patch.object(backend, "steam_session", return_value=("8", False)):
            await self.plugin.observe(token, 1, self.now, "unknown")
            self.assertEqual((await self.plugin.get_status())["apply_once_reason"], "game_state_unknown")
            await self.plugin.observe(token, 2, self.now, "idle")
        status = await self.plugin.get_status()
        self.assertIsNone(status["apply_once_reason"])
        self.assertFalse(status["gaming_session"])
        self.assertIsNone(status["apply"])
        self.assertEqual(status["last_apply_report"]["results"][0]["status"], "updated")
        self.assertIsNone(self.plugin.scheduler.task)
        self.now += protonplus_updater.MAX_AGE_MS
        self.assertEqual((await self.plugin.apply_updates_once())["apply_once_reason"], "session_unknown")

    async def test_latest_apply_clears_updates_for_removed_slots(self):
        self.state.set_automatic(False)
        slot, capabilities = self.available_update()
        token = await self.plugin.open_observer()
        await self.plugin.observe(token, 1, self.now, "idle")
        self.assertTrue((await self.plugin.get_status())["can_apply_once"])

        def save_apply(status, results, reason=None):
            self.now += 1
            self.state.write_json("apply.json", {
                "at": self.now, "capabilities": capabilities, "error": None,
                "batch": {"status": status, "reason": reason, "results": results, "restart_pending": False},
            })

        save_apply("ok", [])
        with patch.object(self.plugin.scheduler, "request") as request:
            status = await self.plugin.apply_updates_once()
            request.assert_not_called()
            self.assertFalse(status["can_apply_once"])
            self.assertEqual(status["apply_once_reason"], "no_updates")
            self.assertEqual(status["available_updates"], [])

        deferred = {**slot, "status": "deferred"}
        for apply_status, results, reason, pending in (
            ("deferred", [deferred], None, deferred),
            ("canceled", [{**slot, "status": "skipped", "reason": "canceled"}], None, slot),
            ("failed", [], "discovery_failed", slot),
        ):
            with self.subTest(status=apply_status):
                save_apply(apply_status, results, reason)
                status = await self.plugin.get_status()
                self.assertTrue(status["can_apply_once"])
                self.assertEqual(status["available_updates"], [pending])

        save_apply("ok", [])
        self.now += 1
        self.available_update()
        status = await self.plugin.get_status()
        self.assertTrue(status["can_apply_once"])
        self.assertEqual(status["available_updates"], [slot])

    async def test_report_order_survives_wall_clock_rollback_and_reload(self):
        self.state.set_automatic(False)
        slot, capabilities = self.available_update()

        def batch(status, version, restart_pending=False):
            return {"status": "ok", "results": [{**slot, "status": status, "available_version": version}],
                    "updated_count": 0, "restart_pending": restart_pending}

        self.state.write_json("apply.json", {
            "at": self.now + 1_000, "capabilities": capabilities, "error": None,
            "batch": batch("updated", "v1", restart_pending=True),
        })
        with (
            patch.object(protonplus_updater, "wall_ms", side_effect=lambda: self.now),
            patch.object(protonplus_updater, "host_environment", return_value={}),
            patch.object(protonplus_updater, "find_protonplus", return_value=protonplus_updater.FLATPAK_APP),
            patch.object(protonplus_updater, "invoke", side_effect=[
                capabilities, batch("available", "v2"), capabilities, batch("updated", "v2", restart_pending=True),
                capabilities, batch("available", "v3"),
            ]),
            patch.object(backend.asyncio, "to_thread", return_value=False),
        ):
            self.now -= 1_000
            protonplus_updater.run_operation(self.state, "check")
            status = await self.plugin.get_status()
            self.assertIsNone(status["apply"])
            self.assertFalse(status["restart_pending"])
            protonplus_updater.run_operation(self.state, "apply")
            status = await self.plugin.get_status()
            self.assertEqual(status["apply"]["results"][0]["available_version"], "v2")
            self.assertTrue(status["restart_pending"])
            await self.plugin.restart_refresh
            self.now -= 1_000
            protonplus_updater.run_operation(self.state, "check")

        reloaded = backend.Plugin()
        reloaded.state = protonplus_updater.StateDirectory(self.state.path)
        reloaded.scheduler = protonplus_updater.Scheduler(reloaded.state, NoUpdates())
        token = await reloaded.open_observer()
        await reloaded.observe(token, 1, self.now, "idle")
        status = await reloaded.get_status()
        self.assertIsNone(status["apply"])
        self.assertFalse(status["restart_pending"])
        self.assertTrue(status["can_apply_once"])
        self.assertEqual(status["available_updates"][0]["available_version"], "v3")
        self.assertEqual(status["last_check"], self.now)
        self.assertEqual(status["last_apply"], self.now + 1_000)

    async def test_apply_removes_a_candidate_that_became_incompatible(self):
        self.state.set_automatic(False)
        slot, capabilities = self.available_update()
        token = await self.plugin.open_observer()
        await self.plugin.observe(token, 1, self.now, "idle")
        self.assertTrue((await self.plugin.get_status())["can_apply_once"])

        skipped = {**slot, "status": "skipped", "reason": "incompatible_variant"}
        self.state.write_json("apply.json", {
            "at": self.now + 1, "capabilities": capabilities, "error": None,
            "batch": {"status": "ok", "results": [skipped], "restart_pending": False},
        })
        status = await self.plugin.get_status()
        self.assertFalse(status["can_apply_once"])
        self.assertEqual(status["available_updates"], [])
        self.assertEqual(status["last_apply_report"]["results"], [skipped])

    async def test_apply_can_retry_a_newly_discovered_deferred_update(self):
        self.state.set_automatic(False)
        slot, capabilities = self.available_update()
        second = {"tool_id": "steam-system/proton/second", "slot": "Second Latest", "status": "up_to_date",
                  "installed_version": "v1", "available_version": "v1"}
        check = self.state.read_json("check.json")
        check["batch"]["results"].append(second)
        self.state.write_json("check.json", check)
        token = await self.plugin.open_observer()
        await self.plugin.observe(token, 1, self.now, "playing")

        deferred = {**second, "status": "deferred", "available_version": "v2", "reason": "game_running"}
        self.state.write_json("apply.json", {
            "at": self.now + 1, "capabilities": capabilities, "error": None,
            "batch": {"status": "partial", "results": [{**slot, "status": "updated"}, deferred],
                      "restart_pending": False},
        })
        self.assertFalse((await self.plugin.get_status())["can_apply_once"])
        await self.plugin.observe(token, 2, self.now, "idle")
        status = await self.plugin.get_status()
        self.assertTrue(status["can_apply_once"])
        self.assertEqual(status["available_updates"], [deferred])
        with patch.object(self.plugin.scheduler, "request") as request:
            await self.plugin.apply_updates_once()
            request.assert_called_once()
            self.assertEqual(request.call_args.args[0], "apply")

    async def test_failed_retries_preserve_last_known_updates_after_reload(self):
        self.state.set_automatic(False)
        slot, capabilities = self.available_update()
        deferred = {"tool_id": "steam-system/proton/second", "slot": "Second Latest", "status": "busy"}
        partial = {"status": "partial", "results": [{**slot, "status": "updated"}, deferred],
                   "restart_pending": False}
        failed = {"status": "failed", "reason": "discovery_failed", "results": [], "restart_pending": None}
        cleared = {"status": "ok", "results": [], "restart_pending": False}
        with (
            patch.object(protonplus_updater, "wall_ms", return_value=self.now + 1),
            patch.object(protonplus_updater, "host_environment", return_value={}),
            patch.object(protonplus_updater, "find_protonplus", return_value=protonplus_updater.FLATPAK_APP),
            patch.object(protonplus_updater, "invoke", side_effect=(capabilities, partial, capabilities, failed,
                                                                   capabilities, failed, capabilities, cleared)),
        ):
            protonplus_updater.run_operation(self.state, "apply")
            self.assertEqual((await self.plugin.get_status())["available_updates"], [deferred])

            for action in ("apply", "check"):
                protonplus_updater.run_operation(self.state, action)
                reloaded = backend.Plugin()
                reloaded.state = protonplus_updater.StateDirectory(self.state.path)
                reloaded.scheduler = protonplus_updater.Scheduler(reloaded.state, NoUpdates())
                token = await reloaded.open_observer()
                await reloaded.observe(token, 1, self.now, "idle")
                status = await reloaded.get_status()
                self.assertEqual(status["available_updates"], [deferred])
                self.assertTrue(status["can_apply_once"])
                self.assertEqual(status["last_apply_report"], failed)

            protonplus_updater.run_operation(self.state, "check")
            self.assertEqual((await reloaded.get_status())["available_updates"], [])

    async def test_apply_keeps_confirmed_capabilities_after_transient_launch_error(self):
        self.state.set_automatic(False)
        slot, capabilities = self.available_update()
        token = await self.plugin.open_observer()
        await self.plugin.observe(token, 1, self.now, "idle")
        with (
            patch.object(protonplus_updater, "wall_ms", return_value=self.now + 1),
            patch.object(protonplus_updater, "host_environment", return_value={}),
            patch.object(protonplus_updater, "find_protonplus", return_value=protonplus_updater.FLATPAK_APP),
            patch.object(protonplus_updater, "invoke", side_effect=(
                capabilities, BlockingIOError(errno.EAGAIN, "Resource temporarily unavailable"),
            )),
        ):
            protonplus_updater.run_operation(self.state, "apply")
        status = await self.plugin.get_status()
        self.assertTrue(status["can_apply_once"])
        self.assertTrue(status["can_enable"])
        self.assertEqual(status["available_updates"], [slot])
        self.assertIn("Resource temporarily unavailable", status["last_apply_error"])

    async def test_automatic_toggle_preserves_fresh_desktop_observation(self):
        self.state.set_automatic(False)
        self.available_update()
        token = await self.plugin.open_observer()
        with patch.object(backend, "steam_session", return_value=("8", False)):
            await self.plugin.observe(token, 1, self.now, "idle")
        original_epoch = self.plugin.epoch
        self.now += 2_000

        enabled = await self.plugin.set_automatic(True)
        self.assertTrue(enabled["automatic"])
        self.assertIs(enabled["gaming_session"], False)
        self.assertEqual(enabled["game_state"], "idle")
        automatic_epoch = self.plugin.epoch
        self.assertNotEqual(automatic_epoch, original_epoch)
        self.assertEqual(self.recorded(), ["8", automatic_epoch, "100000", "idle"])

        disabled = await self.plugin.set_automatic(False)
        self.assertFalse(disabled["automatic"])
        self.assertIs(disabled["gaming_session"], False)
        self.assertEqual(disabled["game_state"], "idle")
        self.assertNotEqual(self.plugin.epoch, automatic_epoch)
        self.assertFalse((self.state.path / "observation-v1").exists())

        self.now = 100_000 + protonplus_updater.MAX_AGE_MS
        expired = await self.plugin.set_automatic(True)
        self.assertTrue(expired["automatic"])
        self.assertIsNone(expired["gaming_session"])
        self.assertEqual(expired["game_state"], "unknown")
        self.assertFalse((self.state.path / "observation-v1").exists())

    async def test_desktop_observer_keeps_ownership_until_big_picture_exits(self):
        token = await self.plugin.open_observer()
        with patch.object(backend, "steam_session", return_value=("8", False)):
            await self.plugin.observe(token, 1, self.now, "idle")
        await self.plugin.scheduler.task
        epoch = self.plugin.epoch
        self.now += 2_000

        probing = asyncio.Event()
        resume = asyncio.Event()

        async def slow_session(_uid):
            probing.set()
            await resume.wait()
            return "8", False

        with patch.object(backend, "steam_session", side_effect=slow_session) as session:
            update = asyncio.create_task(self.plugin.observe(token, 2, self.now, "playing"))
            await asyncio.wait_for(probing.wait(), timeout=1)
            self.assertEqual(self.recorded(), ["8", epoch, "100000", "playing"])
            resume.set()
            self.assertTrue(await update)
            self.assertEqual(self.recorded(), ["8", epoch, "102000", "playing"])
            self.assertTrue(await self.plugin.observe(token, 3, self.now, "unknown"))
            self.assertEqual(self.recorded(), ["8", epoch, "102000", "unknown"])

            probing.clear()
            resume.clear()
            stale_idle = asyncio.create_task(self.plugin.observe(token, 4, self.now, "idle"))
            await asyncio.wait_for(probing.wait(), timeout=1)
            self.assertTrue(await self.plugin.observe(token, 5, self.now, "inactive"))
            self.assertEqual(session.await_count, 3)
            self.assertFalse((self.state.path / "observation-v1").exists())
            self.assertTrue(self.state.automatic)
            resume.set()
            self.assertFalse(await stale_idle)
        self.assertFalse((self.state.path / "observation-v1").exists())
        self.assertEqual(self.plugin._current_state(), "unknown")

    async def test_desktop_restart_and_updater_cannot_start_during_one_another(self):
        await self.check_restart_and_updater_do_not_overlap(False)

    async def test_gaming_mode_restart_and_updater_cannot_start_during_one_another(self):
        await self.check_restart_and_updater_do_not_overlap(True)

    async def test_gaming_mode_restart_reserves_apply_without_a_steam_pid_file(self):
        await self.check_restart_and_updater_do_not_overlap(True, previous=None)

    async def check_restart_and_updater_do_not_overlap(self, gaming, previous=(42, 100)):
        self.available_update()
        scheduler = self.plugin.scheduler
        scheduler.next_check = float("inf")
        observer = await self.plugin.open_observer()

        async def watch(*_args):
            await asyncio.Event().wait()

        with (
            patch.object(backend, "steam_session", return_value=("7", gaming)),
            patch.object(backend, "steam_client_identity", return_value=previous),
            patch.object(backend, "watch_steam_restart", side_effect=watch) as watch_restart,
        ):
            scheduler.apply_pending = True
            await self.plugin.observe(observer, 1, self.now, "idle")
            self.assertEqual(scheduler.operation, "apply")
            self.assertIsNone(await self.plugin.prepare_steam_restart())
            watch_restart.assert_not_called()
            await scheduler.task

            token = await self.plugin.prepare_steam_restart()
            self.assertIsNotNone(token)
            self.assertEqual(watch_restart.call_args.args[-3:], (previous, "7", gaming))
            scheduler.apply_pending = True
            scheduler.next_apply = 0
            await self.plugin.observe(observer, 2, self.now, "idle")
            self.assertIsNone(scheduler.operation)
            status = await self.plugin.apply_updates_once()
            self.assertEqual(status["apply_once_reason"], "operation_in_progress")
            self.assertIsNone(scheduler.operation)

            await self.plugin.cancel_steam_restart("stale-token")
            self.assertEqual((await self.plugin.get_status())["apply_once_reason"], "operation_in_progress")
            watcher = self.plugin.steam_restart
            await self.plugin.cancel_steam_restart(token)
            with self.assertRaises(asyncio.CancelledError):
                await watcher
            await self.plugin.observe(observer, 3, self.now, "idle")
            self.assertEqual(scheduler.operation, "apply")
            await scheduler.task

    async def test_restart_refresh_keeps_batch_history_and_cannot_clear_a_newer_batch(self):
        slot, capabilities = self.available_update()
        self.state.write_json("apply.json", {
            "at": self.now + 1, "capabilities": capabilities, "error": None,
            "batch": {"results": [{**slot, "status": "updated"}], "restart_pending": True},
        })
        async def run_in_fixture(operation, *args):
            return operation(*args)

        with (
            patch.object(backend, "restart_is_clear", return_value=True) as query,
            patch.object(backend.asyncio, "to_thread", side_effect=run_in_fixture),
        ):
            status = await self.plugin.get_status()
            self.assertTrue(status["apply"]["restart_pending"])
            await self.plugin.restart_refresh
            status = await self.plugin.get_status()
            self.assertFalse(status["apply"]["restart_pending"])
            self.assertTrue(status["last_apply_report"]["restart_pending"])
            query.assert_called_once_with(False)

            reloaded = backend.Plugin()
            reloaded.state = protonplus_updater.StateDirectory(self.state.path)
            reloaded.scheduler = protonplus_updater.Scheduler(reloaded.state, NoUpdates())
            self.assertFalse((await reloaded.get_status())["restart_pending"])
            self.assertIsNone(reloaded.restart_refresh)

            latest = self.state.read_json("check.json")
            latest["at"] = self.now + 2
            latest["batch"]["restart_pending"] = True
            self.state.write_json("check.json", latest)
            status = await self.plugin.get_status()
            self.assertTrue(status["check"]["restart_pending"])
            self.assertIsNone(status["apply"])
            status = await reloaded.get_status()
            self.assertTrue(status["restart_pending"])
            await reloaded.restart_refresh

    async def test_failed_check_keeps_pending_restart_until_steam_restarts(self):
        slot, capabilities = self.available_update()
        self.state.write_json("apply.json", {
            "at": self.now + 1, "capabilities": capabilities, "error": None, "native": True,
            "batch": {"results": [{**slot, "status": "updated"}], "restart_pending": True},
        })
        self.state.write_json("check.json", {
            "at": self.now + 2, "batch": None, "error": "Release check failed",
        })

        async def run_in_fixture(operation, *args):
            return operation(*args)

        with (
            patch.object(backend, "restart_is_clear", side_effect=[False, True]) as query,
            patch.object(backend.asyncio, "to_thread", side_effect=run_in_fixture),
        ):
            status = await self.plugin.get_status()
            self.assertTrue(status["restart_pending"])
            self.assertEqual(status["error"], "Release check failed")
            self.assertIsNone(status["apply"])
            await self.plugin.restart_refresh

            self.state.write_json("check.json", {
                "at": self.now + 3, "error": None,
                "batch": {"status": "failed", "results": [], "restart_pending": None},
            })
            self.plugin.next_restart_refresh = 0
            status = await self.plugin.get_status()
            self.assertTrue(status["restart_pending"])
            self.assertEqual(status["check"]["status"], "failed")
            await self.plugin.restart_refresh

            status = await self.plugin.get_status()
            self.assertFalse(status["restart_pending"])
            self.assertTrue(status["last_apply_report"]["restart_pending"])
            self.assertEqual(query.call_count, 2)
            query.assert_called_with(True)

    async def test_confirmed_clear_survives_failed_checks_and_backend_reload(self):
        slot, capabilities = self.available_update()
        apply = {
            "at": self.now + 1, "capabilities": capabilities, "error": None, "native": True,
            "batch": {"results": [{**slot, "status": "updated"}], "restart_pending": True},
        }
        self.state.write_json("apply.json", apply)
        self.state.write_json("check.json", {
            "at": self.now + 2, "capabilities": capabilities, "error": None, "native": True,
            "batch": {"results": [], "restart_pending": False},
        })
        self.assertFalse((await self.plugin.get_status())["restart_pending"])

        with (
            patch.object(protonplus_updater, "wall_ms", side_effect=[self.now + 3, self.now + 4, self.now + 6]),
            patch.object(protonplus_updater, "host_environment", side_effect=RuntimeError("Release check failed")),
        ):
            protonplus_updater.run_operation(self.state, "check")
            self.assertFalse((await self.plugin.get_status())["restart_pending"])
            protonplus_updater.run_operation(self.state, "check")
            reloaded = backend.Plugin()
            reloaded.state = protonplus_updater.StateDirectory(self.state.path)
            reloaded.scheduler = protonplus_updater.Scheduler(reloaded.state, NoUpdates())
            status = await reloaded.get_status()
            self.assertFalse(status["restart_pending"])
            self.assertEqual(status["error"], "Release check failed")
            self.assertIsNone(reloaded.restart_refresh)

            self.state.write_json("apply.json", {**apply, "at": self.now + 5})
            protonplus_updater.run_operation(self.state, "check")
            with patch.object(backend.asyncio, "to_thread", return_value=False):
                self.assertTrue((await reloaded.get_status())["restart_pending"])
                await reloaded.restart_refresh

    async def test_unknown_apply_preserves_latest_known_restart_status(self):
        slot, capabilities = self.available_update()
        check = self.state.read_json("check.json")
        check["batch"]["restart_pending"] = True
        self.state.write_json("check.json", check)
        failed = {"status": "failed", "reason": "discovery_failed", "results": [],
                  "updated_count": 0, "restart_pending": None}
        clear = {"status": "ok", "results": [{**slot, "status": "up_to_date"}],
                 "updated_count": 0, "restart_pending": False}

        with (
            patch.object(protonplus_updater, "wall_ms", side_effect=lambda: self.now),
            patch.object(protonplus_updater, "host_environment", return_value={}),
            patch.object(protonplus_updater, "find_protonplus", return_value=protonplus_updater.FLATPAK_APP),
            patch.object(protonplus_updater, "invoke", side_effect=(capabilities, failed, capabilities, clear,
                                                                   capabilities, failed)),
            patch.object(backend.asyncio, "to_thread", return_value=False) as refresh,
        ):
            self.now += 1
            protonplus_updater.run_operation(self.state, "apply")
            status = await self.plugin.get_status()
            self.assertTrue(status["restart_pending"])
            self.assertEqual(status["apply"], failed)
            await self.plugin.restart_refresh
            refresh.assert_awaited_once_with(backend.restart_is_clear, False)

            self.now += 1
            protonplus_updater.run_operation(self.state, "apply")
            self.assertFalse((await self.plugin.get_status())["restart_pending"])

            self.now += 1
            protonplus_updater.run_operation(self.state, "apply")
            reloaded = backend.Plugin()
            reloaded.state = protonplus_updater.StateDirectory(self.state.path)
            reloaded.scheduler = protonplus_updater.Scheduler(reloaded.state, NoUpdates())
            status = await reloaded.get_status()
            self.assertFalse(status["restart_pending"])
            self.assertEqual(status["last_apply_report"], failed)
            self.assertIsNone(reloaded.restart_refresh)

    async def test_delayed_notice_uses_a_newer_restart_confirmation_for_its_package(self):
        self.state.set_automatic(False)
        slot, capabilities = self.available_update()
        updated = {"status": "ok", "results": [{**slot, "status": "updated"}],
                   "updated_count": 1, "restart_pending": True}
        cleared = {"status": "ok", "results": [], "updated_count": 0, "restart_pending": False}

        token = await self.plugin.open_observer()
        await self.plugin.observe(token, 1, self.now, "idle")
        flatpak, native = protonplus_updater.FLATPAK_APP, ("/usr/bin/protonplus",)
        for application, expected in ((flatpak, False), (native, True)):
            with (
                self.subTest(check_application=application),
                patch.object(protonplus_updater, "wall_ms", return_value=self.now + 1),
                patch.object(protonplus_updater, "host_environment", return_value={}),
                patch.object(protonplus_updater, "find_protonplus", side_effect=(flatpak, application)),
                patch.object(protonplus_updater, "invoke", side_effect=(capabilities, updated, capabilities, cleared)),
                patch.object(backend.asyncio, "to_thread", return_value=False),
            ):
                protonplus_updater.run_operation(self.state, "apply")
                protonplus_updater.run_operation(self.state, "check")
                notice = await self.plugin.claim_notice(token)
                self.assertEqual(notice, {"count": 1, "restart_pending": expected, "receipt_warning": False})
                if self.plugin.restart_refresh:
                    await self.plugin.restart_refresh
                self.assertIsNone(await self.plugin.claim_notice(token))

    async def test_shortcut_requests_only_arm_the_watcher_when_steam_must_restart(self):
        missing = {"status": "missing", "shortcut_app_id": None, "reason": None}
        queued = {"status": "restart_required", "shortcut_app_id": None, "reason": None}

        async def run_in_fixture(operation, action):
            return operation(action)

        with (
            patch.object(backend, "request_shortcut", side_effect=[missing, queued, queued]) as request,
            patch.object(backend, "arm_shortcut_watch") as watch,
            patch.object(backend.asyncio, "to_thread", side_effect=run_in_fixture),
        ):
            self.assertEqual(await self.plugin.get_shortcut_status(), missing)
            watch.assert_not_awaited()
            self.assertEqual(await self.plugin.create_shortcut(), queued)
            request.assert_called_with("create")
            watch.assert_awaited_once_with(self.state)
            watch.side_effect = OSError("fixture watcher startup failed")
            result = await self.plugin.get_shortcut_status()
        self.assertEqual(result["reason"], "shortcut_watch_unavailable")
