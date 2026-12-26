# Codebase guide

This guide maps the current ProtonPlus codebase and the boundaries that matter
when changing it. It complements the contributor setup in
[`CONTRIBUTING.md`](../CONTRIBUTING.md), the everyday debugging and release
workflow in [`maintenance.md`](maintenance.md), and the provider-specific
extension guide in [`provider-architecture.md`](provider-architecture.md).

## System overview

ProtonPlus is a Linux GTK4/libadwaita application written primarily in Vala.
It discovers supported game-launcher installations, builds a catalog of tools
eligible for each launcher, obtains releases from upstream hosting APIs, and
installs those releases into launcher-specific layouts. Steam adds game
library, VDF configuration, launch-option editing, and restart coordination.

There are two process entry paths in `src/main.vala`. Both use `SteamLifecycle`
for shared Steam service construction, observation, and shutdown:

- With no command argument or with `--dev`, `Widgets.Application` creates the
  GUI process, initializes global settings and host capabilities, composes the
  Steam session/configuration/restart services, and creates the main window.
- With a command argument, `CLI.Handler` handles help, version, and usage errors
  before probing the host. Other CLI commands run under a `GLib.MainLoop`.
  Commands that can mutate tools also compose the Steam lifecycle services so
  CLI and GUI operations produce the same restart receipts.

The broad dependency direction is:

```text
data / GSettings / host state
              |
              v
launcher models -> provider definitions -> tools -> release catalogs
       |                                      |
       v                                      v
games and installed inventory           releases and variants
       |                                      |
       +------------------+-------------------+
                          v
               InstallJob / services
                          |
                          v
          filesystem, metadata, Steam receipts
                          |
                          v
                    GTK UI or CLI
```

Widgets may coordinate presentation, but they should not become remote API
parsers, provider registries, filesystem transactions, or persistence owners.

`Utils.InstalledComponents` takes the optional-component snapshot at startup.
It detects known host commands and, for Flatpak ProtonPlus only, queries the
host's installed Flatpak IDs once. Lookups read that snapshot; tests inject a
`ComponentDetectionBackend` instead of probing the developer's host. `Globals`
continues to expose the resulting flags to existing consumers.

## Repository map

| Path | Responsibility |
| --- | --- |
| `src/main.vala`, `src/globals.vala` | Process selection, global settings, host capability detection, cache root, and localization setup. |
| `src/controller/` | SDL/GTK gamepad integration and policies for input, focus, navigation, hints, and haptics. |
| `src/launch-options/` | Launch-command parsing, composition, serialization, option metadata, and edit state. |
| `src/models/` | Launchers, games, providers, releases, assets, variants, installed inventory, and Steam lifecycle value objects. |
| `src/models/launchers/` | System/Flatpak/Snap detection, launcher-specific directories, libraries, profiles, and capabilities. |
| `src/models/providers/` | Built-in provider definitions, validation, stable IDs, variants, filtering, and install layouts. |
| `src/models/releases/` | Releases, assets, pagination, and catalog state. |
| `src/models/steam/` | Steam discovery, diagnostics, profiles, and restart records. |
| `src/providers/sources/` | Stateless GitHub, GitHub Actions, GitLab, and Forgejo fetch/normalization adapters. |
| `src/services/installation/` | Install/update/remove coordination, archive and specialized workflows, and process guards. |
| `src/services/steam/` | Steam configuration, game launch, session detection, and restart coordination. |
| `src/services/lutris/` | Lutris library, runner discovery and repair, and per-game YAML configuration. |
| `src/services/migrations/` | Application data migrations. |
| `src/utils/` | Filesystem, archive, network, cache, process, metadata, translation, VDF, and platform helpers. |
| `src/widgets/` | GTK4/libadwaita application, loading flow, main navigation, Tools, Games, preferences, downloads, and introduction. |
| `src/cli/` | Command parsing, stable/legacy identity matching, progress, return codes, and injectable terminal output. |
| `data/` | GResources, CSS, icons, desktop/AppStream metadata, GSettings schema, and systemd user units. |
| `tests/` | Test entry point, Vala unit and maintenance suites, standalone GTK tests, and host-independent fixtures. |
| `decky/` | Optional Decky frontend and unprivileged updater backend for native or Flatpak ProtonPlus, with an independent build and tests. |
| `po/` | Gettext POT source list, template, and translation catalogs. |
| `Makefile` | Development builds and maintenance targets for translations, icons, and packages. |
| `packaging/` | Version metadata, native distro recipes, clean-install checks, and AppImage build scripts. |
| `.github/workflows/`, `.github/actions/` | CI and release jobs and their shared packaging steps. |

