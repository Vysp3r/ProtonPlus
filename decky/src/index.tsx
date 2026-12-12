import { callable, definePlugin, toaster } from "@decky/api";
import {
  ButtonItem, ConfirmModal, Field, Navigation, PanelSection, PanelSectionRow, ToggleField, showModal, staticClasses,
} from "@decky/ui";
import { type ComponentProps, useState, useSyncExternalStore } from "react";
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
  available_updates: Slot[];
  operation: "capabilities" | "check" | "apply" | null;
  progress: { phase: "preparing" | "downloading" | "waiting_for_download" | "installing" | null;
    slot: string | null; percent: number | null } | null;
  waiting_for_idle: boolean;
  gaming_session: boolean | null;
  game_state: GameState;
  error: string | null;
  last_check: number | null;
  check: Report | null;
  apply: Report | null;
  last_apply: number | null;
  last_apply_report: Report | null;
  last_apply_error: string | null;
  restart_pending: boolean;
};

type Notice = { count: number; restart_pending: boolean | null; receipt_warning: boolean };

type ShortcutStatus = {
  status: "ready" | "missing" | "restart_required" | "unavailable";
  shortcut_app_id: number | null;
  reason: string | null;
  message?: string;
};
type ShortcutAction = "open" | "create" | "restart";
type ShortcutState = {
  action: ShortcutAction | null;
  result: ShortcutStatus | null;
  error: string | null;
  confirmInline: boolean;
};

const loadStatus = callable<[], Status>("get_status");
const check = callable<[], Status>("check_updates");
const applyOnce = callable<[], Status>("apply_updates_once");
const configure = callable<[enabled: boolean], Status>("set_automatic");
const openObserver = callable<[], string | null>("open_observer");
const closeObserver = callable<[token: string], void>("close_observer");
const observe = callable<[token: string, sequence: number, stamp: number, state: GameState | "inactive"], boolean>("observe");
const claimNotice = callable<[token: string], Notice | null>("claim_notice");
const getShortcutStatus = callable<[], ShortcutStatus>("get_shortcut_status");
const createShortcut = callable<[], ShortcutStatus>("create_shortcut");
const prepareSteamRestart = callable<[], string | null>("prepare_steam_restart");
const cancelSteamRestart = callable<[token: string], void>("cancel_steam_restart");

const initial: Status = {
  automatic: false, can_enable: false, can_apply_once: false, apply_once_reason: "operation_in_progress",
  available_updates: [],
  operation: "capabilities", gaming_session: null, game_state: "unknown",
  progress: null, waiting_for_idle: false,
  error: null, last_check: null, check: null, apply: null,
  last_apply: null, last_apply_report: null, last_apply_error: null, restart_pending: false,
};

type Unregister = { unregister: () => void };
type Steam = {
  Apps?: { RunGame?: (gameId: string, launchOptions: string, option: number, source: number) => void };
  User?: { StartRestart?: (force: boolean) => void };
  UI?: { GetUIMode?: () => Promise<number>; RegisterForUIModeChanged?: (handler: (mode: number) => void) => Unregister };
  GameSessions?: {
    RegisterForAppLifetimeNotifications?: (handler: (event: Parameters<GameActivity["lifetime"]>[0]) => void) => Unregister;
  };
};

const globals = globalThis as typeof globalThis & {
  SteamClient?: Steam;
  SteamUIStore?: { RunningApps?: unknown; IsAnyAppRunning?: () => boolean };
};

// Both Gamescope Gaming Mode and desktop Big Picture use EUIMode.GamePad.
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
  desktop_mode: "Open Steam Big Picture to apply updates.",
  session_unknown: "Waiting for an active Steam login session.",
  updater_unavailable: "Waiting for a compatible ProtonPlus installation.",
  manual_apply_unsupported: "Update ProtonPlus to install updates manually.",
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
  unsupported_platform: "Run ProtonPlus as the Steam user on Linux.",
  discovery_failed: "ProtonPlus could not discover the installed tools.",
};

