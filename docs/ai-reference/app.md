# Swiftology — the app

App wiring, data, restore rules, build setup and known shortcuts. Engine design: [architecture.md](architecture.md);
window layout and copy: [ui-spec.md](ui-spec.md).

## Wiring

```
SwiftologyApp ── owns ──> AppModel (@MainActor @Observable, the only model)
                        ├─ session        Keychain.load() at launch, Keychain.save() after login
                        ├─ jobs           jobs.json
                        ├─ one JobRunner per enabled job (SwiftologyEngine), started at launch when a session exists
                        │    remote: DriveRemote(session, viewId, remoteRoot)
                        │    status: runner.statusUpdates -> statuses[jobId] -> menu card + icon
                        │    confirm: suspended on a CheckedContinuation until Vérifier/Continuer/Annuler
                        ├─ activity       last journal.jsonl lines, re-read on state changes, at most once a
                        │                 second per finished upload (no file watcher)
                        ├─ issues         StateDB.items(state: .issue)
                        └─ login          Drive.fingerprint (trust on first use), then Drive.login pinned to it
                                          + Drive.queryServerInfo
JobSetupView ── owns ──> NASBrowser (Drive.listTeamFolders, Drive.list dirsOnly, Drive.mkdir)
RestoreView ─── owns ──> RestoreModel (one per window, for one job)
                           ├─ its own StateDB connection (read) + deletedItems(journal:)
                           └─ RestoreRemote: closures over one Drive on the job's view (tests inject them)
AppDelegate ── swiftology://restore?job=&path= ──> AppModel.restoreRequest ──> opens / focuses the restore window
```

Files: `Swiftology/SwiftologyApp.swift` (scenes, URL delegate), `AppModel.swift`, `Restore.swift` (restore data and actions),
`RestoreView.swift`, `DSM.swift` (DSM WebAPI client), `Keychain.swift`, `NASBrowser.swift`, `Format.swift` and
`BackupCard.swift` (pure mappings, unit tested), `MenuView.swift`, `LoginView.swift`, `JobSetupView.swift`,
`BackupsView.swift`, `BackupRulesView.swift`, `Windows.swift` (confirmation, issues, settings, journal),
`Components.swift` (local UI pieces), `Demo.swift` (Debug demo mode, see Screenshots).

Login, job setup, confirmation, issues, journal and restore are separate windows rather than sheets: a sheet on
a `MenuBarExtra` window closes with the menu as soon as focus moves (to the open panel, for instance).

## Work status

Analysis reports its actual phase: iCloud protection, Mac scan, NAS listing, comparison, planning, content verification or NAS
destination preparation. Connection-ready events preserve that phase instead of showing a zero-item upload. Pause, network and
login states temporarily override the work state; resuming restores it. Analysis uses an indeterminate spinner:
real scan/list/compare/hash counts are available, but no known total or ETA.

Execution reports the current action and relative path, with completed/total **operations** (including local DB
actions), not a count of uploads. Upload, iCloud download, NAS removal, folder creation and rename have distinct
labels. Sent bytes reset for each plan and exclude failed actions; pause/reconnect does not reset them.
The menu card and job picker share the same labels. The CLI also prints analysis phase changes.

## iCloud guard and Git option

Engine: `ICloudGuard` (SwiftologyEngine). Per job in `jobs.json`: `icloudGuard` (nil = on when
`FileManager.isUbiquitousItem(at: localRoot)`), `icloudIgnore` (folder patterns, `Exclusions` syntax, default
`ICloudGuard.presets`), `backupGit` (drops `.git/` from the NAS presets;
`*.lock` and `tmp_*` inside a `.git` folder stay excluded). `JobRunner` sweeps before every full scan and runs a
folder-only FSEvents stream with latency 0 that marks matching folders as they appear. The sweep never enters a
matching folder, a `*.nosync` one or a symlink. The attribute is removed only through `ICloudGuard.release`: after
**Appliquer**'s sweep, `releasable()` lists the marked folders no rule matches any more (outermost per marked
subtree), each with its direct children (files, bytes; marked folders below pruned, listed as `keptOut`) and any
matching folder below that lacks the mark (`unmarked`). A sheet (**Remettre dans iCloud ?**, nothing pre-selected)
shows them; `release(paths)` sweeps again, refuses if the sweep failed anywhere or a chosen folder is no longer
releasable or has `unmarked` folders, then removes the attribute. Restore and recovery create their
folders with `createFolders`, which marks matching ones before anything is written in them.

