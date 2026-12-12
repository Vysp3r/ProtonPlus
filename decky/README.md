# ProtonPlus for Decky

The optional Decky companion checks for ProtonPlus compatibility tool updates
in Gaming Mode and desktop Steam Big Picture on Linux. **Check for Updates** refreshes release information.
**Apply Updates** installs available updates when Steam reports idle
and leaves the automatic setting as it was. The panel shows update progress
and offers **Restart Steam** when a batch leaves a restart pending. Open
**View Details** for game state and per-tool results.
**Automatic updates** is off by default. Enabling it checks approximately
once an hour and applies updates to managed stable Latest slots when Steam
reports idle. The panel can stay closed. A batch that installs updates posts
one Steam notification and uses the ProtonPlus restart receipt for its
restart hint.

Select **Open ProtonPlus** in the main panel. If the active Steam profile
needs a shortcut, confirm **Add Shortcut**. If Steam is running, Decky watches
for it to stop and ProtonPlus applies the queued change once Steam has stopped.
Choose **Restart Steam** once Steam is idle. On clients where the direct
restart action is unavailable, Decky opens Steam's power menu.
For a desktop Big Picture restart, Decky reopens Big Picture once the new
Steam client starts in the same login session.

## Requirements

- Native Steam on Linux, in Gaming Mode or desktop Big Picture. SteamOS and
  Bazzite use the same companion interface.
- A recent native ProtonPlus package providing `protonplus` on the Steam
  user's `PATH`, or the ProtonPlus Flatpak (`com.vysp3r.ProtonPlus`). If both
  are installed, Decky uses the Flatpak so its settings and receipts stay in use.
- Decky Loader v3.3.1 stable with plugin API v1. This is the target Decky
  baseline for the first release. [Decky Loader v3.3.1](https://github.com/SteamDeckHomebrew/decky-loader/releases/tag/v3.3.1)

## Build and package

Use Node.js 22.6 or later, npm, and Python 3.11 or later. The plugin builds
independently of ProtonPlus's Meson build.

```sh
cd decky
npm ci
npm test
npm run package
```

Packaging builds and tests the frontend bundle before replacing
`dist/ProtonPlus-Decky-v0.6.11.zip`. The bundle uses
Decky Loader's `@decky/api` and `@decky/ui` packages. The backend uses Python's
standard library and launches the selected ProtonPlus package as the Steam user.

## Install a test build

1. In Desktop Mode, install or update ProtonPlus through your distribution's
   package manager or install the Flatpak in Discover. For pre-release testing,
   install the matching local build. Launch it once to confirm native Steam
   shows up.
2. Install Decky Loader and open Gaming Mode or Steam Big Picture.
   [Decky Loader installation](https://github.com/SteamDeckHomebrew/decky-loader#-installation)
3. Copy the built ZIP to the Steam Deck as a ZIP file. In Decky settings
   enable **Developer Mode**, then use the Developer page's **Install Plugin
   from ZIP File** to select the file and confirm. The same page can also
   install from a URL that serves the ZIP.
4. Open **ProtonPlus** in the Decky Quick Access panel and run **Check for
   Updates**. Use a disposable Steam test profile and a ProtonPlus-managed
   stable Latest slot for auto-apply testing. Follow the on-device checklist in
   the [integration guide](../docs/integrations/decky.md#steam-deck-release-checks)
   before distributing automatic updates.

## Scheduling behavior

Decky supplies the Steam user's identity. The backend verifies its real and
effective UID and the Steam user's home before writing state or launching
ProtonPlus. It looks up the Steam user's runtime directory through logind, with
`/run/user/<uid>` as a fallback, and uses the user's verified session bus to
read the systemd user manager environment. ProtonPlus starts with fixed
arguments and uses its normal config, cache and state directories. Updater
diagnostics are in `protonplus-updater.log` in Decky's plugin logs.

App lifetime notifications track Steam launches and exits, including
overlapping games and non-Steam shortcuts. The frontend checks live Steam UI
mode and running-app state every two seconds. It requires 15 seconds of
continuous idle evidence after warm-up, a source interruption, or a game
exit. ProtonPlus independently confirms the active graphical logind session
and rejects observations six seconds old or older. The scheduler still checks
for updates while Steam reports a game running. If Steam's event API is still
starting when Decky loads the plugin, the plugin retries the subscription
during its regular observation poll.

Automatic scheduling ownership for native Steam is stored in
`~/.protonplus-decky/automatic-v1`. Disable **Automatic updates** or uninstall
the plugin through Decky to release it. Decky may call the uninstall hook
when replacing an installed plugin with another ZIP, so check the setting
after an upgrade. If the plugin files were removed manually without its
uninstall hook, remove the ownership marker as the Steam user to release
scheduling. In a desktop login, the ProtonPlus timer resumes when fresh Big
Picture observations stop.

A one-time apply with automatic updates off publishes game-state observations
only for that operation. It leaves timer scheduling alone and uses the same
tool locks and transaction guards as automatic application. If a game starts
and ProtonPlus defers a one-time apply, retry it once Steam is idle. Decky keeps
pending updates across transient failures and reloads. Automatic retries wait
30 seconds after a temporary launch failure or a deferral with unchanged game
state. A fresh transition to idle can release a game-state deferral sooner.

An updater already running can finish or roll back through a normal plugin
reload. Its observation is invalidated immediately and a detached worker
retains the batch result for the next panel or notification. Stopping Decky
Loader's entire systemd service can terminate its child processes, in which
case ProtonPlus's transaction journal handles interruption recovery. Decky uses
newer restart confirmations from the same ProtonPlus package when delivering a
queued notification. A notification is claimed once, so a Steam UI disconnect
after the claim can leave only the saved batch status.

See the [integration guide](../docs/integrations/decky.md) for the JSON
contract, scheduling handoff, and device checks.