Each source subtree contributes files to the shared `sources` collection in
its local `meson.build`; `src/meson.build` builds a static core library used by
both the application and tests. `data/meson.build` compiles the GResource
library once for executables that use it.

## Core runtime flows

### Startup and launcher discovery

`Widgets.Loading.Box.load()` calls `Models.Launcher.get_all()`. The launcher
model constructs all supported system, Flatpak, and Snap candidates, retains
detected installations, and then initializes each launcher:

1. Select launcher-supported categories (`PROTON`, `WINE`, `DXVK`, `VKD3D`).
2. Resolve each category's launcher tool path and bind groups sharing that
   path to one storage collection. New paths are prepared at the first
   installation. Existing paths stay in place until an explicit move.
3. Create a `Group` with an `InstalledToolInventory`.
4. Filter the `ProviderRegistry` definitions through launcher capabilities and
   ask `ProviderCatalog` to create `ProviderTool` instances.
5. Add TinkerGame and the retained legacy SteamTinkerLaunch tool for Steam's Proton group.
6. Load libraries that opt into startup loading, including Steam profiles
   and effective staged configuration overlays. Lutris, Faugus, Heroic,
   and Bottles defer their library reads until selected in Games.

The resulting launchers are passed to the header and `Widgets.Main.Box`.
Changing launcher detection therefore affects models, group/tool composition,
the loading view, CLI listing, and potentially physical target identity.

### Provider and release browsing

Provider entries use named `ProviderConfig` fields. `ProviderDefinition` takes
a defensive snapshot, keeping shared runtime definitions immutable.

The ordinary provider path is definition-driven:

```text
ProviderDefinition -> ProviderRegistry -> ProviderCatalog -> ProviderTool
       -> ReleaseSourceRegistry -> ReleaseSource -> ReleaseCatalog
       -> ReleasePageResult -> Release / Asset / Variant
```

`ReleaseSource` fetches and normalizes one page. `ReleaseCatalog` owns the
mutable page, pagination, cached snapshot, refresh behavior, and latest-release
lookup for one tool. A forced refresh replaces published releases only after a
successful page fetch; latest discovery starts at upstream page one without
mutating browse state.

`ToolVariantPreferences` owns the `selected-tool-variants` preference. It reads
the stable tool ID first and falls back to the legacy display-name key. Saving
changes only the tool's canonical entry and preserves other entries. The
release widget selects and displays variants; it does not parse preference JSON.

Use [`provider-architecture.md`](provider-architecture.md) for the exact
provider, source, and specialized-workflow extension rules.

### Installed-state discovery

Every `Group` owns one `InstalledToolInventory`.

- Inventory reads managed directories, `.protonplus` metadata, and tool
  manifests. Stable IDs take priority. Legacy metadata can migrate when the
  match is unambiguous.
- Services invalidate inventory after a mutation. Consumers refresh at an
  explicit read boundary and use the resulting snapshot.
- A symlinked collection root can relocate the managed collection. An
  individual tool symlink stays outside inventory ownership. Bulk updates
  report linked Latest slots and continue with eligible directories.
  Archive operations preserve links and their targets.

#### Steam-selectable tools

