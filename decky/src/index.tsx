import { callable, definePlugin, toaster } from "@decky/api";
import {
  ButtonItem, ConfirmModal, Navigation, PanelSection, PanelSectionRow, ToggleField, showModal, staticClasses,
} from "@decky/ui";
import { useEffect, useRef, useState, useSyncExternalStore } from "react";
import { GameActivity, type GameState } from "./game-state";

type Report = {
  status: string;
  reason?: string | null;
  updated_count: number;
  restart_pending: boolean | null;
  restart_warning?: string | null;
  results: Slot[];
};

type Slot = {
  status: string;
  reason: string | null;
  provider_id?: string;
  tool_id: string;
  slot: string;
  installed_version: string | null;
  available_version: string | null;
  restart_receipt_warning: boolean | string | null;
  recovery_pending: boolean;
};

type Status = {
  automatic: boolean;
  can_enable: boolean;
  can_apply_once: boolean;
  apply_once_reason: string | null;
  operation: "capabilities" | "check" | "apply" | null;
  gaming_session: boolean | null;
  game_state: GameState;
  error: string | null;
  last_check: number | null;
  check: Report | null;
  apply: Report | null;
  last_apply: number | null;
  last_apply_report: Report | null;
  last_apply_error: string | null;
};

type Notice = { count: number; restart_pending: boolean | null; receipt_warning: boolean };

type ShortcutStatus = {
  status: "ready" | "missing" | "restart_required" | "unavailable";
  shortcut_app_id: number | null;
  reason: string | null;
  message?: string;
};

const loadStatus = callable<[], Status>("get_status");
const check = callable<[], Status>("check_updates");
const applyOnce = callable<[], Status>("apply_updates_once");
const configure = callable<[enabled: boolean], Status>("set_automatic");
const openObserver = callable<[], string | null>("open_observer");
const closeObserver = callable<[token: string], void>("close_observer");
const observe = callable<[token: string, sequence: number, stamp: number, state: GameState], boolean>("observe");
const claimNotice = callable<[token: string], Notice | null>("claim_notice");
const getShortcutStatus = callable<[], ShortcutStatus>("get_shortcut_status");
const createShortcut = callable<[], ShortcutStatus>("create_shortcut");

const initial: Status = {
  automatic: false, can_enable: false, can_apply_once: false, apply_once_reason: "operation_in_progress",
  operation: "capabilities", gaming_session: null, game_state: "unknown",
  error: null, last_check: null, check: null, apply: null,
  last_apply: null, last_apply_report: null, last_apply_error: null,
};

type Unregister = { unregister: () => void };
type Steam = {
  Apps?: { RunGame?: (gameId: string, launchOptions: string, option: number, source: number) => void };
  UI?: { GetUIMode?: () => Promise<number>; RegisterForUIModeChanged?: (handler: (mode: number) => void) => Unregister };
  GameSessions?: {
    RegisterForAppLifetimeNotifications?: (handler: (event: Parameters<GameActivity["lifetime"]>[0]) => void) => Unregister;
  };
};

const globals = globalThis as typeof globalThis & {
  SteamClient?: Steam;
  SteamUIStore?: { RunningApps?: unknown; IsAnyAppRunning?: () => boolean };
};

// EUIMode.GamePad in Steam's UI API. The backend separately confirms an
// active Gamescope login, since Big Picture also uses this frontend mode.
const GAMEPAD_MODE = 4;
// SteamClient's ELaunchSource._2ftLibraryDetails.
const LIBRARY_DETAILS_LAUNCH_SOURCE = 100;

function withTimeout<T>(promise: Promise<T>, delay: number): Promise<T> {
  return new Promise((resolve, reject) => {
    const timer = setTimeout(() => reject(new Error("Steam UI observation timed out.")), delay);
    void promise.then(resolve, reject).finally(() => clearTimeout(timer));
  });
}