function describeReason(reason?: string | null) {
  return reason ? reasons[reason] ?? "See the ProtonPlus updater log for details." : null;
}

function summary(status: Status, available: number) {
  if (status.operation === "capabilities") return "Looking for ProtonPlus…";
  if (status.operation === "check") return "Checking for updates…";
  if (status.operation === "apply") {
    const progress = status.progress;
    if (!progress?.phase) return "Applying available updates…";
    const phases = {
      preparing: "Preparing updates",
      downloading: "Downloading",
      waiting_for_download: "Waiting to resume download",
      installing: "Installing",
    };
    const slot = progress.slot ? ` · ${progress.slot}` : "";
    const percent = progress.phase === "downloading" && progress.percent != null ? ` · ${progress.percent}%` : "";
    return phases[progress.phase] + slot + percent;
  }
  if (status.error) return status.error;
  if (status.waiting_for_idle) return "Updates ready. Waiting for Steam to be idle.";
  const report = status.apply ?? status.check;
  if (report?.status === "partial") return "Some slots could not be processed.";
  if (report?.status === "failed") return describeReason(report.reason) ?? "Some slots could not be processed.";
  if (report?.status === "canceled") return "Update canceled.";
  if (status.apply?.status === "deferred") return "Updates deferred.";
  if (status.apply?.updated_count) return updatedLabel(status.apply.updated_count);
  if (!status.check) return "Ready to check for updates.";
  if (report?.status === "ok" && report.results.length === 0) {
    return "No managed Latest tools installed. Install a stable tool as Latest in ProtonPlus.";
  }
  if (report?.results.length && report.results.every(row => row.status === "up_to_date")) {
    return "Up to date.";
  }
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
  deferred: "Postponed",
  busy: "Busy",
  skipped: "Skipped",
  failed: "Failed",
};

function restartStatus(pending: boolean, report: Report | null) {
  if (pending) return "Restart Steam to load updated tools.";
  if (!report) return null;
  if (report.restart_pending === null || report.restart_warning ||
      report.results.some(row => row.restart_receipt_warning)) {
    return "ProtonPlus could not confirm the saved restart reminder.";
  }
  return null;
}