App: Sauvegardes › Règles › Gardés hors d’iCloud edits the job’s draft (saved with `updateJob`, which restarts its runner if
enabled): the switch, preset toggles, custom patterns (typed in a pattern field, as for Exclus du NAS: `.claude/`
matches every `.claude` folder at any depth) and picked folders; **Appliquer** runs a sweep with the saved rules.
The Git option is the `.git/` switch of Exclus du NAS. The
restore window shows `icloud.slash` on marked folders (tree and list).

## Where data lives

| What | Where |
|---|---|
| Session | Keychain, generic password, service `ParalaX-Engineering.swiftology`, account = NAS host, JSON of `SessionConfig`, access group from the `keychain-access-groups` entitlement (login keychain without a group in an unsigned build) |
| Jobs | `~/Library/Application Support/Swiftology/jobs.json` |
| Server info (Drive Server, DSM versions) | `~/Library/Application Support/Swiftology/server.json` |
| Job state, journal | `~/Library/Application Support/Swiftology/jobs/<id>/state.sqlite`, `journal.jsonl` (same as the CLI) |
| Logs | `log stream --predicate 'subsystem == "ParalaX-Engineering.swiftology"'` |

"Supprimer la sauvegarde" deletes the job entry and its `jobs/<id>/` folder; it never touches the NAS.


## Job lifecycle and safety

- The menu, settings, issues, journal and restore window have a job selector. The menu icon reports problems across
  all running jobs. Confirmations are queued, name their job, and are cancelled when their runner stops.
- New jobs are saved **stopped** (`enabled: false`); choose rules in Sauvegardes before enabling. A job JSON without
  `enabled` decodes as `true`. Invalid, duplicate-ID or overlapping configurations do not start.
- `firstSyncPolicy`: `keepNASOnly` preserves NAS-only items; `mirrorMac` removes them through the normal planner and
  confirmation threshold. Both overwrite same-path differences with the Mac copy. A job JSON without it decodes as
  `keepNASOnly`; new app jobs offer `mirrorMac`. The setting is locked once a job has started.
- Initial adoption seeds the state **before** planning. Its rows and `initial_sync_prepared` marker commit together,
  so overwrites/removals count toward confirmation and a declined/interrupted first sync resumes after restart.
  Mirroring honors exclusions and unreadable folders. NAS-only changes made later by another writer are not
  continually reconciled: one Mac per NAS folder remains the contract.
- NAS presets include the guard's generated-folder patterns (`JobConfig.presets`). New app jobs enable Git backup;
  a job JSON keeps its own `backupGit`.
  Additional NAS patterns and the confirmation threshold (including 0) can be edited per job in Sauvegardes.
- Drive listings fetch all pages; a repeated entry or malformed listing fails rather than silently truncating.
  The offset behavior is tested against the offline protocol server; against the NAS it is unverified.
- The guard recursively sweeps created/moved-in folders and rescans after dropped events. Failures appear in job
  status and Issues; manual sweeps list failed paths. Restore stops if marking a matching parent fails. This does
  **not** eliminate the race with iCloud: protect incoming populated trees before migration.
- Recovery IDs for a deletion and its children are journaled as `prepared` and flushed before the NAS removal.
  A journal failure is an issue and leaves state rows intact. Prepared records also cover a crash after NAS deletion
  but before its acknowledgement; live DB rows hide removals that never completed. Activity omits prepared records.