Steam-selectable tools have a separate boundary:
`SteamCompatibilityToolDiscovery` reads Steam library apps, the active Steam
`compatibilitytools.d`, native distro roots, or Flatpak Steam extensions as
appropriate for that launcher. External entries remain lightweight
`CompatibilityTool` models and never enter inventory or installation
workflows. `CompatibilityTool.path` is the launcher/host path; its explicit
inspection path is used for sandbox-side VDF, Proton-launcher, and bounded
feature probes. Package/custom roots obtain their exact identity from
`compatibilitytool.vdf`. Official Steam library tools instead use their stable
Valve app ID mapping and require a regular `toolmanifest.vdf`; Proton entries
also require a regular `proton` launcher. Display names never supply persisted
Steam compatibility-tool IDs.

Flatpak ProtonPlus can inspect the Steam libraries and managed tool directory
exposed by the manifest. Flatpak Steam extensions live in Flatpak runtime
directories, which the `host` filesystem grant excludes. Native ProtonPlus can
inspect those extension directories when they are readable.

`SteamLibraryDiagnostics` reads known Steam appmanifests and a bounded tail of
that instance's compatibility log on a worker thread. It reports completed
installs with missing required files and recent explicit Steam failures,
including failures without an appmanifest or library registration. Updates,
usable files, and later successful log entries suppress warnings. The launcher
publishes the resulting snapshot after validating its library generation; the
warning follows launcher selection and links to
[`steam-tool-troubleshooting.md`](steam-tool-troubleshooting.md). These findings
never enter the installation or Steam configuration mutation workflows.

### Install, update, and removal

UI and CLI create an `InstallJob` containing the target tool, release/asset or
variant, install location, mode, progress, and cancellation state. The job
delegates to the singleton `InstallationService`.

For provider-backed jobs, `InstallationService` resolves an exact compatible
variant before registering an operation, downloading, or touching the
filesystem. It then:

1. Reserves the destination before any asynchronous check, rejecting overlapping
   install, update and removal requests. The reservation lasts through update
   finalization and rollback; each accepted operation resets cancellation once.
2. Checks for active compatibility processes.
3. Selects the workflow from explicit job capability/context.
4. Registers download and cache-operation lifecycle.
5. Executes the transactional workflow.
6. Invalidates installed inventory and finalizes tool state/history.
7. Records a Steam change receipt when the target belongs to Steam storage.

`StandardArchiveWorkflow` stages extraction privately, validates and promotes
the result, restores the previous installation on failed replacement, writes
metadata, and cleans owned temporary paths. `SteamTinkerLaunchWorkflow` is a
separate transaction because its layout and lifecycle materially differ.
`TinkerGameWorkflow` specializes archive preparation to validate the required
runtime and stage its Steam registration with the installation; see
[the TinkerGame integration guide](integrations/tinkergame.md) for supported targets
and migration policy.

Operations that can change an existing compatibility tool perform a second
asynchronous, target-aware process check at the workflow's final mutation
boundary, after download and staging but before moving or deleting installed
state. This minimizes the check-to-mutation race; it cannot provide
kernel-level locking against a compatibility process starting in the final few
instructions between the snapshot and the filesystem mutation.

### Tool storage

`ToolStorage` keeps the folder preference, launcher-link ownership, move
journals, and reinstall records under local ProtonPlus data storage. The
default payload folder is `$XDG_DATA_HOME/ProtonPlus/tools`. Launcher
collections use the category and physical target ID. Shared payloads live
alongside those collections under the category, keyed by build and payload
hash. The launcher discovers tools through its expected path.

GUI and CLI mutations share a process lock with collection moves. A move copies
and checks the directory tree, probes launcher access, then exchanges the
launcher path with a prepared symlink. The GUI and mutating tool commands
reconcile interrupted moves using their journals. Reinstall records retain the
original directory, release, variant, and Steam compatibility-tool key if a
drive goes missing.

