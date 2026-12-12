# Decky companion

The optional **ProtonPlus** companion checks for updates to compatibility tools
in Gaming Mode and desktop Steam Big Picture on Linux. Open its Quick Access
panel to see the last check, available updates, and any deferral or failure
reason. **Check for Updates** refreshes release information. **Apply Updates** installs available
updates and leaves the automatic setting as it was. It becomes available when
Steam confirms Big Picture is idle and a check or earlier Apply found pending
work. If the operation is deferred, retry it once idle. **View Details** shows
the active session, game state, and per-slot outcomes and version changes.
The main panel shows when an update is downloading, installing, or waiting for Steam to be idle.
It shows a download percentage when the transfer total is known.
**Automatic updates** starts background checks and installs available updates
when Steam is idle in Gaming Mode or desktop Big Picture. The setting starts
off, and background work continues when the panel is closed.

The companion uses Decky Loader 3.3.1 or later with Decky API v1 and manages
native Steam (`steam-system`). Install either the native ProtonPlus package
or the ProtonPlus Flatpak (`com.vysp3r.ProtonPlus`) as the Steam user. If both
are installed, the Flatpak takes precedence. The plugin uses the selected
installation's settings, cache and restart state. [Plugin build, package and pre-Store installation](../../decky/README.md)

Use ProtonPlus to install a tool as **Latest** before expecting the companion
to update it. The updater recognizes ProtonPlus-owned stable Latest slots
with matching provider identity, including unambiguous legacy receipts.
Pinned versions, previews, tools installed outside ProtonPlus, Valve-managed
Proton and other launcher targets are outside the companion's scope. The
updater keeps the installed variant and Steam compatibility-tool key.

The companion can check for releases while games run. It waits to apply
updates when a game is launching or running, when Steam's game-state
observation is missing or stale, or when ProtonPlus detects a compatibility
process using the destination. A successful batch posts one notification.
If the result says a Steam restart is pending, choose **Restart Steam** in the
panel once Steam is idle. From a desktop login, Decky reopens Big Picture
after it observes the replacement Steam client in the same session. Decky retries
temporary session lookup failures within the restart timeout. The panel refreshes
a pending reminder independently of release checks. If a newer result from the
same ProtonPlus package confirms the restart cleared, a queued notification
uses that confirmation. Steam restart remains a user action.

## Open ProtonPlus from Steam

Select **Open ProtonPlus** in the main panel. If the active Steam
profile needs a shortcut, confirm **Add Shortcut**. ProtonPlus queues the request
with its Steam configuration service while Steam is running. Choose
**Restart Steam** once Steam is idle, or choose **Later**. If the
direct restart action is unavailable or fails, Decky falls back to the Steam
power menu. Decky keeps a short-lived watcher running so the configuration
service can apply the queued change once it confirms Steam has stopped.
If Steam returns before the watcher confirms shutdown, open the ProtonPlus
panel and follow the restart prompt again.

Steam opens the ProtonPlus window maximized in desktop Big Picture and
fullscreen in a Gamescope session. A new window opened directly from the
desktop uses the saved size and state.

Shortcut requests go through the separate versioned
`companion-shortcut {status|create|watch} --json` commands. The update
commands do not manage the Steam shortcut. The plugin launches the
shortcut through Steam using the identified non-Steam app ID. Replies use
schema version 1 and report the action, launcher (`steam-system`), status
(`missing`, `restart_required`, `ready`, or `unavailable`), a nullable
machine-readable reason and a shortcut app ID only when ready.

## Scheduling and handoff

Enabling automation gives Decky ownership of native Steam automatic updates
while it observes Big Picture. The ProtonPlus user timer checks the ownership
marker even when it runs independently of Decky. It leaves native Steam to
Decky during a Gamescope login, when it cannot determine the active login,
or while Decky publishes fresh Big Picture observations from a desktop login,
including observations whose game state is unknown. Leaving Big Picture clears
that observation. A desktop observation expires after six seconds without a
refresh.
The timer can still update other targets. The installed user service's
`update all` command uses this handoff.

The ownership marker persists across plugin reloads. A fresh game-state
observation must match the current host login session. During a restart,
disconnect or suspend, expired observations defer work. Disabling automatic
updates or uninstalling the companion through Decky releases ownership.
If Decky itself is removed without running the plugin's uninstall hook, remove
the leftover `~/.protonplus-decky/automatic-v1` marker as the Steam user to
return scheduling to ProtonPlus.

