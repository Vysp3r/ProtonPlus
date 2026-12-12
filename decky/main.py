"""Decky Loader API v1 backend."""

import asyncio
import os
import time
import uuid
from pathlib import Path

from protonplus_updater import (
    DetachedUpdater, MAX_AGE_MS, Scheduler, StateDirectory, arm_shortcut_watch, request_shortcut,
    restart_is_clear, shortcut_unavailable, steam_session, steam_account, wall_ms,
)

RESTART_REFRESH_SECONDS = 30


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
            self.scheduler.tick(self._current_state())

    def _current_state(self):
        if self._current_session_mode() is not True:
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

    async def _unload(self):
        self._invalidate()
        self.observer = None
        if self.timer:
            self.timer.cancel()
        if self.shortcut_startup:
            self.shortcut_startup.cancel()
        if self.restart_refresh:
            self.restart_refresh.cancel()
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
            or not 0 <= wall_ms() - stamp < MAX_AGE_MS or status not in {"idle", "playing", "unknown"}
        ):
            return False
        self.sequence = sequence
        # Block immediately on game-start signals, including while the host
        # login-session probe is still in flight.
        if status != "idle":
            self._clear_observations()
            self.game_state = status
        session, gaming = await steam_session(os.geteuid())
        if token != self.observer or sequence != self.sequence or not 0 <= wall_ms() - stamp < MAX_AGE_MS:
            return False
        if session is None:
            self._invalidate()
            return True
        if self.session != session or not 0 <= wall_ms() - self.observed_ms < MAX_AGE_MS:
            self._invalidate()
        self.session = session
        self.gaming = gaming
        self.observed_ms = stamp
        if not gaming:
            return True
        self.game_state = status
        if self.state.automatic:
            self.state.write("observation-v1", self._observation())
        elif self.scheduler.manual_epoch == self.epoch:
            self.state.write("manual-observation-v1", self._observation())
        self.scheduler.tick(status)
        return True

    async def check_updates(self):
        if self.scheduler:
            self.scheduler.request("check")
        return await self.get_status()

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
        if self.scheduler and self._apply_once_reason(self._reports()) is None:
            if self.state.automatic:
                self.scheduler.request("apply")
            else:
                epoch = self.epoch
                self.scheduler.request("apply", lambda: self._begin_manual_observation(epoch))
        return await self.get_status()

    def _begin_manual_observation(self, epoch):
        if self.state.automatic or self.epoch != epoch or self._current_state() != "idle":
            raise RuntimeError("Steam's update state changed. Wait for Gaming Mode to be idle and try again.")
        return self.epoch, self._observation()

    async def set_automatic(self, enabled):
        can_enable = (
            self.scheduler and self.scheduler.operation != "apply"
            and self._capabilities_allow_apply(self._reports())
        )
        if self.scheduler and type(enabled) is bool and (not enabled or can_enable):
            self._invalidate()
            self.scheduler.configure(enabled)
        return await self.get_status()

    def _reports(self):
        return {action: self.state.read_json(action + ".json") for action in ("capabilities", "check", "apply")}

    @staticmethod
    def _latest_report(reports):
        return max((report for report in reports.values() if report), key=lambda report: report["at"], default={})

    def _capabilities_allow_apply(self, reports):
        capabilities = self._latest_report(reports).get("capabilities") or {}
        return capabilities.get("supported") is True and capabilities.get("automatic_apply") is True

    def _apply_once_reason(self, reports):
        capabilities = self._latest_report(reports).get("capabilities") or {}
        if capabilities.get("supported") is not True:
            return "updater_unavailable"
        if capabilities.get("manual_apply") is not True:
            return "manual_apply_unsupported"
        gaming = self._current_session_mode()
        if gaming is False:
            return "desktop_mode"
        if gaming is None:
            return "session_unknown"
        game_state = self._current_state()
        if game_state == "playing":
            return "game_running"
        if game_state != "idle":
            return "game_state_unknown"
        if self.scheduler.operation:
            return "operation_in_progress"
        if self.state.apply_progress():
            return "operation_in_progress"
        check = reports["check"] or {}
        apply = reports["apply"] or {}
        resolved = {
            (row["tool_id"], row["slot"])
            for row in (apply.get("batch") or {}).get("results", [])
            if row["status"] in {"updated", "up_to_date"}
        } if apply.get("at", 0) >= check.get("at", 0) else set()
        available = any(
            (row["status"] == "available" or row.get("recovery_pending"))
            and (row["tool_id"], row["slot"]) not in resolved
            for row in (check.get("batch") or {}).get("results", [])
        )
        return None if available else "no_updates"

    async def _refresh_restart(self, report_key):
        if await asyncio.to_thread(restart_is_clear):
            self.cleared_restart_report = report_key
        self.next_restart_refresh = time.monotonic() + RESTART_REFRESH_SECONDS

    def _current_restart_report(self, action, report):
        batch = report.get("batch")
        if not batch or batch.get("restart_pending") is not True:
            return batch
        report_key = (action, report["at"])
        if report_key == self.cleared_restart_report:
            return {**batch, "restart_pending": False}
        if ((not self.restart_refresh or self.restart_refresh.done())
                and time.monotonic() >= self.next_restart_refresh):
            self.restart_refresh = asyncio.create_task(self._refresh_restart(report_key))
        return batch

    async def get_status(self):
        if not self.scheduler:
            return {"automatic": False, "can_enable": False, "game_state": "unknown",
                    "operation": None, "error": self.error, "last_check": None, "check": None, "apply": None,
                    "progress": None, "waiting_for_idle": False,
                    "gaming_session": None, "can_apply_once": False, "apply_once_reason": "updater_unavailable",
                    "last_apply": None, "last_apply_report": None, "last_apply_error": None}

        reports = self._reports()
        latest = self._latest_report(reports)
        check = reports["check"] or {}
        apply = reports["apply"] or {}
        apply_reason = self._apply_once_reason(reports)
        show_apply = apply.get("at", 0) >= check.get("at", 0) and apply.get("batch") is not None
        progress = self.state.apply_progress()
        return {
            "automatic": self.state.automatic,
            "can_enable": self._capabilities_allow_apply(reports),
            "game_state": self._current_state(),
            "gaming_session": self._current_session_mode(),
            "can_apply_once": apply_reason is None,
            "apply_once_reason": apply_reason,
            "operation": "apply" if progress else self.scheduler.operation,
            "progress": progress,
            "waiting_for_idle": self.state.automatic and self.scheduler.apply_pending and self._current_state() != "idle",
            "error": self.scheduler.error or latest.get("error"),
            "last_check": check.get("at"),
            "last_apply": apply.get("at"),
            "last_apply_report": apply.get("batch"),
            "last_apply_error": apply.get("error"),
            "check": check.get("batch") if show_apply else self._current_restart_report("check", check),
            "apply": self._current_restart_report("apply", apply) if show_apply else None,
        }

    async def claim_notice(self, token):
        if self.state and token == self.observer and self._current_state() != "unknown":
            return self.state.claim_notification()
        return None
