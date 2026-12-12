# Decky companion

The optional **ProtonPlus** companion checks for updates to compatibility tools
in SteamOS Gaming Mode. Open its Quick Access panel to see the last check,
available updates and any deferral or failure reason. **Check for Updates**
refreshes release information. **Apply Updates Once** installs available
updates after a check and leaves the automatic setting as it was. It becomes
available when Steam confirms Gaming Mode is idle. If the operation is
deferred, retry it once idle. **View Details** shows the active session,
game-state blockers, the last attempt's per-slot results and version changes,
and the latest Steam restart status. **Automatic updates** starts background checks
and installs available updates when Gaming Mode is idle. The setting starts
off, and background work continues when the panel is closed.

The first supported setup is a Steam Deck running SteamOS Gaming Mode, Decky
Loader 3.3.1 or later with Decky API v1, and the ProtonPlus 0.6.11 or later
Flatpak (`com.vysp3r.ProtonPlus`) managing native Steam (`steam-system`).
Install the Flatpak in Desktop Mode and use the same Steam user to install
both components. The plugin uses the Flatpak instance's existing settings,
cache and restart state. [Plugin build, package and pre-Store installation](../../decky/README.md)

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
If the result says a Steam restart is pending, restart Steam from Gaming Mode
when convenient. Steam restart remains a user action.

## Open ProtonPlus in Gaming Mode

Open **View Details** in the companion. **Open ProtonPlus** launches the
recognized Steam shortcut. If the active Steam profile has no ProtonPlus
shortcut, select **Add ProtonPlus to Steam**. ProtonPlus queues the request
with its Steam configuration service while Steam is running. The plugin
prompts to open the power menu or restart later. Use **Open Steam Power
Menu** and choose **Restart Steam** when ready. Decky keeps a
short-lived watcher running so the configuration service can apply the
queued change once it confirms Steam has stopped. If Steam returns before
the watcher has a confirmed stopped window, reopen Details and follow its
restart prompt again.

Shortcut requests go through the separate versioned
`companion-shortcut {status|create|watch} --json` commands. The update
commands do not manage the Steam shortcut. The plugin launches the
shortcut through Steam using the identified non-Steam app ID. Replies use
schema version 1 and report the action, launcher (`steam-system`), status
(`missing`, `restart_required`, `ready`, or `unavailable`), a nullable
machine-readable reason and a shortcut app ID only when ready.

## Scheduling and handoff

Enabling automation gives Decky ownership of native Steam automatic updates in
Gaming Mode. The ProtonPlus user timer checks the ownership marker even when
it runs independently of Decky. It leaves native Steam to Decky during
Gaming Mode and when the active SteamOS session cannot be determined. The
timer can still update other targets and resumes native Steam scheduling when
it observes Desktop Mode. The installed user service's `update all` command
uses this handoff.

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

## JSON CLI version 1

Run these commands as the Steam user. The first two are suitable for
diagnosing an installation or previewing its eligible updates.

```sh
flatpak run com.vysp3r.ProtonPlus companion-updates capabilities --json
flatpak run com.vysp3r.ProtonPlus companion-updates check --json
flatpak run com.vysp3r.ProtonPlus companion-updates apply --json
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
  automation or a one-time Decky apply. The panel requires a preceding
  check with an available update or recovery, and the CLI independently
  revalidates the slot and the game state during the transaction.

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
   With automatic updates off, check for an eligible update and use **Apply
   Updates Once**. Verify the setting stays off, the systemd timer retains
   its scheduling role, and **View Details** shows both versions and the
   restart status.
   With a disposable Steam profile that has no ProtonPlus shortcut, add it
   from **View Details** and restart through the Steam power menu. Verify the
   shortcut appears exactly once and **Open ProtonPlus** starts the matching
   Flatpak. Repeat with a conflicting same-name shortcut to check that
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