One-time application with automation off provides an observation for that
operation and leaves the scheduling owner unchanged. The regular
cross-process locks protect tool destinations if the systemd timer overlaps.

Decky saves pending work from each check and Apply in operation order. An
incomplete retry keeps the last known results, including updates first found
and deferred during Apply. Completed or incompatible slots leave the update
list. Failed batches and skipped-slot reasons still appear in **View Details**.
Automatic retries wait 30 seconds after a temporary launch failure or when a
game-state deferral repeats under the same idle observation. A fresh transition
to idle can release a game-state deferral sooner.

## JSON CLI version 1

Run these commands as the Steam user. The first two are suitable for
diagnosing an installation or previewing its eligible updates.
For a native install, replace `flatpak run com.vysp3r.ProtonPlus` with `protonplus`.

```sh
flatpak run com.vysp3r.ProtonPlus companion-updates capabilities --json
flatpak run com.vysp3r.ProtonPlus companion-updates check --json
flatpak run com.vysp3r.ProtonPlus companion-updates apply --json
flatpak run com.vysp3r.ProtonPlus companion-updates restart-status --json
```

Each valid invocation writes one JSON object to stdout. Human-readable
diagnostics go to stderr. Read the JSON even when the process returns a
nonzero status because a batch can contain successful and failed slots.
Interpret enum strings by their exact spelling and allow additional object
members when consuming version 1. Each response includes `schema_version`
(1), `app_version`, `launcher_id` (`steam-system`), `action` and `supported`.

- `capabilities` returns exit status 0 and also reports `automatic_apply`
  and `manual_apply` booleans. These capabilities describe platform support.
  Use `check` to discover whether native Steam and managed slots are available.
- `check` inspects managed slots and looks up eligible stable releases. The
  results include available updates and interrupted replacements that need
  recovery.
- `apply` performs a fresh check and updates eligible slots. It requires a
  fresh idle observation from the same login session, authorized by Decky
  automation or a one-time Decky apply. The panel offers Apply after a check
  finds an available update or recovery, or when an earlier Apply leaves work
  to retry. The CLI independently revalidates the slot and the game state
  during the transaction.
  With `--progress` after `--json`, it also writes progress events to stderr
  on lines prefixed by `protonplus-progress-v1 `. Each event reports
  `phase` (`preparing`, `downloading`, `waiting_for_download`, or
  `installing`), a nullable `slot`, and a nullable download `percent`.
  The final JSON on stdout is identical in shape. The `apply_progress`
  capability advertises support for this option.
- `restart-status` reads the native Steam restart status using the existing
  receipts and current Steam process generation. It returns an empty
  `results` array and performs no release lookups or tool operations.

Batch responses also include `status`, `reason`, a `results` array,
`updated_count`, `restart_pending` and `restart_warning`. A boolean
`restart_pending` reflects recorded state for native Steam and excludes tool
receipts satisfied by a confirmed newer Steam process generation. A `null` value
means the status could not be determined. An unreadable restart state has
`restart_warning` set to `restart_state_unreadable`. Per-slot receipt
warnings can accompany successful installations.

| Batch status | Meaning |
| --- | --- |
| `ok` | The request completed without deferred or failed slots. An empty update set is valid. |
| `partial` | The batch contains successful results alongside at least one deferred, busy or failed slot. |
| `deferred` | The batch had deferred or busy slots and no successful or failed results. |
| `failed` | A request-level failure or failed slots prevented a successful batch. |
| `canceled` | Cancellation was requested. Earlier slot outcomes remain in the response. |

Exit status 0 covers successful and deferred batches, including partial
batches where the remaining slots are deferred or busy. Exit status 1
indicates a request error or at least one failed slot. Exit status 130
indicates cancellation. Request-level `reason` values are
`unsupported_platform`, `launcher_unavailable` and `discovery_failed`.

| Result member | Meaning |
| --- | --- |
| `tool_id`, `slot` | ProtonPlus tool identity and the installed directory basename. Use them with `launcher_id` to correlate results. |
| `installed_version`, `available_version` | Installed and candidate release versions when known. |
| `release_id` | Upstream candidate release identifier when known. |
| `variant_id` | Installed or selected stable build variant identifier. |
| `status`, `reason` | Slot outcome and its more specific machine-readable reason. |
| `recovery_pending` | An interrupted replacement still needs recovery. |
| `restart_receipt_warning` | A warning about Steam restart receipt persistence, when applicable. |