const reasons: Record<string, string> = {
  desktop_mode: "Switch to Gaming Mode to apply updates.",
  session_unknown: "Waiting for an active Gaming Mode session.",
  updater_unavailable: "Waiting for a compatible ProtonPlus Flatpak.",
  manual_apply_unsupported: "Update the ProtonPlus Flatpak in Desktop Mode to apply updates once.",
  no_updates: "No updates are ready to apply.",
  game_running: "A game is running.",
  game_state_unknown: "Waiting for a fresh idle observation from Steam.",
  compatibility_process_active: "A compatibility tool process is still active.",
  process_state_unknown: "ProtonPlus could not confirm which compatibility processes are running.",
  operation_in_progress: "Another ProtonPlus operation is in progress.",
  incompatible_variant: "The latest release is incompatible with the installed variant.",
  slot_changed: "The installed tool changed during the check.",
  symlinked_slot: "The slot points to a symlink.",
  ownership_unverified: "ProtonPlus could not verify ownership of this slot.",
  canceled: "The operation was canceled.",
  release_lookup_timeout: "The release lookup timed out.",
  rate_limited: "The release server is rate limiting requests.",
  filesystem_error: "ProtonPlus could not write or recover the installation.",
  download_failed: "The release download failed.",
  extraction_failed: "ProtonPlus could not extract the archive.",
  invalid_data: "The release or installed tool data is invalid.",
  update_failed: "ProtonPlus could not complete the update.",
  launcher_unavailable: "ProtonPlus could not find native Steam.",
  unsupported_platform: "Use the ProtonPlus Flatpak with native Steam in SteamOS Gaming Mode.",
  discovery_failed: "ProtonPlus could not discover the installed tools.",
};

function describeReason(reason?: string | null) {
  return reason ? reasons[reason] ?? "See the ProtonPlus updater log for details." : null;
}

function summary(status: Status, available: number) {
  if (status.operation === "capabilities") return "Looking for the ProtonPlus Flatpak…";
  if (status.operation === "check") return "Checking for updates…";
  if (status.operation === "apply") return "Applying available updates…";
  if (status.error) return status.error;
  const report = status.apply ?? status.check;
  if (report?.status === "partial") return "Some slots could not be processed.";
  if (report?.status === "failed") return describeReason(report.reason) ?? "Some slots could not be processed.";
  if (report?.status === "canceled") return "Update canceled.";
  if (status.apply?.status === "deferred") return "Updates deferred.";
  if (status.apply?.updated_count) return updatedLabel(status.apply.updated_count);
  if (!status.check) return "Ready to check for updates.";
  if (available === 0) return "No updates available.";
  if (status.automatic && status.game_state === "playing") return "Updates deferred while a game is running.";
  if (status.automatic && status.game_state === "unknown") return "Waiting for Steam to confirm that games are closed.";
  return `${available} update(s) available.`;
}

function updatedLabel(count: number) {
  return `Updated ${count} compatibility tool${count === 1 ? "" : "s"}.`;
}

const slotOutcomes: Record<string, string> = {
  updated: "Updated",
  up_to_date: "Up to date",
  deferred: "Deferred",
  busy: "Busy",
  skipped: "Skipped",
  failed: "Failed",
};

function restartStatus(report: Report | null, showClear = false) {
  if (!report) return null;
  if (report.restart_pending === true) return "Restart Steam to load updated tools.";
  if (report.restart_pending === null || report.restart_warning ||
      report.results.some(row => row.restart_receipt_warning)) {
    return "ProtonPlus could not confirm the saved restart reminder.";
  }
  return showClear ? "No Steam restart pending." : null;
}