One `ToolStorage.MoveBatch` covers a selection. The worker checks cancellation
during traversal, copying, hashing, preparation and access checks. The last
check immediately precedes the switching phase. After that check the current
collection finishes its exchange, journal and receipt even if the batch
stops. The next collection never starts. Keep the token inside the batch
because a direct async `Cancellable` argument lets GTask mask a successful
commit. Cleanup and recovery run without cancellation.

The move review compares eligible Proton and translation-library payloads and estimates space
savings for the checked collections. The staged launcher entries keep their
own manifests, receipts, and settings files. They link to the verified
read-only payload. Copies destined for an unpublished pool defer payload
syncs until the pool is sealed. Launcher-owned files are synced during
staging. Complete private copies and sealed pools use one destination
filesystem sync for 256 or more pending paths. Smaller trees and sandboxes
that deny this call use individual syncs. Write errors abort publication.
Move debug logs include time spent copying, waiting for hashes, and syncing.
For files of at least 64 KiB, up to three workers hash open files. The
traversal keeps at most twelve pending reads and folds the results into the
tree digest in sorted order. Small files are hashed inline. Review hashes
are selection hints. Execution checks the source again under the storage lease.
File checks use OpenSSL EVP when available and GLib otherwise. Both stream
SHA-256 into the same lowercase hexadecimal format. A move with shared
entries retains up to 65,536 file digests from the initial source scan for
payload selection and comparison against the staged copy. The map is local
to the move and never replaces verification of a staged or existing pool.
Source rechecks and staging verification read the files independently.
The shared payload is eligible for cleanup after its last entry and any
transaction backup disappear.

#### Reuse during installation and updates

For a fresh versioned or Latest slot or replacement of a shared slot, `StandardArchiveWorkflow` looks for a
matching pool in the destination's managed category. It holds the usual
destination reservation, exclusive storage lease and cache operation. A
catalog SHA-256 allows lookup before creating an archive workspace. Otherwise
`ArchiveWorkflowSupport` computes SHA-256 while validating the cached file or
download, including when checking another upstream checksum. A cache-only
request always requires a valid cache entry. The per-key lock protects
validation and any deferred copy into the workspace.

The pool name narrows the search. Reuse requires the collection mapping,
pool owner, local path receipt, matching archive identity, pristine template
and the destination launcher's access check. A present pool archive marker
must agree. Older migrated pools can lack this marker. A fresh extraction can
establish their archive identity after matching the payload. The worker
checks the sealed tree against the fingerprint in the pool name once, with
cancellation and without following payload symlinks. It checks the root
identity again before linking.

`SharedToolTemplate` writes a private, atomic sidecar under
`tool-storage/payloads/<SHA256(pool path)>.reuse-<identity>`. Its
`pp-template-1` header and SHA-256 protect a KeyFile body against accidental
corruption. The identity hashes the provider, variant, tag, upstream release
ID, archive SHA-256, shared layout, archive requirement and manifest policy.
The body binds that identity to the pool leaf and stores original file bytes,
permission modes and modification times. Each file must be regular and at
most 1 MiB. Copies follow verified pool relocations. The existing sweep removes
sidecars with their locally owned pool after the last reference disappears.
The local state directory is trusted, like the collection ownership records.

A hit restores only the launcher files in private staging. Both paths use
the normal manifest preparation, fresh metadata, destination validation and
atomic promotion. Linking uses the verified pool directly. Cancellation and
failed promotion discard staging without touching other entries. Missing or
malformed templates cause extraction, which can replenish them. A denied
launcher probe can fall back to a private extraction. A mismatched fingerprint
fails the operation and leaves the pool intact.

Shared updates stage a new launcher entry and keep the old reference in the
replacement backup until settings migration commits. A different version
gets its own sealed pool. A peer updating to the same build can reuse it.
Private replacements stay private. When migrating a shared Proton default
prefix, the replacement journal protects the old entry while the worker
replaces only the new entry's `files` link. Local `files` and `files/share`
directories link each sibling to its sealed counterpart. Only
`files/share/default_pfx` is copied and verified. Its directories need owner
write access for later updates and removal. Relocation checks the complete
set of sibling links, rebuilds them at the new target and independently
verifies the prefix. Unknown entries prevent relocation.