## Sauvegardes window

Views: `BackupsView.swift`, `BackupRulesView.swift` (ui-spec.md section 2b). Settings keeps Général and Compte.

Non-view API:

- `AppModel.status(for: id)`, `pause(id)`, `resume(id)`, `retryNow(id)`, `start(id)` address any job.
  `start` saves `enabled = true` through `updateJob`; runner lifecycle remains serialized. Menu wrappers use the
  selected ID. `retryNow` interrupts connection backoff without bypassing pause/login, then requests a full re-plan.
- `pendingConfirmation(for: id)` returns that job's plan; `answerConfirmation(jobId:ok:)` answers only that job.
  `pending` and `answerConfirmation(ok)` serve the first queued confirmation, for the menu.
- Select `selectedJobID` to reuse activity and issues. Save a draft with `try updateJob(draft)`.
- `await scanRules(draft)` performs a cancellable detached, metadata-only walk. `RuleScanResult` has `nasRules`,
  `icloudRules`, `nasSuggestions`, `icloudSuggestions`, `examined`, `cancelled`, and `unreadable` relative paths
  (`""` means the root). A cancelled or partial result must not be presented as a complete analysis.
  Each `RuleScanMatch` has `pattern`, `folders` (direct folder matches), `files`, `bytes` (all matched descendants,
  counted once per rule), and `marked`/`unmarked` matching iCloud folders. No symlinks are followed or counted.
  NAS measurements include effective presets and custom exclusions; iCloud measurements use `icloudIgnore`.
  Suggestions escape literal glob characters; NAS totals include nonqualifying folders with the same basename,
  counting outermost matching subtrees once. Suggestions never change settings or mark folders. iCloud suggestions
  require an iCloud source.
- `patternReading(text)` returns `(ok, hint)` using Exclusions syntax; the caller checks duplicate patterns.
- `backupCard(job:status:pending:plan:now:)` returns `BackupCard`: `sideStatus`, `title`, `description`, `tone`
  (`blue/orange/green/red/grey`), `progress` (`none`, `indeterminate(note:)`, `fraction(value:left:right:)`),
  named `tiles` and `facts` tuples, `pathLabel`/`path`, `stepIndex` (-1 hidden, otherwise 0...5), and `actions`
  (`start/pause/resume/retryNow/review/showIssues/login`). All text is localized (`String(localized:)`). Disabled jobs take precedence;
  missing status shows a neutral startup state; only `needsLogin` requests login. Verification uses real counts,
  and downloads have no byte-progress API, so both stay indeterminate. Removal progress counts successful remove operations, never bytes. Overwrite counts
  are separate from total uploads. Idle jobs with `status.pendingRetries > 0` show orange attention and `retryNow`
  until the pending DB rows clear. Confirmation facts use the pending plan’s threshold, removals and overwrites.
  Idle cards omit live timing and duration (not exposed by `JobStatus`), and have no start action.
  `now` drives elapsed/activity/retry labels and should refresh while visible.

`JobStatus` exposes per-pass scan/plan/hash/action counts, phase/activity timestamps, and reconnect deadlines.
Producers throttle scan/list/plan progress to about four reports per second, plus exact final values. `bytesDone` is
runner-lifetime; `bytesSent` and all new work counters reset each pass. Verification counts
successful planner hashes of same-size files with changed metadata; the initial NAS comparison is separate.
Deletion thresholds, declined-plan persistence, source-folder refusals and confirmation queues retain their checks.

## Restore

Architecture section 7, ui-spec.md section 2, `ui/Restore.dc.html`. Opened from the menu (**Restaurer des fichiers…**) or
by `swiftology://restore?job=<id>&path=<rel>` (URL type in `SwiftologyInfo.plist`, merged into the generated Info.plist),
or by the Services menu item **Voir les versions dans Swiftology** (Finder right-click › Services or Quick Actions, and any
app that sends files): `NSServices` in `SwiftologyInfo.plist`, `AppDelegate.showVersions`, then `restoreRequest(forFile:jobs:)`
maps the first file to its job; a file outside every job shows an alert. A folder is entered, a file selected in its
folder. macOS lists a new service after the app runs once from its install location (`/System/Library/CoreServices/pbs -update`
refreshes it).