const shortcutReasons: Record<string, string> = {
  unsupported_platform: "Shortcut setup requires native Steam and the ProtonPlus Flatpak on SteamOS.",
  gaming_mode_required: "Switch to Gaming Mode to add ProtonPlus to Steam.",
  launcher_unavailable: "ProtonPlus could not find native Steam.",
  profile_unavailable: "Sign in to Steam to manage the ProtonPlus shortcut.",
  shortcut_conflict: "A conflicting shortcut already exists. Check your non-Steam shortcuts before retrying.",
  configuration_busy: "Steam configuration is busy. Check the shortcut again shortly.",
  configuration_unavailable: "ProtonPlus could not read Steam's shortcut configuration.",
  configuration_write_failed: "ProtonPlus could not save the shortcut request.",
  shortcut_incompatible: "Update the ProtonPlus Flatpak in Desktop Mode to manage its Steam shortcut.",
  shortcut_unavailable: "ProtonPlus shortcut setup is unavailable.",
  shortcut_watch_unavailable: "ProtonPlus could not watch for the Steam restart. Check the shortcut before restarting Steam.",
  restart_timeout: "Steam has not closed yet. Check the shortcut and try restarting Steam again.",
};

function launchShortcut(appId: number | null) {
  if (appId === null || !Number.isInteger(appId) || appId <= 0 || appId > 0xffffffff) {
    return "ProtonPlus returned an invalid Steam shortcut ID.";
  }
  const apps = globals.SteamClient?.Apps;
  if (!apps?.RunGame) return "Open ProtonPlus from the non-Steam section of your library.";

  // Steam expects an encoded 64-bit GameID for non-Steam shortcuts.
  const gameId = ((BigInt(appId) << 32n) | 0x02000000n).toString();
  try {
    if (window.appStore?.GetAppOverviewByAppID) {
      const overview = window.appStore.GetAppOverviewByAppID(appId);
      if (!overview || overview.gameid !== gameId || overview.display_name !== "ProtonPlus") {
        return "Steam has yet to load the ProtonPlus shortcut. Restart Steam, then try again.";
      }
    }
    apps.RunGame(gameId, "", -1, LIBRARY_DETAILS_LAUNCH_SOURCE);
    return null;
  } catch {
    return "Steam could not open ProtonPlus. Try launching it from the non-Steam section of your library.";
  }
}

function restartIsQueued(result: ShortcutStatus) {
  return result.status === "restart_required" && !result.reason && !result.message;
}

function ShortcutControls({ askToRestart }: { askToRestart: () => void }) {
  type Action = "check" | "create" | "open" | "restart";
  const [result, setResult] = useState<ShortcutStatus | null>(null);
  const [action, setAction] = useState<Action | null>("check");
  const [error, setError] = useState<string | null>(null);
  const active = useRef(false);
  const pending = useRef(false);

  async function run(nextAction: Action) {
    if (pending.current) return;
    pending.current = true;
    setAction(nextAction);
    setError(null);
    try {
      const next = await (nextAction === "create" ? createShortcut() : getShortcutStatus());
      if (!active.current) return;
      setResult(next);
      if (nextAction === "open" && next.status === "ready") {
        setError(launchShortcut(next.shortcut_app_id));
      }
      if (restartIsQueued(next)) {
        if (nextAction === "create") askToRestart();
        if (nextAction === "restart") {
          try {
            Navigation.OpenPowerMenu();
          } catch {
            setError("Open Steam’s power menu from the Steam button and choose Restart Steam.");
          }
        }
      }
    } catch {
      if (active.current) setError("Could not reach ProtonPlus to manage the Steam shortcut. Check again.");
    } finally {
      pending.current = false;
      if (active.current) setAction(null);
    }
  }

  useEffect(() => {
    active.current = true;
    void run("check");
    return () => { active.current = false; };
  }, []);

  const status = result?.status;
  const shortcutMessage = result?.message ?? (result?.reason ? shortcutReasons[result.reason] : null);
  const message = action === "check" || action === "restart" ? "Checking for the Steam shortcut…"
    : action === "create" ? "Adding ProtonPlus to Steam…"
    : action === "open" ? "Opening ProtonPlus…"
    : error ?? shortcutMessage ?? (status === "restart_required"
      ? "Shortcut queued. Choose Restart Steam in the Steam power menu. If it is unavailable, switch to Desktop Mode, exit Steam, then return to Gaming Mode."
      : status === "unavailable" ? "ProtonPlus shortcut setup is unavailable." : null);
  const button: { action: Action; label: string } = status === "missing" ? { action: "create", label: "Add ProtonPlus to Steam" }
    : status === "ready" ? { action: "open", label: "Open ProtonPlus" }
    : { action: "check", label: "Check Steam Shortcut" };
  const powerMenuAvailable = status === "restart_required" && !shortcutMessage &&
    typeof Navigation?.OpenPowerMenu === "function";
  return (
    <>
      {message && <PanelSectionRow><div role="status">{message}</div></PanelSectionRow>}
      <PanelSectionRow>
        <ButtonItem layout="below" disabled={action !== null} onClick={() => { void run(button.action); }}>
          {button.label}
        </ButtonItem>
      </PanelSectionRow>
      {powerMenuAvailable && (
        <PanelSectionRow>
          <ButtonItem layout="below" disabled={action !== null} onClick={() => { void run("restart"); }}>
            Open Steam Power Menu
          </ButtonItem>
        </PanelSectionRow>
      )}
    </>
  );
}

