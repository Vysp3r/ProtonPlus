"""Decky Loader API v1 backend."""

import asyncio
import logging
import os
import time
import uuid
from pathlib import Path

from protonplus_updater import (
    DetachedUpdater, MAX_AGE_MS, Scheduler, StateDirectory, arm_shortcut_watch, available_updates, report_order, request_shortcut,
    restart_is_clear, shortcut_unavailable, steam_client_identity, steam_session,
    steam_account, wall_ms, watch_steam_restart,
)

RESTART_REFRESH_SECONDS = 30
CLEARED_RESTART_REPORT = "cleared-restart-report.json"


class Plugin:
    def __init__(self):
        self.state = None
        self.scheduler = None
        self.error = None
        self.observer = None
        self.epoch = None
        self.sequence = -1
        self.observed_ms = 0
        self.game_state = "unknown"
        self.session = None
        self.gaming = None
        self.timer = None
        self.shortcut_lock = asyncio.Lock()
        self.shortcut_startup = None
        self.restart_refresh = None
        self.next_restart_refresh = 0
        self.cleared_restart_report = None
        self.steam_restart = None
        self.steam_restart_token = None

    async def _main(self):
        try:
            user = steam_account()
            self.state = StateDirectory(Path(user.pw_dir) / ".protonplus-decky")
            self._invalidate()
            self.scheduler = Scheduler(self.state, DetachedUpdater(self.state))
            self.scheduler.request("capabilities")
            self.timer = asyncio.create_task(self._schedule())
            self.shortcut_startup = asyncio.create_task(self.get_shortcut_status())
        except (KeyError, OSError, RuntimeError) as error:
            self.error = str(error)

    async def _schedule(self):
        while True:
            await asyncio.sleep(1)
            self.scheduler.tick(self._current_state(), allow_apply=not self._steam_restart_pending())

    def _current_state(self):
        if self._current_session_mode() is None:
            return "unknown"
        return self.game_state

    def _current_session_mode(self):
        return self.gaming if 0 <= wall_ms() - self.observed_ms < MAX_AGE_MS else None

    def _clear_observations(self):
        if self.state:
            self.state.remove("observation-v1")
            self.state.remove("manual-observation-v1")

    def _invalidate(self):
        self._clear_observations()
        self.epoch = uuid.uuid4().hex
        self.observed_ms = 0
        self.game_state = "unknown"
        self.session = None
        self.gaming = None

    def _observation(self):
        return f"{self.session}\n{self.epoch}\n{self.observed_ms}\n{self.game_state}\n"

    def _publish_observation(self):
        if self.state.automatic:
            self.state.write("observation-v1", self._observation())
        elif self.scheduler.manual_epoch == self.epoch:
            self.state.write("manual-observation-v1", self._observation())

    async def _unload(self):
        self._invalidate()
        self.observer = None
        if self.timer:
            self.timer.cancel()
        if self.shortcut_startup:
            self.shortcut_startup.cancel()
        if self.restart_refresh:
            self.restart_refresh.cancel()
        if self.steam_restart:
            self.steam_restart.cancel()
        if self.scheduler:
            self.scheduler.stop()

    async def _uninstall(self):
        self._invalidate()
        if self.state:
            self.state.set_automatic(False)

    async def open_observer(self):
        if not self.state:
            return None
        self._invalidate()
        self.observer = uuid.uuid4().hex
        self.sequence = -1
        return self.observer

    async def close_observer(self, token):
        if token == self.observer:
            self._invalidate()
            self.observer = None

    async def observe(self, token, sequence, stamp, status):
        if (
            self.observer is None or token != self.observer or type(sequence) is not int
            or sequence <= self.sequence or type(stamp) is not int
            or not 0 <= wall_ms() - stamp < MAX_AGE_MS
            or status not in ("idle", "playing", "unknown", "inactive")
        ):
            return False
        self.sequence = sequence
        if status == "inactive":
            self._invalidate()
            return True
        # Block immediately on game-start signals, including while the host
        # login-session probe is still in flight. Keep the prior timestamp so
        # this cannot renew ownership before the current login is verified.
        if status != "idle":
            self.game_state = status
            if self._current_session_mode() is not None:
                self._publish_observation()
        session, gaming = await steam_session(os.geteuid())
        if token != self.observer or sequence != self.sequence or not 0 <= wall_ms() - stamp < MAX_AGE_MS:
            return False
        if session is None:
            self._invalidate()
            return True
        if self.session != session or self._current_session_mode() is not gaming:
            self._invalidate()
        self.session = session
        self.gaming = gaming
        self.observed_ms = stamp
        self.game_state = status
        self._publish_observation()
        self.scheduler.tick(status, allow_apply=not self._steam_restart_pending())
        return True

    async def check_updates(self):
        if self.scheduler:
            self.scheduler.request("check")
        return await self.get_status()

    def _steam_restart_pending(self):
        return self.steam_restart is not None and not self.steam_restart.done()

    async def prepare_steam_restart(self):
        gaming = self._current_session_mode()
        if (not self.scheduler or gaming is None or self.game_state != "idle"
                or self.scheduler.operation == "apply" or self.state.apply_progress()):
            return None
        home = self.state.path.parent
        try:
            root = (home / ".steam" / "root").resolve()
            if not root.is_dir():
                root = (home / ".local" / "share" / "Steam").resolve()
        except (OSError, RuntimeError):
            return None
        previous = steam_client_identity(home, root)
        if previous is None and not gaming:
            return None
        if self.steam_restart:
            self.steam_restart.cancel()
        # Applying and preparing a restart both reserve their operation before yielding.
        self.steam_restart_token = uuid.uuid4().hex
        self.steam_restart = asyncio.create_task(watch_steam_restart(home, root, previous, self.session, gaming))
        return self.steam_restart_token

    async def cancel_steam_restart(self, token):
        if self.steam_restart and token == self.steam_restart_token:
            self.steam_restart.cancel()
            self.steam_restart = None
            self.steam_restart_token = None

    async def get_shortcut_status(self):
        return await self._shortcut("status")

    async def create_shortcut(self):
        return await self._shortcut("create")

    async def _shortcut(self, action):
        if not self.state:
            return shortcut_unavailable("shortcut_unavailable", self.error or "ProtonPlus is starting.")
        async with self.shortcut_lock:
            result = await asyncio.to_thread(request_shortcut, action)
            if result["status"] == "restart_required":
                try:
                    await arm_shortcut_watch(self.state)
                except (KeyError, OSError, RuntimeError):
                    return shortcut_unavailable(
                        "shortcut_watch_unavailable",
                        "Decky could not watch for Steam to close. Reload the plugin and try again.",
                    )
            return result

    async def apply_updates_once(self):
        if self.scheduler:
            reports = self.state.read_reports()
            if self._apply_once_reason(reports, available_updates(reports)) is None:
                if self.state.automatic:
                    self.scheduler.request("apply")
                else:
                    epoch = self.epoch
                    self.scheduler.request("apply", lambda: self._begin_manual_observation(epoch))
        return await self.get_status()

    def _begin_manual_observation(self, epoch):
        if self.state.automatic or self.epoch != epoch or self._current_state() != "idle":
            raise RuntimeError("Steam's update state changed. Wait for Steam to be idle and try again.")
        return self.epoch, self._observation()

    async def set_automatic(self, enabled):
        can_enable = (
            self.scheduler and self.scheduler.operation != "apply"
            and self._capabilities_allow_apply(self.state.read_reports())
        )
        if self.scheduler and type(enabled) is bool and (not enabled or can_enable):
            # Changing scheduling ownership revokes old apply authorizations.
            # Keep the Steam observation and its original expiry for the new owner.
            self._clear_observations()
            self.epoch = uuid.uuid4().hex
            self.scheduler.configure(enabled)
            if enabled and self._current_session_mode() is not None:
                self._publish_observation()
        return await self.get_status()

    @staticmethod
    def _latest_report(reports):
        return max(reports.values(), key=report_order)

    def _capabilities_allow_apply(self, reports):
        capabilities = self._latest_report(reports).get("capabilities") or {}
        return capabilities.get("supported") is True and capabilities.get("automatic_apply") is True

    def _apply_once_reason(self, reports, available_updates):
        capabilities = self._latest_report(reports).get("capabilities") or {}
        if capabilities.get("supported") is not True:
            return "updater_unavailable"
        if capabilities.get("manual_apply") is not True:
            return "manual_apply_unsupported"
        gaming = self._current_session_mode()
        if gaming is None:
            return "session_unknown"
        game_state = self._current_state()
        if game_state == "playing":
            return "game_running"
        if game_state != "idle":
            return "game_state_unknown"
        if self.scheduler.operation or self._steam_restart_pending() or self.state.apply_progress():
            return "operation_in_progress"
        return None if available_updates else "no_updates"

    async def _refresh_restart(self, report_key):
        if await asyncio.to_thread(restart_is_clear, report_key["native"]):
            self.cleared_restart_report = report_key
            try:
                self.state.write_json(CLEARED_RESTART_REPORT, report_key)
            except OSError:
                logging.getLogger(__name__).warning("Could not save the confirmed Steam restart status", exc_info=True)
        self.next_restart_refresh = time.monotonic() + RESTART_REFRESH_SECONDS

    def _current_restart_report(self, action, report):
        batch = report.get("batch")
        if not batch or batch.get("restart_pending") is not True:
            return batch
        report_key = {"action": action, "at": report["at"], "native": report.get("native") is True}
        if "sequence" in report:
            report_key["sequence"] = report["sequence"]
        if report_key == self.cleared_restart_report or report_key == self.state.read_json(CLEARED_RESTART_REPORT):
            return {**batch, "restart_pending": False}
        if ((not self.restart_refresh or self.restart_refresh.done())
                and time.monotonic() >= self.next_restart_refresh):
            self.restart_refresh = asyncio.create_task(self._refresh_restart(report_key))
        return batch

    @staticmethod
    def _latest_restart_report(check, apply, native=None):
        known = []
        for action, report in (("apply", apply), ("check", check)):
            if type((report.get("batch") or {}).get("restart_pending")) is bool:
                observation = report
            else:
                observation = report.get("last_restart_" + action)
            if observation and (native is None or observation.get("native") is native):
                known.append((action, observation))
        return max(known, key=lambda item: report_order(item[1]), default=(None, None))

    async def get_status(self):
        if not self.scheduler:
            return {"automatic": False, "can_enable": False, "game_state": "unknown",
                    "operation": None, "error": self.error, "last_check": None, "check": None, "apply": None,
                    "progress": None, "waiting_for_idle": False,
                    "gaming_session": None, "can_apply_once": False, "apply_once_reason": "updater_unavailable",
                    "last_apply": None, "last_apply_report": None, "last_apply_error": None, "available_updates": [],
                    "restart_pending": False}

        reports = self.state.read_reports()
        latest = self._latest_report(reports)
        check = reports["check"] or {}
        apply = reports["apply"] or {}
        pending_updates = available_updates(reports)
        apply_reason = self._apply_once_reason(reports, pending_updates)
        show_apply = report_order(apply) >= report_order(check) and apply.get("batch") is not None
        check_batch = check.get("batch")
        apply_batch = apply.get("batch") if show_apply else None
        restart_pending = False
        action, report = self._latest_restart_report(check, apply)
        if report is not None:
            restart_batch = self._current_restart_report(action, report)
            restart_pending = restart_batch["restart_pending"]
            if show_apply and report is apply:
                apply_batch = restart_batch
            elif not show_apply and report is check:
                check_batch = restart_batch
        progress = self.state.apply_progress()
        return {
            "automatic": self.state.automatic,
            "can_enable": self._capabilities_allow_apply(reports),
            "game_state": self._current_state(),
            "gaming_session": self._current_session_mode(),
            "can_apply_once": apply_reason is None,
            "apply_once_reason": apply_reason,
            "available_updates": pending_updates,
            "operation": "apply" if progress else self.scheduler.operation,
            "progress": progress,
            "waiting_for_idle": self.state.automatic and self.scheduler.apply_pending and self._current_state() != "idle",
            "error": self.scheduler.error or latest.get("error"),
            "last_check": check.get("at"),
            "last_apply": apply.get("at"),
            "last_apply_report": apply.get("batch"),
            "last_apply_error": apply.get("error"),
            "check": check_batch,
            "apply": apply_batch,
            "restart_pending": restart_pending is True,
        }

    async def claim_notice(self, token):
        if not self.state or token != self.observer or self._current_state() == "unknown":
            return None
        notice = self.state.claim_notification()
        if not notice:
            return None
        source = notice.pop("source_report", None)
        if source and notice.get("restart_pending") is True:
            reports = self.state.read_reports()
            action, report = self._latest_restart_report(reports["check"], reports["apply"], source["native"])
            if report and report_order(report) >= report_order(source):
                batch = self._current_restart_report(action, report)
                notice["restart_pending"] = batch["restart_pending"]
        return notice