New archive workspaces and staging wrappers carry a UUID matching the
directory suffix. Cache pruning and managed collection recovery reclaim
marked wrappers under their respective exclusive locks. An unmarked
directory or symlink is left alone.

### Download recovery

#### Retries

`Utils.Web` owns HTTP recovery. Downloads use a separate Soup session with a
30-second socket inactivity timeout; API sessions retain libsoup's original
timeout policy. Both use the same configured proxy resolver and user agent.
Every attempt starts from the catalog URL and follows redirects anew, so an
expired redirected URL is never persisted as an asset identity.

- The recovery window starts on the first interruption. It includes subsequent
  transfers and waits and ends after **10 minutes** or **32 total attempts**.
  A timer cancels an in-flight request when the window expires.
- Backoff grows over delays of 1, 2, 4, 8, 16, and 30 seconds. Numeric or
  HTTP-date `Retry-After` can extend the wait. A wait beyond the deadline ends
  the operation.
- Transient socket or DNS errors (including `G_IO_ERROR_NOT_CONNECTED`), HTTP
  408, 429, 500, 502, 503, and 504, and `G_TLS_ERROR_MISC` or `G_TLS_ERROR_EOF`
  while reading an accepted download body are recoverable.
  TLS errors during request setup, other HTTP statuses, filesystem failures,
  and validation failures are terminal.

#### Progress

`InstallJob` exposes downloading, waiting to retry (countdown and next attempt),
and reconnecting states to the existing GUI and CLI progress paths. Waiting
preserves progress and clears speed/ETA; Cancel remains responsive. Transfer
speed uses a three-second exponentially smoothed estimate, reset for each
accepted response, so waits, saved bytes, and discarded transfers cannot inflate
speed or ETA. Unknown totals report bytes with no ETA; all attempts retain the
shared global speed limiter.

#### Partial downloads

`PartialDownloadCache` owns unvalidated bytes under `partials/`, separate from
validated `archives/`. Version-1 metadata records catalog asset identity (URL,
name, size, digest), strong ETag, byte count, total representation length,
identity encoding, and update time. Mirrored downloads use version 2 with the
effective endpoint so older builds reject their partial bytes.

Changing the endpoint invalidates the partial while retaining the lock. The
`github-download-mirror` setting is resolved once at the `InstallJob` download
boundary. Catalog URLs and completed archive identities remain canonical.

- Resume requires valid metadata, an unexpired regular file without following
  symlinks, an exact byte count, and a strong validator before sending
  `Range` and `If-Range`.
- A `206` must match the validator, offset, total, and entire remaining range.
  A `200` replaces the partial. A `416` discards the validator and starts a
  full download. The workflow discards malformed responses and validates
  completed archives before publication.
- Recoverable terminal failures retain eligible partials for Retry or a later
  launch. Cancel, permanent failure, invalid metadata, and failed validation
  discard them. Metadata is checkpointed after terminal recovery, so a crash
  during transfer can require a fresh download.

#### Locks and cleanup

Per-asset OS locks reject concurrent writers, including other processes. A shared
cache lock covers each complete installation transaction, including cache hits,
verification, extraction and staging, so another GUI or CLI process cannot clear
its working files. Its small lock file lives beside
the disposable cache tree so clearing cannot replace a locked inode.

Completed archives use a separate per-key lock for validation, copying,
publication, and eviction. The workflow publishes an extracted and validated
archive with an atomic operation that preserves any existing entry. If
extraction of a cached copy fails, eviction checks that the cache still holds
the inode that supplied the copy.