function UpdateDetails({ current, latest, askToRestart }: {
  current: Status; latest: Report | null; askToRestart: () => void;
}) {
  const session = current.gaming_session === true ? "Gaming Mode"
    : current.gaming_session === false ? "Desktop Mode" : "Steam session unconfirmed";
  const gameState = {
    idle: "No games running",
    playing: "A game is running",
    unknown: "Steam game state unavailable",
  }[current.game_state];
  const blocker = current.apply_once_reason === "no_updates" && !current.check
    ? "Run Check for Updates first." : describeReason(current.apply_once_reason);
  const restart = restartStatus(latest, true);
  const batchReason = describeReason(latest?.reason);
  const attempt = current.last_apply_report;
  const attemptMessage = current.last_apply_error ?? describeReason(attempt?.reason) ??
    (attempt?.status === "canceled" ? "Update canceled." : null);
  return (
    <>
      <PanelSectionRow>
        <div>
          <div>{session}</div>
          {current.gaming_session === true && <div>{gameState}</div>}
          {blocker && <div>{blocker}</div>}
          {current.error && <div>{current.error}</div>}
          {batchReason && <div>{batchReason}</div>}
          {restart && <div>{restart}</div>}
        </div>
      </PanelSectionRow>
      <ShortcutControls askToRestart={askToRestart} />
      <PanelSectionRow>
        <div>
          <div>Last update attempt</div>
          <div>{current.last_apply ? new Date(current.last_apply).toLocaleString() : "No update attempts yet"}</div>
          {attemptMessage && <div>{attemptMessage}</div>}
          {attempt && attempt.results.length === 0 && !attemptMessage && <div>No slots were updated.</div>}
        </div>
      </PanelSectionRow>
      {attempt?.results.map(row => (
        <PanelSectionRow key={`history:${row.tool_id}:${row.slot}`}>
          <div>
            <div>{row.slot} · {slotOutcomes[row.status] ?? row.status}</div>
            {row.status === "updated" && row.available_version && (
              <div>{row.installed_version ? `${row.installed_version} → ` : ""}{row.available_version}</div>
            )}
            {row.reason && <div>{describeReason(row.reason)}</div>}
            {row.restart_receipt_warning && <div>Restart reminder could not be saved.</div>}
          </div>
        </PanelSectionRow>
      ))}
    </>
  );
}