### Data sources

| UI | Source |
|---|---|
| Folder tree, file table (Nom, Modifié le, Taille) | the job's `state.sqlite`, read on its own connection (WAL), all rows once per window, grouped by folder off the main actor: shown first (`loadItems`), offline |
| Status bar | while loading, what is read: the local backup, the journal of removals, the versions on the NAS (`RestoreModel.loading`, `loadingVersions`) |
| Supprimés filter | `deletedItems(journal:)` (SwiftologyEngine), read after the items (`loadDeleted`), indexed by folder in `DeletedIndex` so a folder's rows never scan every removal: replays `journal.jsonl`. A remove adds the item, a later upload/mkdir of that path (or a rename to it) drops it, a rename of a folder moves what was removed below it. Before removing a folder, prepared records save each child's fileId/syncId/kind/size; a child journaled as `"with parent"` has none. |
| Versions column, version timeline | `list_version` (SCMD 0x1c) of the selected file, loaded on selection; the column shows the count once loaded, else a dash |
| Sidebar | job folder name and synced file count (state DB), NAS host; the retention line only when the server info carries `keep_versions` / `keep_days` |

Journal lines carry `fileId`, `syncId`, `kind`, `size` for upload, mkdir, rename and remove; a remove line without an
id is not listed.

### Safety rules

- Every write is user-initiated and confirmed (sheet), and lands only inside the job's local root: the target is
  checked after standardizing and resolving every symlink (`safeTarget`); `..`, `.`, absolute paths, a symlink
  leading out and a dangling symlink are refused.
- Downloads go to `FileManager.url(for: .itemReplacementDirectory, appropriateFor:)` (same volume, outside the
  tree), MD4-checked by `Drive.download`, then moved in place under `NSFileCoordinator`; the temp dir is deleted on
  success and failure.
- **Restaurer cette version**: `node(path)` for file_id/max_id, `download` with `target_sync_id`,
  `FileManager.replaceItemAt` (`.forReplacing`). Disabled ("Version actuelle") on the current version. Refused
  unless the file on disk is the backed-up one (a regular file, its state DB row `synced` with the same size and
  mtime), checked before the download and again inside the coordinated write: unsaved edits, a pending or issue
  row, or a folder now at that path are never overwritten ("Enregistrer une copie…" instead).
- **Comparer** (live files with two versions or more, except known binary families (image, audio/video, archive, PDF,
  executable, font); the content decides:
  a NUL byte is binary): the selected version against the current one, the current one against the one before it.
  Both are downloaded to a temp dir removed afterwards, then `diffLines` gives a unified diff with 3 lines of context.
  Limits (see `Restore.swift`): versions up to 5 MB; a changed region over 4,000 lines shows all removed, then all added.
- **Récupérer**: the sync protocol cannot read a removed node, so the item is first restored in place on the NAS
  through the DSM WebAPI (`Swiftology/DSM.swift`, see Ponytail cuts), unless `node(path)` already finds it there (an
  earlier try). DSM is reached on `https://<host>:5001`, pinned to the Drive certificate fingerprint (DSM serves
  the same one). The DSM account is asked once in a sheet (AutoFill content types: username, password, one-time
  code) and saved in the Keychain (service `ParalaX-Engineering.swiftology.dsm`) with the device token DSM returns,
  so later logins need no code; a refused saved login (password changed, token revoked) asks again. The restored
  file has a new file_id: it is found by path and downloaded, written with `renamex_np(RENAME_EXCL)` at the
  original path; parents are created only after the download succeeded. Refused when anything exists there. A
  deleted folder is restored on the NAS in one call, then its journaled files are downloaded one by one, with a
  progress line and a list of failures, then its empty folders are recreated if every file came back. Closing
  the window stops a folder recovery between two files. The engine then uploads the file over the NAS copy (a
  stale sync_id, 0x6003, overwritten: one extra identical version). After each action the window reloads the
  state DB and journal; a journaled removal whose path is back (a DB row, or on disk) is no longer listed.