Cleanup runs off the GTK thread and takes an exclusive cache lock when no
cache operations are active. After installs and around standalone downloads,
it expires partials after **7 days** and keeps up to **32 entries and 2 GiB**
of recent partials. Install cleanup also keeps up to **32 completed archives
and 8 GiB**, favoring recently used archives.

Clear Cache waits for active operations and removes partials and completed
archives. Steam restart state lives outside the cache.

### Steam configuration and restart lifecycle

Steam-owned files have a separate safety boundary:

```text
game / preferences action
        -> SteamConfigurationService
        -> immediate write only when Steam is confirmed stopped
           OR persisted SteamConfigurationIntent
        -> SteamRestartManager
        -> SteamRestartStateStore
        -> banner / dialog / notification
        -> SteamRestartOrchestrator
        -> confirmed stop -> reconcile -> relaunch -> verify new generation
```

`SteamConfigurationService` is the production mutation entry point for
default/per-game compatibility mappings, regular and non-Steam launch options,
and the ProtonPlus shortcut. While Steam is running, it stages replayable
intent instead of writing Steam-owned files; model loading overlays that intent
in memory so accepted state remains visible after a ProtonPlus restart.

`SteamRestartManager` deduplicates receipts by physical Steam target/resource,
persists them, watches session evidence, and clears only satisfied records.
Each state mutation takes a nonblocking process lock, reloads current records,
and holds the lock through reconciliation and persistence. A busy lock reports
failure for retry instead of overwriting another GUI or CLI writer. Read
boundaries and file observation refresh external changes; unchanged records
retain their verification identity, while stale verification cannot clear a
newer edit.
`SteamSessionService` keeps native process evidence separate from Flatpak
instance evidence. Steam targets resolve root aliases so restart receipts and
staged configuration survive rediscovery through another path to the same
installation. `SteamRestartOrchestrator` owns preflight, shutdown,
confirmed exit, configuration reconciliation, detached relaunch, and new-session
verification. SteamOS Gaming Mode uses a bounded handoff rather than the normal
Desktop Mode reconciliation path.

The state file is safety state, not cache. Clearing the release cache must not
remove a pending restart requirement.

### Decky compatibility-tool updates

The Decky companion calls the versioned `companion-updates` CLI in Gaming Mode
and desktop Big Picture. It prefers the ProtonPlus Flatpak when installed and
otherwise uses the native ProtonPlus command.
This path loads native Steam tool groups without initializing Steam profiles.
`InstallationService` reads owned stable Latest slots from
`InstalledToolInventory`, resolves releases through `ReleaseCatalog` and
uses the ordinary archive workflow to replace tools. Its restart manager
records the changes for the existing Steam lifecycle. Steam's configuration
service owns any later reconciliation.

`GamingUpdatePolicy` checks the host login session and fresh Decky game-state
observations. Application and interrupted replacement recovery pass through
the policy and the existing target-aware process guard before filesystem
mutation. The user timer's existing `update all` entry point checks the
automatic scheduling marker for physical native Steam storage, including
launcher aliases that share the target. [Decky interface and scheduling](integrations/decky.md)

The detached Decky worker serializes report writes with a worker lock and
assigns their order independently of the wall clock. Reports store the pending
update list alongside the latest attempt so that an incomplete scan or a
plugin reload preserves the last known work.

The separate `companion-shortcut` CLI resolves the active native Steam
profile and routes shortcut creation through `SteamConfigurationService`.
Decky's detached watcher can reconcile that shortcut receipt after a
user-initiated Steam stop, then verify the new Steam session. It leaves
other configuration intents to the normal Steam lifecycle.

### Launch-option editing

The Steam launch-options editor delegates command processing to
`src/launch-options/`. GTK controls, groups, and selection adapters live in
`src/widgets/games/launch-options-editor/`.

```text
raw source -> shell tokenizer -> LaunchCommandParser -> editor controls
     + current selection sources + edit state
                 -> LaunchCommandWriter
                 -> exact preview and Apply command
```

