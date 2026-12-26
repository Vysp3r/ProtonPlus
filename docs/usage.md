# Use ProtonPlus

On first launch, choose **Get Started** to dismiss the welcome dialog or
**Learn More** to open the Help guide. Reopen Help from the app menu or with
`F1`.

## Manage tools

1. Select your launcher, then open **Tools**.
2. In **Browse**, scroll through the launcher's category sections. Expand a tool
   to see its releases and choose a build where available. Select **Preview**
   next to **Stable** to browse prereleases and nightlies for supported tools.
3. Switch to **Installed** to see each installed version in its category. Use
   the inline **Update** button when a newer build is available. The row's
   actions offer removal, upstream links, and game migration where supported.
4. Select **Update Tools** to update eligible builds across all categories for
   the selected launcher. In **Browse**, an installed **Latest** build also
   shows **Update** when a newer release is available.

**Latest** follows stable releases. Preview builds install as separate
versions that you can keep alongside a stable build. See which tools offer
both channels in the [compatibility guide](compatibility.md#compatibility-tools).

The header shows download and update progress. You can cancel downloads there.
ProtonPlus sends a desktop notification when an operation finishes while the
application is inactive.

### Choose storage for compatibility tools

Use **Choose…** in **Preferences → Storage** to select a folder for new
tool collections. **Use default** returns a custom selection to
`$XDG_DATA_HOME/ProtonPlus/tools`. To relocate an existing collection, choose
**Move installed tools…** and review the destination and available space.
Select collections to see the estimated space needed and any savings from
sharing matching builds. Expand a collection with the arrow beside its build
count to see its source and destination paths. If a selected
collection contains unmanaged files, confirm that they should move with the
rest of the collection. During a move, byte counts show how much of each
collection has been copied or checked. The results show each collection's
outcome and let you retry failed moves. Choose **Cancel** to stop the batch.
Before the launcher path switches, ProtonPlus discards the copy and keeps
the original. Once switching starts, that collection finishes. Earlier moves
stay in place and later collections stay where they were.

![Move installed tools dialog showing collection paths, unmanaged items, and estimated space savings](screenshots/tool-storage-move.png)

Launchers can update a shared tool independently. Two versions use separate
storage until the launchers use the same build again. Each launcher keeps
its own settings and Steam keeps its compatibility key. Enabling default
prefix migration keeps a separate copy of the old default prefix for each
launcher. The rest of a compatible shared Proton runtime stays shared.

Proton runs in a container that may see a tool folder without seeing its
shared files. For sharing, choose a folder in your home or a drive mounted
under `/run/media`, `/media` or `/mnt`. In other locations such as custom
folders directly under `/var`, ProtonPlus installs private copies and
blocks moves that would leave shared Proton files inaccessible.

When a drive is disconnected, **Installed** reports **Storage unavailable**.
Reconnect the drive to use the existing collection again. If the drive is
unavailable, select the default folder and review the affected collections
under **Move installed tools…**. After confirmation, ProtonPlus can recover
its collection links and offer the recorded builds for reinstall. A launcher
running in Flatpak may require access to the new folder. When prompted during
a move or a first install from Tools, choose **Grant Access and Retry** to
give the launcher read-only access to the folder and continue.

## Manage Steam games

Open **Games** and choose a Steam profile. Select a game's name to open its
editor. Choose a **Version** under **Compatibility tool**. Under **Launch
options**, select **Add launch option** to search or browse for a setting.
Configure it in the editor, then open **Command preview** to review the
command. Select **Apply Changes** to save. The game list shows the assigned
compatibility tool.

For a bulk edit, check the games you want and select **Modify**. The editor
header opens the list of selected games. Turn on **Change compatibility tool**
to assign the same version to every selected game. Leave it off to edit only
launch options. **Command preview** shows each game's resulting command.
ProtonPlus lets you know when Steam needs to restart for the changes to take
effect.

Use **Preferences** to set Steam's default compatibility tool or add a
ProtonPlus shortcut to Steam.

## Manage games in other launchers

Select the launcher installation you want, then open **Games**. Native and
Flatpak installations have separate libraries, even when they contain a game
with the same name. Use **Play** to launch through that installation with its
saved game settings. The row's action menu offers **Open Game Folder** and
**Open Prefix Folder** when ProtonPlus can access the corresponding paths.

| Launcher | What appears | Runner editing |
| --- | --- | --- |
| Lutris | Installed games, including native games and emulator entries | Per-game Wine or Proton version, graphics, synchronization, system, and environment settings for eligible Wine games |
| Faugus Launcher | Saved games | Per-game Proton runner for eligible entries |
| Heroic Games Launcher | Installed Epic, GOG, and Amazon games, plus installed sideloaded games | Current runner displayed when available |
| Bottles | Registered programs grouped by bottle | Current bottle runner displayed when available |

To edit an eligible Lutris or Faugus game, close the launcher and its running
games, open the game row, and choose **Apply Changes** after editing. Select
**Lutris default** or **Inherit Faugus default** to use the launcher's
default runner. In Lutris, use **Runner options** and **System options**
to configure the settings available for the selected runner. Removing an
environment override restores any inherited value. If an eligible pinned
GE-Proton version is missing, choose **Install Exact Version** to restore it.

The Games tab reads Heroic's local game metadata without accessing account
credentials or changing runner settings. Bottles runs the registered program
with its bottle's saved configuration.

## Manage OptiScaler and lsfg-vk

For an eligible Steam or Lutris game, close the game and choose **Install
OptiScaler…** from its actions menu. Select the Windows game executable and
the DLL name. On Steam, eligible games use Proton, including non-Steam
shortcuts with a Proton tool assigned. Steam must be stopped for OptiScaler
configuration changes. OptiScaler can trigger anti-cheat in online games.

After installing, use **Manage OptiScaler…** to inspect the installation,
check for a newer stable release, update it, or remove it. Updates keep your
OptiScaler settings and DLL override. Use **Insert** in the game to open the
OptiScaler overlay.

For lsfg-vk 2.x, add **lsfg-vk frame generation** in Steam's launch-options
editor or open it under **Environment variables** in the Lutris game's
settings. Choose **Automatic** to use lsfg-vk's profile matching, **Enabled**
to select or create a profile, or **Disabled** to turn off frame generation
for that game. Use the setup guide shown beside the layer and DLL status.
[Profile setup and Flatpak access](launch-options.md#lsfg-vk-v2-frame-generation)

## Use Proton-Autogen

Select **Proton-Autogen** in the launcher menu. **Tools** manages builds in
native Steam's compatibility-tool directory. **Games** shows the executables
registered with Proton-Autogen. Choose an installed build or select
**Automatic** to let Proton-Autogen choose. Use the play button to launch an
executable. [Proton-Autogen integration guide](integrations/proton-autogen.md)

## Gamepad navigation

Use the D-pad or left stick to move and the right stick to scroll. The
configured confirm button activates the focused control. Use the other face
button to go back or close a dialog or menu. Follow the on-screen hints for
page, search, filter, menu, and launcher shortcuts.

On Steam Deck, focus a text field and press **Steam + X** to open the on-screen
keyboard. On other systems, use the system's on-screen keyboard or a physical
keyboard.

## Command-line interface

Use `protonplus` for native installations and `flatpak run com.vysp3r.ProtonPlus`
for Flatpak. With no arguments, either command opens the graphical app.

```text
protonplus version
protonplus help
protonplus list [--json] [launcher_id]
protonplus search [--json] [query]
protonplus outdated [--json] [launcher_id]
protonplus sync [launcher_id]
protonplus cleanup
protonplus install <launcher_id> <runner_id> [latest]
protonplus uninstall <launcher_id> <runner_id> [all]
protonplus uninstall <launcher_id> all
protonplus update <launcher_id> [runner_id]
protonplus update all
```

Start with `list` to find launcher IDs, then use `list <launcher_id>` to find
the runner IDs, versions, and display names of installed tools grouped by
category. Older installations without a recorded tag show `—` in the Version
column. The list covers releases that ProtonPlus can match to a provider.
`list`, `help`, `version`, `search`, and `outdated` are read-only.

`--help` (`-h`) and `--version` (`-V`) are aliases. Use a command's `--help`
option, such as `install --help`, to see its usage. Redirected output uses plain
text without live progress redraws. Set `NO_COLOR=1` to disable color in a
terminal.

- `search` finds available runners for detected launchers. It matches words
  case-insensitively across the package ID, name, and description. Omit the
  query to list the catalog.
- `outdated` checks the upstream release for each installed `Latest` variant
  and for managed TinkerGame installations. Pinned releases are excluded. Omit
  the launcher ID to check all detected launchers. A failed check is reported
  on stderr and returns a nonzero exit status, with successful results still
  available on stdout.
- `sync` refreshes the release metadata cache for one launcher or all detected
  launchers. It reports provider and cache write failures on stderr.
- `cleanup` clears cached release metadata, downloaded archives, and partial
  downloads. It waits for cache operations and leaves installed tools intact.

`list --json` emits an object with `schema_version` (1) and a `launchers` array.
Each launcher has `launcher_id`, `tool_target_id`, and `name`.
`list --json <launcher_id>`, `search --json`, and `outdated --json` use the same
schema version and emit a `packages` array. Each package has `id`
(`<launcher_id>/<runner_id>`), `launcher_id`, `runner_id`, `tool_target_id`, and
`name`. Installed packages add `category` and `installed_version`. Search adds
`category` and `description`. Update results add `installed_version`,
`latest_version`, and `variant_id`. An unknown installed version or variant is
`null`. Multiple installed releases or outdated variants of the same runner
can share a package ID.

```sh
protonplus list
protonplus list steam-system
protonplus search "steam-system proton-ge"
protonplus outdated steam-system
protonplus sync steam-system
protonplus cleanup
protonplus install steam-system proton-ge latest
protonplus update steam-system
protonplus update all
protonplus uninstall steam-system proton-ge
```

`latest` selects the newest eligible release. Use
`uninstall <launcher_id> <runner_id> all` for every release of one tool, or
`uninstall <launcher_id> all` for the launcher's provider-backed tools.
To remove TinkerGame or SteamTinkerLaunch, pass its runner ID explicitly.
Commands that change installed tools reject unexpected arguments before starting.

The optional Decky companion uses the versioned `companion-updates` commands
for native Steam on SteamOS. [Companion CLI reference](integrations/decky.md#json-cli-version-1)

[Meta Package Manager](https://mpm.run/managers/protonplus/) integrates with the
ProtonPlus CLI to manage compatibility tools.

## Preferences

- Choose a theme (system, Adwaita, Breeze, SteamOS, or OLED), language,
  controller confirm button, and vibration setting.
- Set the update frequency, startup checks, and background updates.
- Configure GitHub and GitLab API tokens, a proxy, and a shared download speed limit.
- Set legacy-tool visibility and default-prefix migration behavior.
- Clear cached releases and downloads or open **System Information**.

Native builds store cached data under the XDG user cache directory, usually
`~/.cache/ProtonPlus`. Flatpak builds use the sandbox's XDG cache directory.

### GitHub download mirrors

In **Preferences → Advanced → Network**, set **GitHub Download Mirror** to a
trusted HTTPS URL prefix and apply the field. Leave it empty for direct
downloads. ProtonPlus adds a trailing slash if needed. Use a prefix without
credentials, a query string, or a fragment.

For example, `https://mirror.example/` changes
`https://github.com/owner/repo/releases/download/tag/asset` to
`https://mirror.example/https://github.com/owner/repo/releases/download/tag/asset`.

The mirror is independent of the HTTP or SOCKS proxy setting. It applies to
new GitHub release asset downloads in the GUI and CLI. Ongoing downloads keep
their original endpoint. API requests, release lists, source archives,
Actions artifacts, and other hosts use their original endpoints.

Changing the mirror discards partial downloads from the previous endpoint.
Validated archives remain reusable. ProtonPlus still checks the size and
digest whenever the provider supplies them.

### Repair shared Steam compatibility tool keys

To inspect a Steam installation, run `protonplus steam-key-repair steam-system preview`.
Use the corresponding launcher ID for Steam Flatpak or Snap. The preview lists
duplicate keys, their claimants, affected AppIDs, and pending ProtonPlus edits.
AppID 0 is Steam's global default. Games that inherit the default follow it
unless you add a per-game assignment.

Exit Steam completely before applying the repair. Copy the preview token and
select a directory the preview says can retain the key. For example:

```sh
protonplus steam-key-repair steam-system apply TOKEN 'Shared Key' 'Default Latest' \
  '0=Alternate Latest' '12345=Alternate Latest'
```

Each optional assignment sends one AppID to a rekeyed directory. Omitted
assignments continue to use the historical key or inherit the global default.
Repair one shared key at a time and run a fresh preview before repairing the
next. A conflicting external tool or pending edit must be resolved before
applying. If an operation stops partway through, exit Steam and run
`protonplus steam-key-repair steam-system resume` for the same target.