const shortcutReasons: Record<string, string> = {
  unsupported_platform: "Shortcut setup requires native Steam and ProtonPlus on Linux.",
  gaming_mode_required: "Open Steam in an active graphical login session to add ProtonPlus.",
  launcher_unavailable: "ProtonPlus could not find native Steam.",
  profile_unavailable: "Could not identify the Steam profile for the ProtonPlus shortcut.",
  shortcut_conflict: "A conflicting shortcut already exists. Check your non-Steam shortcuts before retrying.",
  configuration_busy: "Steam configuration is busy. Check the shortcut again shortly.",
  configuration_unavailable: "ProtonPlus could not read Steam's shortcut configuration.",
  configuration_write_failed: "ProtonPlus could not save the shortcut request.",
  shortcut_incompatible: "Update ProtonPlus to manage its Steam shortcut.",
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

function steamRestartLabel() {
  if (typeof globals.SteamClient?.User?.StartRestart === "function") return "Restart Steam";
  return typeof Navigation?.OpenPowerMenu === "function" ? "Open Steam Power Menu" : null;
}

function ShortcutControls({ shortcut, restartBlocked, showRestart, run, cancelAdd }: {
  shortcut: ShortcutState; restartBlocked: boolean; showRestart: boolean;
  run: (action: ShortcutAction) => Promise<void>; cancelAdd: () => void;
}) {
  const { action, result, error, confirmInline } = shortcut;
  const status = result?.status;
  const shortcutMessage = result?.message ?? (result?.reason ? shortcutReasons[result.reason] : null);
  const message = action === "create" ? "Adding ProtonPlus to Steam…"
    : action ? "Checking for the Steam shortcut…"
    : error ?? shortcutMessage ?? (status === "restart_required"
      ? "Shortcut queued. Restart Steam to finish adding ProtonPlus."
      : status === "unavailable" ? "ProtonPlus shortcut setup is unavailable."
      : confirmInline ? "Add ProtonPlus to your Steam library?" : null);
  const restartLabel = showRestart && result && restartIsQueued(result) ? steamRestartLabel() : null;
  return (
    <>
      {message && <PanelSectionRow><div role="status">{message}</div></PanelSectionRow>}
      <PanelSectionRow>
        <ButtonItem layout="below" disabled={action !== null || confirmInline} onClick={() => { void run("open"); }}>
          Open ProtonPlus
        </ButtonItem>
      </PanelSectionRow>
      {confirmInline && (
        <>
          <PanelSectionRow>
            <ButtonItem layout="below" onClick={() => { void run("create"); }}>Add Shortcut</ButtonItem>
          </PanelSectionRow>
          <PanelSectionRow>
            <ButtonItem layout="below" onClick={cancelAdd}>Cancel</ButtonItem>
          </PanelSectionRow>
        </>
      )}
      {restartLabel && (
        <PanelSectionRow>
          <ButtonItem layout="below" disabled={action !== null || restartBlocked}
            onClick={() => { void run("restart"); }}>
            {restartLabel}
          </ButtonItem>
        </PanelSectionRow>
      )}
    </>
  );
}

function UpdateDetails({ current, summaryText }: {
  current: Status; summaryText: string;
}) {
  const session = current.gaming_session === true ? "Gaming Mode"
    : current.gaming_session === false ? "Desktop session" : "Couldn’t confirm the Steam session";
  const gameState = {
    idle: "No games running",
    playing: "A game is running",
    unknown: "Couldn’t tell if a game is running",
  }[current.game_state];
  const blocker = current.apply_once_reason === "manual_apply_unsupported"
    ? describeReason(current.apply_once_reason) : null;
  const checkProblems = current.apply ? [] : (current.check?.results ?? [])
    .filter(row => row.reason && ["failed", "deferred", "busy", "skipped"].includes(row.status));
  const attempt = current.last_apply_report;
  const attemptDate = current.last_apply ? new Date(current.last_apply).toLocaleString(undefined, {
    dateStyle: "medium", timeStyle: "short",
  }) : "No update attempts yet";
  const attemptMessage = current.last_apply_error ?? describeReason(attempt?.reason) ??
    (attempt?.status === "canceled" ? "Update canceled." : null);
  return (
    <>
      <PanelSectionRow>
        <Field label={session} padding="standard" bottomSeparator="standard" focusable={false}
          description={(
            <>
              {current.gaming_session !== null && <div>{gameState}</div>}
              {blocker && <div>{blocker}</div>}
            </>
          )} />
      </PanelSectionRow>
      {checkProblems.map(row => (
        <PanelSectionRow key={`check:${row.tool_id}:${row.slot}`}>
          <Field label={row.slot} description={describeReason(row.reason)} padding="standard"
            bottomSeparator="standard" focusable={false} />
        </PanelSectionRow>
      ))}
      <PanelSectionRow>
        <Field label="Last update attempt" padding="standard" bottomSeparator="standard" focusable={false}
          description={(
            <>
              <div>{attemptDate}</div>
              {attemptMessage && attemptMessage !== summaryText && <div>{attemptMessage}</div>}
              {attempt && attempt.results.length === 0 && !attemptMessage && <div>No tools were updated.</div>}
            </>
          )} />
      </PanelSectionRow>
      {attempt?.results.map(row => (
        <PanelSectionRow key={`history:${row.tool_id}:${row.slot}`}>
          <Field label={row.slot} padding="standard" bottomSeparator="standard" focusable={false}
            description={(
              <>
                <div>{slotOutcomes[row.status] ?? row.status}</div>
                {row.status === "updated" && row.available_version && (
                  <div style={{ overflowWrap: "anywhere" }}>
                    {row.installed_version ? `${row.installed_version} → ` : ""}{row.available_version}
                  </div>
                )}
                {row.reason && <div>{describeReason(row.reason)}</div>}
                {row.restart_receipt_warning && <div>Restart reminder could not be saved.</div>}
              </>
            )} />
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
  let bigPictureActive = false;
  let noticePending = false;
  let statusRequest = 0;
  let statusRequestsInFlight = 0;
  let lifetimeRegistration: Unregister | undefined;
  let modeRegistration: Unregister | undefined;
  let shortcut: ShortcutState = { action: null, result: null, error: null, confirmInline: false };
  let shortcutPrompt: ReturnType<typeof showModal> | undefined;
  let updateRestart = { busy: false, error: null as string | null };

  function setShortcut(update: Partial<ShortcutState>) {
    if (stopped) return;
    shortcut = { ...shortcut, ...update };
    listeners.forEach(listener => listener());
  }

  function showPrompt(props: ComponentProps<typeof ConfirmModal>) {
    // Steam can remount Quick Access while a modal is open.
    if (shortcutPrompt) return true;
    if (!ConfirmModal) return false;
    try {
      const clear = () => { if (shortcutPrompt === modal) shortcutPrompt = undefined; };
      const close = () => {
        clear();
        modal.Close();
      };
      const modal = showModal(
        <ConfirmModal {...props} onCancel={close} onOK={() => {
          close();
          props.onOK?.();
        }} />,
        undefined,
        { bNeverPopOut: true, fnOnClose: clear },
      );
      shortcutPrompt = modal;
      return true;
    } catch {
      return false;
    }
  }

  async function restartSteam(requirePendingUpdate = false): Promise<string | null> {
    const current = await loadStatus();
    if (stopped || (requirePendingUpdate && !current.restart_pending)) return null;
    if (current.operation === "apply") {
      return "Wait until ProtonPlus finishes applying updates before restarting Steam.";
    }
    const gamepad = await inGamepadMode();
    const waitForIdle = "Close any running games and wait for Steam to report idle before restarting.";
    if (stopped || current.game_state !== "idle" || readGameActivity(gamepad === true) !== "idle") return waitForIdle;
    const restartToken = await prepareSteamRestart();
    if (!restartToken) return "Could not prepare Steam to restart. Check update progress and try again.";
    if (stopped || readGameActivity(gamepad === true) !== "idle") {
      await cancelSteamRestart(restartToken).catch(() => undefined);
      return waitForIdle;
    }
    const user = globals.SteamClient?.User;
    if (typeof user?.StartRestart === "function") {
      try {
        user.StartRestart(false);
        return null;
      } catch {
        // Steam's power menu offers the manual restart if the direct call fails.
      }
    }
    try {
      Navigation.OpenPowerMenu();
      return null;
    } catch {
      await cancelSteamRestart(restartToken).catch(() => undefined);
      return "Open Steam’s power menu from the Steam button and choose Restart Steam.";
    }
  }

  async function restartForUpdates() {
    if (stopped || updateRestart.busy || shortcut.action === "restart") return;
    updateRestart = { busy: true, error: null };
    listeners.forEach(listener => listener());
    let error: string | null;
    try {
      if (shortcut.result && restartIsQueued(shortcut.result)) await getShortcutStatus();
      error = await restartSteam(true);
    } catch {
      error = "Could not recheck the ProtonPlus restart reminder. Try again.";
    }
    if (stopped) return;
    updateRestart = { busy: false, error };
    listeners.forEach(listener => listener());
  }

  async function runShortcut(action: ShortcutAction) {
    if (stopped || shortcut.action || (action === "restart" && updateRestart.busy)) return;
    setShortcut({ action, error: null, confirmInline: false });
    try {
      const next = await (action === "create" ? createShortcut() : getShortcutStatus());
      if (stopped) return;
      setShortcut({ result: next });
      if (next.status === "ready" && action !== "restart") {
        setShortcut({ error: launchShortcut(next.shortcut_app_id) });
      } else if (next.status === "missing" && action === "open") {
        const shown = showPrompt({
          strTitle: "Add ProtonPlus to your Steam library?",
          strDescription: "Steam uses a shortcut to open ProtonPlus in Gaming Mode.",
          strOKButtonText: "Add Shortcut",
          strCancelButtonText: "Cancel",
          onOK: () => { void runShortcut("create"); },
        });
        if (!shown) setShortcut({ confirmInline: true });
      } else if (restartIsQueued(next)) {
        const restartLabel = steamRestartLabel();
        if (action === "restart") {
          setShortcut({ error: await restartSteam() });
        } else if (restartLabel) {
          showPrompt({
            strTitle: "Restart Steam to finish adding ProtonPlus?",
            strDescription: "The shortcut is queued. Close any running games before restarting Steam.",
            strOKButtonText: restartLabel,
            strCancelButtonText: "Later",
            onOK: () => { void runShortcut("restart"); },
          });
        }
      }
    } catch {
      setShortcut({ error: "Could not reach ProtonPlus to manage the Steam shortcut. Try again." });
    } finally {
      setShortcut({ action: null });
    }
  }

  function setStatus(next: Status) {
    if (stopped) return;
    status = next;
    listeners.forEach(listener => listener());
  }

  async function updateStatus(action: () => Promise<Status>) {
    const request = ++statusRequest;
    statusRequestsInFlight++;
    try {
      const next = await action();
      if (request === statusRequest) setStatus(next);
    } catch {
      if (request === statusRequest) {
        setStatus({ ...status, operation: null, error: "Decky lost its connection to the ProtonPlus backend." });
      }
    } finally {
      statusRequestsInFlight--;
    }
  }

  function pollStatus() {
    if (statusRequestsInFlight === 0) void updateStatus(() => withTimeout(loadStatus(), 6000));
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
    } catch {
      // The saved batch still appears in the panel if the notification fails.
    } finally {
      noticePending = false;
    }
  }

  async function publish(state: GameState | "inactive") {
    const observer = token;
    if (stopped || !observer) return;
    const sent = ++sequence;
    try {
      const accepted = await observe(observer, sent, Date.now(), state);
      if (stopped || sent !== sequence) return;
      if (!accepted) {
        token = null;
      } else if (state === "idle" || state === "playing") {
        await deliverNotice(observer);
      }
    } catch {
      if (sent === sequence) token = null;
    }
  }

  function readGameActivity(live: boolean) {
    const registered = !!lifetimeRegistration;
    const now = Date.now();
    if (!live) return activity.sample(now, false, registered, undefined, undefined);
    const store = globals.SteamUIStore;
    let anyRunning: unknown;
    let apps: unknown;
    try { anyRunning = store?.IsAnyAppRunning?.(); } catch {
      // RunningApps can still provide positive evidence.
    }
    try { apps = store?.RunningApps; } catch {
      // IsAnyAppRunning can still provide positive evidence.
    }
    return activity.sample(now, true, registered, anyRunning, apps);
  }

  async function inGamepadMode() {
    try {
      const request = globals.SteamClient?.UI?.GetUIMode?.();
      const mode = request && await withTimeout(request, 1500);
      return typeof mode === "number" ? mode === GAMEPAD_MODE : undefined;
    } catch {
      return undefined;
    }
  }

  async function sample() {
    if (sampling || stopped) return;
    sampling = true;
    try {
      connectSteamEvents();
      if (!token) {
        const opened = await openObserver();
        if (stopped) {
          if (opened) await closeObserver(opened);
          return;
        }
        token = opened;
      }
      const before = sequence;
      const gamepad = await inGamepadMode();
      if (before === sequence) {
        if (gamepad !== undefined) bigPictureActive = gamepad;
        const state = readGameActivity(gamepad === true);
        await publish(bigPictureActive ? state : "inactive");
      }
    } catch {
      token = null;
    } finally {
      sampling = false;
    }
  }

  function connectSteamEvents() {
    try {
      lifetimeRegistration ??= globals.SteamClient?.GameSessions?.RegisterForAppLifetimeNotifications?.(event => {
        const state = activity.lifetime(event);
        if (bigPictureActive) void publish(state);
      });
    } catch {
      // Retry when the Steam UI has finished starting.
    }
    try {
      modeRegistration ??= globals.SteamClient?.UI?.RegisterForUIModeChanged?.(mode => {
        bigPictureActive = mode === GAMEPAD_MODE;
        readGameActivity(false);
        void publish(bigPictureActive ? "unknown" : "inactive");
      });
    } catch {
      // UI mode polling still runs while the event API is unavailable.
    }
  }

  const timer = setInterval(() => {
    void sample();
    pollStatus();
  }, 2000);
  void sample();
  pollStatus();

  function Panel() {
    const current = useSyncExternalStore(subscribe, () => status);
    const currentShortcut = useSyncExternalStore(subscribe, () => shortcut);
    const currentUpdateRestart = useSyncExternalStore(subscribe, () => updateRestart);
    const [detailsOpen, setDetailsOpen] = useState(false);
    const latest = current.apply ?? current.check;
    const available = current.available_updates;
    const restart = restartStatus(current.restart_pending, latest);
    const restartLabel = current.restart_pending ? steamRestartLabel() : null;
    const summaryText = summary(current, available.length);
    return (
      <PanelSection>
        <PanelSectionRow>
          <div role="status">
            <div>{summaryText}</div>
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
        {restart && <PanelSectionRow>{restart}</PanelSectionRow>}
        {restartLabel && (
          <PanelSectionRow>
            <ButtonItem layout="below"
              disabled={current.operation === "apply" || current.game_state === "playing" ||
                currentUpdateRestart.busy || currentShortcut.action === "restart"}
              onClick={() => {
                const shown = showPrompt({
                  strTitle: "Restart Steam to load updated tools?",
                  strOKButtonText: restartLabel,
                  strCancelButtonText: "Later",
                  onOK: () => { void restartForUpdates(); },
                });
                if (!shown) void restartForUpdates();
              }}>
              {restartLabel}
            </ButtonItem>
          </PanelSectionRow>
        )}
        {restartLabel && currentUpdateRestart.error && (
          <PanelSectionRow><div role="status">{currentUpdateRestart.error}</div></PanelSectionRow>
        )}
        <PanelSectionRow>
          <ButtonItem layout="below" disabled={!!current.operation} onClick={() => { void updateStatus(check); }}>
            Check for Updates
          </ButtonItem>
        </PanelSectionRow>
        <PanelSectionRow>
          <ButtonItem layout="below" disabled={!!current.operation || !current.can_apply_once}
            onClick={() => { void updateStatus(applyOnce); }}>
            Apply Updates
          </ButtonItem>
        </PanelSectionRow>
        <PanelSectionRow>
          <ToggleField label="Automatic updates" checked={current.automatic}
            disabled={!current.automatic && (!current.can_enable || current.operation === "apply")}
            onChange={(enabled) => { void updateStatus(() => configure(enabled)); }} />
        </PanelSectionRow>
        <ShortcutControls shortcut={currentShortcut}
          restartBlocked={current.game_state === "playing" || current.operation === "apply"}
          showRestart={!restartLabel} run={runShortcut} cancelAdd={() => setShortcut({ confirmInline: false })} />
        <PanelSectionRow>
          <ButtonItem layout="below" onClick={() => { setDetailsOpen(open => !open); }}>
            {detailsOpen ? "Hide Details" : "View Details"}
          </ButtonItem>
        </PanelSectionRow>
        {detailsOpen && <UpdateDetails current={current} summaryText={summaryText} />}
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
      clearInterval(timer);
      if (token) void closeObserver(token).catch(() => undefined);
      for (const registration of [lifetimeRegistration, modeRegistration]) {
        try { registration?.unregister(); } catch { /* Steam may have disconnected. */ }
      }
      shortcutPrompt?.Close();
    },
  };
});