- **Revenir au …** (right pane, for a live folder or the current one when nothing is selected): a date, then
  **Aperçu** reads `list_version` of every file below (one request per file, nothing written) and picks the newest
  version stored by then (`ctime`, when the NAS stored it; `mtime` is the file's own date). It lists the files to
  put back, the journaled items deleted since (to recover, through DSM), and the files with no version at that
  date (created since, or history expired: left alone, never deleted). **Appliquer** recovers first (it may ask for
  the DSM login, then runs again), then restores each file with the Restaurer cette version checks.
- File moves run off the main actor (the coordinator can wait for iCloud's file provider).
- **Enregistrer une copie…**: `NSSavePanel` (it asks before replacing), named `nom (version du 6 oct.).ext`, in the
  file's folder. Not offered for a deleted file (the NAS serves it only once restored in place).
- Nothing is written to the NAS and no journal line is written: the watcher backs the restored file up as a new
  version. Restores are logged with `os_log` (category `restore`).

### Unverified protocol points

- `list_version` item fields: `sync_id`, `mtime` (`{mtime: N}` or N), `file.size`, `client_id`.
- Whether `list_version` answers for a removed file (the timeline stays empty when it does not).
- Whether `query_server_info` has `keep_versions` / `keep_days` (the retention line stays hidden otherwise).

## Localization

- Source language French (`developmentRegion = fr`), English translation; macOS picks the language (per-app
  language setting included). The French literals in code are the keys.
- Catalog: `Swiftology/Localizable.xcstrings` (`sourceLanguage` `fr`), one `en` entry per key. SwiftUI literals
  (`Text`, `Button`, `Label`, `.help`, ...) are keys already; a helper that returns a UI `String` uses
  `String(localized: "...")`; a helper parameter that receives a literal is `LocalizedStringKey` or
  `LocalizedStringResource`. `Text(cond ? "a" : "b")` is verbatim: write `cond ? Text("a") : Text("b")`.
- Plurals: keys with exactly one count (`"\(n) fichiers"`, `%lld fichiers`) vary by plural in the catalog, for
  `fr` and `en` (`one`/`other`); a sentence with another count composes the counted phrase as a `%@`.
  Large counts keep digit grouping through `frNumber` (`%@`, no plural).
- `appLocale` (dates, numbers, sizes) follows the UI language (`Bundle.main.preferredLocalizations.first`), with the
  user's region when it is in that language (`fr-BE` stays `fr-BE`). Engine messages (`SwiftologyEngine` errors shown through `problem` or `\(error)`) are not localized.
- Services menu title: `NSMenuItem.default` in `SwiftologyInfo.plist` is French; English in
  `Swiftology/en.lproj/ServicesMenu.strings`.
- Tests run the host in French (`-AppleLanguages (fr)` in the scheme's Test action) and pass `fr_FR` to the
  date formatters; `LocalizationTests` checks representative keys resolve in the built `en.lproj` (the test host cannot read
  the source catalog: macOS asks before an app opens `~/Documents`).
- Missing keys: `xcodebuild -exportLocalizations -project Swiftology.xcodeproj -localizationPath <dir>
  -exportLanguage en` lists what the compiler extracts.

## About and window URLs

- **À propos de Swiftology** (the menu bar panel's "…" menu): `showAbout()`, the standard About panel (name, version,
  `NSHumanReadableCopyright`) with credits: licence, third-party components, the Synology trademark line, website and
  GitHub links.
- `swiftology://window/<id>` (`windowRoute`): `backups`, `journal`, `restore`, `issues`, `about`; other ids are ignored.

## Screenshots

`tools/capture-screenshots.sh` (the owner runs it; agents never do: it quits the installed app and moves windows)
builds the Debug app into tools/captures/.build, quits the installed Swiftology (same bundle id), launches the
Debug app with `-SwiftologyDemo -ApplePersistenceIgnoreState YES` (no window restored from the installed app's
saved state) in `SWIFTOLOGY_CAPTURE_LANG` (default `en`), opens each window with
`open -a <debug app> swiftology://window/<id>` (restore shots: `swiftology://restore?job=documents&path=Notes/Meeting%20notes.md`), sizes it to 1280x733 pt with System Events, waits for the owner to
set the scene, brings the app in front, then captures the region of its front standard window (`AXStandardWindow`, never the menu panel) as Accessibility reports it (a
sheet is part of its window; CGWindowList does not list Swiftology's windows; no window: the whole screen),
resized to 1728x990, plus `.webp` with `cwebp`. At the end it quits the demo and relaunches
the installed app. Shot names are the website's (`mac-01-menu` to `mac-05-versions-compare`). Output: the
git-ignored folder tools/captures.

Demo mode (`Swiftology/Demo.swift`, `#if DEBUG` only, launch argument `-SwiftologyDemo`, `Demo.model()`):
- Rebuilds `/Users/Shared/Swiftology Demo` at every launch (outside the home folder: no user name in the shots):
  `Support/` (jobs.json with job `documents`, server.json) and `Documents/` (made-up files, mtimes spread over
  weeks, a folder dated as its newest file; `.git/`, `node_modules/`, `.build/`, `.venv/`, `__pycache__/` for the Rules analysis).
- Session `alex` on `diskstation.local`, never saved: `saveSession` and `deleteSession` are no-ops,
  `driveFingerprint` throws, `Keychain.load()` is not called.
- The real engine backs the folder up into `DemoRemote` (in-memory `RemoteStore`, one instance for all runners).
- Restore window: `RestoreRemote.demo` gives every file four versions (sync_id 104 down to 101, 0/1/3/9 days
  older); older text versions come from `Demo.older` (fewer lines, "7 November" for "14 November" from age 2),
  so Compare shows a diff on `Notes/Meeting notes.md`. Recovery and DSM login do nothing.
- `forceICloud`: the Rules tab and `scanRules(job:inICloud:)` treat the folder as in iCloud Drive (job
  `icloudGuard: true`, so the guard marks folders inside the demo folder only).

AppModel seams the demo uses (tests use them too): the `remote:` init argument (the runners' `RemoteStore`),
`restoreRemote`, `saveSession`, `deleteSession`, `driveFingerprint`, `forceICloud` (`isInICloud(_:)`).

## Build and test

The gate commands are in `AGENTS.md`; the human version is `docs/dev/setup.md`.

- Toolchain: Xcode 27 (`LastUpgradeCheck = 2700`, `objectVersion = 90`), app in Swift 6 language mode, `SprotoKit`
  `swift-tools-version: 6.2`. Prefix `xcodebuild` and `swift test` with
  `DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer`: the Command Line Tools lack the Swift Testing macro
  plugin (`TestingMacros` not found).
- Signing: the `keychain-access-groups` entitlement needs a Mac App Development provisioning profile. Without one (or
  offline), add `CODE_SIGN_IDENTITY=- CODE_SIGNING_ALLOWED=NO`: the app then stores the session in the login keychain
  without an access group. Opening the project in Xcode once with the team signed in creates the profile.
- Result line: Swift Testing prints `Test run with N tests in M suites passed`.
- App tests (`SwiftologyTests`, hosted by the app) are offline: Keychain tests cover only encoding and decoding; login,
  restore and the NAS go through closures injected on `AppModel`. As a test host
  (`XCTestConfigurationFilePath` set) the app starts with an empty temp folder and no session, so no runner reaches the
  NAS. The host runs in French (`-AppleLanguages (fr)` in the scheme's Test action).
- `SprotoKit` tests: a fake Drive server on 127.0.0.1 (`ChannelTests.swift`) and an in-memory `RemoteStore`
  (`FakeRemote`, `SwiftologyEngineTests/Support.swift`). The protocol suites are serialized under the parent suite `All`
  (`CodecTests.swift`): one test measures peak memory while streaming 64 MiB.
- `swift test` failing CodeSign with "resource fork, Finder information, or similar detritus not allowed": the checkout
  is in an iCloud-synced folder; use `--scratch-path ~/Library/Caches/SprotoKit-build` (`SprotoKit/README.md`).
- Temp folders in tests: `/var/folders` is a symlink to `/private/var`; resolve paths before comparing them.
- A Debug build's job setup warns about a NAS folder outside the developer sandbox (`JobConfig.isTestSandbox`); Release
  builds do not.
- Agent workflow comes from the `paralax` plugin (`.claude/settings.json`); the commit hook rules are in
  `.claude/paralax.json`.

## Ponytail cuts

- Analysis reports real counters with an unknown total, without a fraction or ETA. Verification discovers hashes
  during planning, so it has no pre-counted total; add a pre-count only when the planner needs one.
- Rule suggestions are heuristics: known heavy folder names, or at least 2,000 files averaging below 64 KB for NAS;
  at least 5 GB logical size or a known heavy name for iCloud. Suggestions are outermost only, NAS grouped by name.
  Tune thresholds from real job trees; iCloud suggestions do not estimate provider quota or allocated disk space.
- iCloud downloads expose no byte progress, so their card stays indeterminate until the executor can report it.
- No storage bar in the footer and no auto-resume time in the pause card: no API for them yet.
- Exclusion presets are shown as always-on toggles: the engine always applies `JobConfig.presets`.
- Ignorer adds an escaped exact-path pattern; for a top-level item it matches that name anywhere (no anchored
  patterns in `Exclusions`), so the issue list asks first.
- Réessayer on one issue retries all of them (`JobRunner.retryIssues`); the issue list shows the attempt count,
  not a last-attempt date (the state DB has none).
- The synced file count loads every synced row (once per return to idle).
- Journal window: last 5000 lines as a table (action filter, path search), re-read every 5 s; no file watcher.
- The menu bar icon rotation may not animate inside a status item.
- NASBrowser keeps one Drive session per view for its lifetime; folder listings are paginated.
- Login reads the certificate fingerprint on a connection that sends nothing else, asks the user to trust it (first
  use, or shown next to the old one when it changed), and only then sends the password, pinned to that fingerprint
  (`Drive.login(fingerprint:)`).
- Restore: no "État au" point-in-time picker and no Corbeille entry in the sidebar: its NAS section shows
  **Supprimés** with the count of journaled removals, which turns on the Tous / Supprimés filter (a view filter on the
  current folder) at the job root; a NAS recycle-bin listing, `list_trash` / `list_removed`, is unverified.
  No Coup d'œil button (Quick Look of an old version needs a temp download first). One job in the sidebar. The Supprimés filter lists only items the engine removed (from the
  journal), not deletions made elsewhere. The deleted note gives no device or days left (unknown). One list: the
  items on the Mac (state DB) and, muted with a red Supprimé badge, the deleted ones; the sidebar tree holds the folders,
  deleted ones and those holding deleted items included. A restore over a file not backed up yet waits up to
  5 min for the runner (cancellable). The window shows Swiftology in the Dock while open.
- **Récupérer goes through DSM**: the sync protocol never serves a removed node (verified: `download` by id answers
  0x8001 "no such node" for every `max_id`, also with `download_removed`; `list_version` "access but no entry";
  `list_trash` returns only the view root; `batch_restore` 0x7000 "action must be invoked from local"). Verified DSM
  WebAPI calls (`entry.cgi`, `SYNO.API.Auth` login v6 with `session=SynologyDrive`, as Drive Admin Console does):
  - `SYNO.SynologyDrive.Node` v1 `list`: `target="@drives"`, `node_id` of the folder (`path` alone is ignored),
    `list_removed=true`, `ver_ctime_upper_bound=<unix s>`, `view_role=<user>`; items carry `is_removed`,
    `node_id`, `sync_id`, `permanent_id` (= the sync protocol's file_id).
  - `SYNO.SynologyDrive.Node.Restore` v1 `start`: `target`, `nodes=[{node_id, sync_id, permanent_id,
    ver_ctime_upper_bound, name, path, file_type, is_removed}]`, `copy_to=""`, `override=true`, `decrypt=[]`,
    `include_removed=true`, `view_role`; then `status` (`current`/`total`) until equal, then `finish`.
  - The restored file is live again at its path with a **new** file_id: look it up by path (`node`) to download it.
  - Unknown: whether a non-admin account may call these (the Admin Console needs admin; code 105 says so), and
    the DSM target of My Drive (view 1, "Drive" is a guess). DSM's HTTPS port is fixed at 5001.
- Restore: the version timeline fills the inspector height left by the actions (at least 160 pt) with a visible
  scroller, and its header shows the version count.
- Restore: one Drive session per restore window; the whole state DB is loaded once per window, and the whole journal
  is replayed on each load (about 5 s for 640k lines): keep the replay state with its byte offset if that weighs.
- Sauvegardes window: a removed folder is one row of the plan's list, its content counted but not listed; no
  Dupliquer, change of source or NAS "Ouvrir dans le Finder"; rule metrics and suggestions exist only after
  **Analyser** (view state, lost when the window closes); "Suspendre" in the confirmation sheet declines the plan
  and pauses. A picked top-level folder ("Clients/") matches that name at every depth (no anchored patterns).
- Runner stops and starts (job edit, Ignorer, login, logout, job removal) run one after another, and a restart
  starts the latest saved config.

## Build setup

- Dependencies: local package `SprotoKit` (engine + protocol) and remote package `ParalaXSwiftUI`
  (`https://github.com/ParalaXEngineering/ParalaXSwiftUI.git`, the public repo, from 1.2.0, app target only). `inDock()`, `StatusBar` (with its progress slot), `ModalButtonStyle` and `ParalaXTheme` come from it; `Components.swift` holds only what the package has no component for.
- Resolve from the CLI: `xcodebuild -resolvePackageDependencies -project Swiftology.xcodeproj -scheme Swiftology`.
  `Package.resolved` lives in `Swiftology.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/`.
- `Swiftology.xcconfig` (committed) is the project-level base configuration: it defaults `PRODUCT_BUNDLE_PREFIX`
  (`ParalaX-Engineering`) and `DEVELOPMENT_TEAM`, then `#include?` the gitignored `Local.xcconfig`
  (copy `Local.xcconfig.example`). Bundle ids are `$(PRODUCT_BUNDLE_PREFIX).swiftology[Tests]`; the UserDefaults domain follows
  the bundle id. The Keychain services and the entitlements' access group name `ParalaX-Engineering` whatever the
  prefix: do not change the prefix on the owner's machine, nor commit a change to them.
- Deployment target macOS 26.0, as `SprotoKit/Package.swift` (`.macOS(.v26)`): a lower app target fails with "module
  SwiftologyEngine has a minimum deployment target of macOS 26.0"; lowering it means changing SprotoKit's platforms first.
- UI: the restore status bar has no NAS usage bar (the model has no quota data); formatter helpers take `locale: Locale = appLocale` (see Localization). The version timeline stays a
  selectable `List` (keyboard and VoiceOver); the row content draws the tint, the system highlight may still show.
  The confirmation sheet footer keeps its actions visible: the folder name in "Suspendre <nom>" truncates first.