`LaunchCommandParser` preserves raw shell tokens and classifies managed,
unrecognized, opaque, wrapper, boundary, and game-argument content.
`LaunchCommandComposer` validates catalog selections and builds a managed
command. `LaunchCommandWriter` decides whether a source can be safely merged
and is the only serializer used by preview and Apply.

`LaunchCommandEditState` owns baseline fingerprints, modified option IDs, and
explicit Clear. Clear changes the session to a full-source replacement; later
edits must not merge old source content back. Mass edit shares control state
but calls the writer independently for every game's original command.

### Games list presentation

`GameCollection` owns the game projection, sorting, filtering, and selection.
`GameListView` owns wide/narrow widgets, recycled cell bindings, scrolling, and
deferred row focus. Its `detach()` releases factories and cancels pending focus
before the page goes away. `GameListControllerBox` adapts sort-header and list
boundary focus to controller navigation.

`Games.Box` coordinates search/filter controls, launcher changes, boundary
decisions, and single-game/mass-edit navigation. List factories belong in
`games-list-view.vala`. Page navigation belongs in `games-page.vala`. Wide and
narrow views share the same collection, preserving selection and sort order
when the width changes.

`MassEditView` also serves as the single-game editor. It preselects the current
Steam compatibility version for a single game, including an unavailable
assignment, and applies a tool change only when the selection changes. Bulk
editing requires turning on **Change compatibility tool** before assigning a
version across the selected games.

#### External launcher libraries

`Games.Box` observes the selected launcher's deferred library load. It
disconnects when selection changes and validates the current launcher and
collection generation before opening an asynchronously loaded runner editor.
Launcher models publish the rows and any load error or partial-load warning.
Game models expose Play, folder, and per-game runner capabilities to the row
widgets.

| Service directory | Library and persistence |
| --- | --- |
| `src/services/lutris/` | Reads installed games from SQLite and resolves per-game YAML. Play uses the numeric game ID. The Wine game editor saves runner and system overrides in the game YAML and can restore a missing pinned GE-Proton release through the normal installation workflow. |
| `src/services/faugus/` | Reads saved games by `gameid`. Runner changes update the selected entry in the game library. Reset stores Faugus's `Default` value. Both installations share the native Steam tool target. |
| `src/services/heroic/` | Reads local installed metadata and game settings. Play uses the launcher instance, store, and application ID. Runner settings are read-only. |
| `src/services/bottles/` | Uses the selected Bottles CLI to list registered programs and launch them by bottle and program selector. Program and prefix folders come from accessible host paths. Runner settings are read-only. |

Lutris and Faugus revalidate the current record and guard writes against a
running launcher. Both use atomic, etag-checked replacement. Flatpak runner
discovery marks its read-only probe instances so the guard can exclude them
while Flatpak retires their sandboxes. Native ProtonPlus dispatches on the host
directly, and Flatpak ProtonPlus uses `flatpak-spawn --host` for launcher
commands.

### Tools presentation

`tools-page.vala` presents the selected launcher's categories in one scrollable
view. Browse groups available tools by category, while Installed shows build
rows in categories with installations. The shared toolbar updates eligible
builds across the selected launcher. `tools-group-box.vala` displays each
category section and attaches `tools-releases-box.vala` to the expanded tool
row. The tool row links to the repository, and the release toolbar contains
the refresh action alongside the available build and channel selectors.
An installed Latest build can expose its update action in the stable Browse
view as well as Installed. Both views use the same installation lifecycle.
Expansion and request generations each have one owner. Successful loads and
refreshes share completion logic for inventory refresh and row cleanup.
`ToolVariantPreferences` owns saved variants and legacy-key fallback.

### Per-game OptiScaler and lsfg-vk

`GameOptiScaler` owns standalone OptiScaler installation, updates, removal,
and recovery. The Steam adapter applies DLL overrides through
`SteamConfigurationService` and `LaunchCommandWriter`. The Lutris adapter
uses `LutrisConfigurationService` for YAML DLL overrides.
`OptiScalerRelease` selects newer stable releases for managed installations.