| Slot status | Meaning |
| --- | --- |
| `available` | A compatible newer stable release is available. |
| `updated` | The replacement completed successfully. |
| `up_to_date` | An eligible slot already matches the current stable release. |
| `deferred` | A game or compatibility process was active, or the game or process state could not be confirmed. |
| `busy` | Another operation has the destination reserved. |
| `skipped` | The slot no longer meets an update requirement or was canceled. |
| `failed` | Discovery or replacement failed for this slot. |

Deferral reasons include `game_running`, `game_state_unknown`,
`compatibility_process_active` and `process_state_unknown`. A busy slot
has reason `operation_in_progress`. A skipped slot can report
`incompatible_variant`, `slot_changed`, `symlinked_slot`,
`ownership_unverified` or `canceled`. Failures can report
`release_lookup_timeout`, `rate_limited`, `filesystem_error`,
`download_failed`, `extraction_failed`, `invalid_data` or `update_failed`.
Nullable values such as absent versions or warnings use JSON `null`.

Cancel an interactive CLI apply with Ctrl+C so the transaction can
cooperatively stop before mutation or finish or roll back after it starts.

## Steam Deck release checks

Perform these checks on a Steam Deck with a disposable Steam test profile,
test games and a ProtonPlus-managed Latest slot prepared with an older stable
release. Record the SteamOS build, Steam client version, Decky Loader version,
and Flatpak revision. Automated fixtures cover policy and transaction
behavior. The device checks establish how the packaged plugin and current
Steam client behave together.

1. Install the candidate Flatpak through the local manifest or a test bundle,
   then install the plugin ZIP through Decky's developer installation flow.
   Verify the plugin invokes the candidate Flatpak as the Steam user, uses
   its normal settings and state, and shows actionable status for an absent
   or old Flatpak. Inspect file ownership in the compatibility tool directory
   and Flatpak's ProtonPlus state before and after an update.
   With automatic updates off, check for an eligible update and select
   **Apply Updates**. Verify the setting stays off, the systemd timer retains
   its scheduling role, and **View Details** shows both versions and the
   restart status.
   With a disposable Steam profile that has no ProtonPlus shortcut, add it
   through **Open ProtonPlus → Add Shortcut**. While a game
   is running, confirm the direct restart waits. Close the game and choose
   **Restart Steam**. Verify the shortcut appears exactly once and
   **Open ProtonPlus** starts the matching Flatpak. Repeat with a conflicting
   same-name shortcut to check that
   Decky reports a conflict and leaves the existing entry alone.
2. In Gaming Mode, exercise a native Steam game, a Steam game using Proton
   and a non-Steam shortcut. Confirm availability checks work while each is
   running and automatic application waits. Run two apps concurrently and
   verify closing one does not release the deferral. Check application resumes
   after the last game exits with the panel closed.
3. Start a game during an update download or staging and verify that the
   installed tool and its manifest key remain intact. Close the game and
   check that the deferred batch retries. Exercise the same flow across
   suspend/resume, plugin reload and loss of live game observations.
4. Trigger the existing ProtonPlus user timer while Decky owns native Steam
   scheduling and a game is running or Decky is disconnected. Verify the
   timer leaves native Steam alone and other targets still run. Repeat across
   Gaming Mode → Desktop Mode → Gaming Mode, plugin reload, automation
   disable and plugin uninstall. Confirm which scheduler applies updates for
   native Steam in each case.
5. Complete one automatic update with the panel closed. Confirm the installed
   variant and manifest key, one Gaming Mode notification, and the restart
   status shown in the companion. Launch a test game assigned to the slot and
   verify the Proton build actually loaded through a Proton log or process
   evidence. If Steam still uses the earlier build, restart Steam manually
   when safe, verify the receipt status, and launch the same game again to
   confirm the updated build.
6. In a desktop login, start a game from Steam before entering Big Picture.
   Check for updates while it runs and verify that **Apply Updates** waits.
   With automation enabled, run the ProtonPlus user timer during Big Picture
   startup and while the game is active. It should leave native Steam to Decky
   in both cases. Close the game and verify idle detection resumes. Exit Big
   Picture and verify the timer resumes native Steam scheduling. Re-enter Big
   Picture and verify that Decky waits for fresh idle evidence.
   From desktop Big Picture, restart Steam through the panel and verify that
   Decky reopens Big Picture in the same login session.