export default definePlugin(() => {
  const activity = new GameActivity();
  const listeners = new Set<() => void>();
  let status = initial;
  let stopped = false;
  let token: string | null = null;
  let sequence = 0;
  let sampling = false;
  let noticePending = false;
  let statusRequest = 0;
  let lifetimeRegistration: Unregister | undefined;
  let modeRegistration: Unregister | undefined;
  let restartPrompt: ReturnType<typeof showModal> | undefined;

  async function confirmShortcutRestart() {
    try {
      const next = await getShortcutStatus();
      if (stopped || next.status === "ready") return;
      if (restartIsQueued(next)) {
        Navigation.OpenPowerMenu();
        return;
      }
    } catch {
      // A failed recheck leaves the shortcut status available in Details.
    }
    if (!stopped) {
      toaster.toast({ title: "ProtonPlus", body: "Check the ProtonPlus shortcut in Details before restarting Steam." });
    }
  }

  function askToRestart() {
    // A Steam modal can remount Quick Access. Keep its lifetime with the plugin.
    if (stopped || restartPrompt || !ConfirmModal || typeof Navigation?.OpenPowerMenu !== "function") return;
    try {
      restartPrompt = showModal(
        <ConfirmModal
          strTitle="Restart Steam to finish adding ProtonPlus?"
          strDescription="The shortcut is queued. Choose Restart Steam in the power menu when you’re ready."
          strOKButtonText="Open Steam Power Menu"
          strCancelButtonText="Later"
          onOK={() => { void confirmShortcutRestart(); }}
        />,
        undefined,
        { bNeverPopOut: true, fnOnClose: () => { restartPrompt = undefined; } },
      );
    } catch {
      // The button and manual restart instructions in Details remain available.
    }
  }

  function setStatus(next: Status) {
    if (stopped) return;
    status = next;
    listeners.forEach(listener => listener());
  }

  async function updateStatus(action: () => Promise<Status>) {
    const request = ++statusRequest;
    try {
      const next = await action();
      if (request === statusRequest) setStatus(next);
    } catch {
      if (request === statusRequest) {
        setStatus({ ...status, operation: null, error: "Decky lost its connection to the ProtonPlus backend." });
      }
    }
  }

  function subscribe(listener: () => void) {
    listeners.add(listener);
    return () => { listeners.delete(listener); };
  }

  async function deliverNotice(observer: string) {
    if (noticePending) return;
    noticePending = true;
    try {
      const notice = await claimNotice(observer);
      if (!notice || stopped || token !== observer) return;
      const count = notice.count;
      const restart = notice.restart_pending === true ? " Restart Steam to load the updated tools."
        : notice.receipt_warning || notice.restart_pending === null ? " Restart status could not be confirmed." : "";
      toaster.toast({
        title: "ProtonPlus",
        body: updatedLabel(count) + restart,
      });
    } finally {
      noticePending = false;
    }
  }

  async function publish(state: GameState) {
    const observer = token;
    if (stopped || !observer) return;
    const sent = ++sequence;
    try {
      const accepted = await observe(observer, sent, Date.now(), state);
      if (stopped || sent !== sequence) return;
      if (!accepted) {
        token = null;
      } else if (state !== "unknown") {
        await deliverNotice(observer);
      }
    } catch {
      if (sent === sequence) token = null;
    }
  }

  async function sample() {
    if (sampling || stopped) return;
    sampling = true;
    try {
      if (!token) {
        const opened = await openObserver();
        if (stopped) {
          if (opened) await closeObserver(opened);
          return;
        }
        token = opened;
      }
      const before = sequence;
      let mode: number | undefined;
      let snapshot: unknown;
      let anyRunning: unknown;
      try {
        const readMode = globals.SteamClient?.UI?.GetUIMode?.();
        if (readMode) mode = await withTimeout(readMode, 1500);
        snapshot = globals.SteamUIStore?.RunningApps;
        anyRunning = globals.SteamUIStore?.IsAnyAppRunning?.();
      } catch {
        mode = undefined;
      }
      if (before === sequence) {
        const state = activity.sample(Date.now(), mode === GAMEPAD_MODE, !!lifetimeRegistration, anyRunning, snapshot);
        await publish(state);
      }
    } catch {
      token = null;
    } finally {
      sampling = false;
    }
  }

  try {
    lifetimeRegistration = globals.SteamClient?.GameSessions?.RegisterForAppLifetimeNotifications?.(event => {
      void publish(activity.lifetime(event));
    });
    modeRegistration = globals.SteamClient?.UI?.RegisterForUIModeChanged?.(mode => {
      if (mode !== GAMEPAD_MODE) {
        activity.sample(Date.now(), false, !!lifetimeRegistration, undefined, undefined);
        void publish("unknown");
      }
    });
  } catch {
    // The poller keeps reporting unknown when Steam APIs are unavailable.
  }

  const timer = setInterval(() => {
    void sample();
    void updateStatus(loadStatus);
  }, 2000);
  void sample();
  void updateStatus(loadStatus);

  function Panel() {
    const current = useSyncExternalStore(subscribe, () => status);
    const [detailsOpen, setDetailsOpen] = useState(false);
    const latest = current.apply ?? current.check;
    const applyBySlot = new Map(current.apply?.results.map(row => [`${row.tool_id}:${row.slot}`, row]));
    const available = (current.check?.results ?? []).filter(row => {
      const applied = applyBySlot.get(`${row.tool_id}:${row.slot}`);
      const resolved = applied?.status === "updated" || applied?.status === "up_to_date";
      return !resolved && (row.status === "available" || row.recovery_pending);
    });
    const problems = latest?.results.filter(row => !!describeReason(row.reason) &&
      ["failed", "deferred", "busy", "skipped"].includes(row.status)) ?? [];
    const restart = restartStatus(latest);
    return (
      <PanelSection>
        <PanelSectionRow>
          <div role="status">
            <div>{summary(current, available.length)}</div>
            <div>{current.last_check ? `Last check: ${new Date(current.last_check).toLocaleString()}` : "No checks yet"}</div>
          </div>
        </PanelSectionRow>
        {available.map(row => (
          <PanelSectionRow key={`${row.tool_id}:${row.slot}`}>
            <div>{row.slot}{row.available_version && row.available_version !== row.installed_version
              ? ` · ${row.installed_version ?? "Installed"} → ${row.available_version}`
              : row.recovery_pending ? " · Recovery pending" : ""}</div>
          </PanelSectionRow>
        ))}
        {problems.map(row => (
          <PanelSectionRow key={`problem:${row.tool_id}:${row.slot}`}>
            <div>{row.slot} · {describeReason(row.reason)}</div>
          </PanelSectionRow>
        ))}
        {!detailsOpen && restart && <PanelSectionRow>{restart}</PanelSectionRow>}
        <PanelSectionRow>
          <ButtonItem layout="below" disabled={!!current.operation} onClick={() => { void updateStatus(check); }}>
            Check for Updates
          </ButtonItem>
        </PanelSectionRow>
        <PanelSectionRow>
          <ButtonItem layout="below" disabled={!!current.operation || !current.can_apply_once}
            onClick={() => { void updateStatus(applyOnce); }}>
            Apply Updates Once
          </ButtonItem>
        </PanelSectionRow>
        <PanelSectionRow>
          <ToggleField label="Automatic updates" checked={current.automatic}
            disabled={!current.automatic && (!current.can_enable || current.operation === "apply")}
            onChange={(enabled) => { void updateStatus(() => configure(enabled)); }} />
        </PanelSectionRow>
        <PanelSectionRow>
          <ButtonItem layout="below" onClick={() => { setDetailsOpen(open => !open); }}>
            {detailsOpen ? "Hide Details" : "View Details"}
          </ButtonItem>
        </PanelSectionRow>
        {detailsOpen && <UpdateDetails current={current} latest={latest} askToRestart={askToRestart} />}
      </PanelSection>
    );
  }

  return {
    name: "ProtonPlus",
    titleView: <div className={staticClasses.Title}>ProtonPlus</div>,
    content: <Panel />,
    icon: <span aria-hidden="true">+</span>,
    onDismount() {
      stopped = true;
      restartPrompt?.Close();
      clearInterval(timer);
      lifetimeRegistration?.unregister();
      modeRegistration?.unregister();
      if (token) void closeObserver(token).catch(() => undefined);
    },
  };
});