`LsfgVkSetupProbe` checks the selected launcher's layer and DLL access.
`LsfgVkProfileStore` owns managed profile files and checks launcher access to
them. The shared `LsfgVkControl` projects profile selections into the Steam
command writer or Lutris's environment overrides.

## Identity and persistence contracts

| Contract | Owner and purpose |
| --- | --- |
| `Launcher.family_id`, `instance_id` | Stable UI and CLI launcher identity. |
| `tool_target_family_id`, `tool_target_id` | Physical compatibility-tool storage identity; may intentionally be shared by launcher instances. |
| Provider/tool/variant/release IDs | Stable catalog, selection, update, cache, and installed metadata identity. |
| `.protonplus` file in an installed tool | Provider, tool, launcher target, variant, release, installation mode (`latest`/`versioned`), and legacy matching metadata. Older receipts omit installation mode. |
| `data/com.vysp3r.ProtonPlus.gschema.xml` | User preferences and durable UI selections. |
| `$XDG_CACHE_HOME/ProtonPlus/` | Recoverable release snapshots, downloaded archives, and private operation workspaces. |
| `$XDG_STATE_HOME/ProtonPlus/steam-restart-state.json` | Private durable restart receipts and staged Steam configuration intents. Never treat as disposable cache. |
| Steam `config.vdf`, profile `localconfig.vdf`, `shortcuts.vdf` | Steam-owned configuration; mutate through `SteamConfigurationService`. |

Persisted and user-visible IDs must not be derived from translated labels or
display strings. Any intentional rename needs migration behavior and tests for
old data.

## Where to make a change

| Goal | Primary location | Also inspect |
| --- | --- | --- |
| Add an ordinary provider | `src/models/providers/definitions/` | Provider fixtures, registry/source/layout tests, translations if visible text changes. |
| Add a hosting API | `src/providers/sources/` and source registry | `SourceType`, parser fixtures, pagination/failure/identity tests. |
| Change launcher detection/layout | `src/models/launchers/` | Launcher initialization, target identity, CLI IDs, install layouts, Flatpak manifest. |
| Change archive installation | `src/services/installation/standard-archive-workflow.vala` | `InstallationService`, process guard, metadata, inventory, installer/update transaction tests. |
| Change Steam configuration | `src/services/steam/steam-configuration-service.vala` | VDF helpers, manager/store, session evidence, orchestrator, effective-state overlays. |
| Change launch options | `src/launch-options/` for command behavior, `src/widgets/games/launch-options-editor/` for GTK controls | Read [`launch-options.md`](launch-options.md), then check parser/composer/writer tests and both single-game and mass-edit Apply paths. |
| Change tool variants | Variant models and provider definitions | Catalog asset selection, saved selection, Tools UI projection, install/update guard. |
| Change GTK behavior | Relevant `src/widgets/` subtree | Model/service boundary, async lifetime, controller access, translations, manual checks. |
| Add a setting | GSettings schema and preferences widgets | Defaults, bindings, migrations when semantics change, schema validation. |
| Add a CLI behavior | `src/cli/cli.vala` | Stable aliases/return codes, `CliOutputSink`, lifecycle composition, CLI tests. |

## Non-obvious rules

- GSettings, metadata, CLI aliases, and state-file fields are compatibility
  surfaces even when they are not visible in the GUI.
- Do not mutate complete release/variant collections to implement filtering;
  several install/update and persistence paths share them.
- Do not redirect process-wide stdout/stderr in tests. CLI output is injected
  through `CliOutputSink`; descriptor replacement corrupts GLib TAP output.
- New UI strings require gettext extraction, but documentation text does not.
- A successful build or headless test does not validate GTK placement,
  interaction hit areas, focus, rendered markup, or actual Steam lifecycle
  behavior. Record those checks separately.
