# Swiftology — Architecture

Engine design, data on disk and protocol facts. App wiring, restore rules and known shortcuts: [app.md](app.md).

## 1. Goal and scope

- **iCloud** does the live sync between devices. It is the only engine that writes into the user's folders.
- **Swiftology** is a **one-way backup, Mac → Synology NAS**, over the Drive Server native protocol (port 6690). The NAS keeps the file history (Drive versioning).
- **Restore and history** live in the Swiftology app (restore window).

### Decisions
| Topic | Decision |
|---|---|
| Direction | Mac → NAS only. The Mac is the source of truth. |
| Local deletion | Deleted on the NAS too (goes to the NAS recycle bin, still in history). |
| iCloud-only files ("Optimize Mac Storage") | Downloaded to be backed up, then evicted again if they were evicted before. |
| Machines | One Mac per NAS folder. |
| Restore | Restore window, also opened from Finder (Services item) → restore a version in place or save a copy. |
| Minimum OS | macOS 26 |
| Distribution | Developer ID, notarized (the release procedure is a private doc) |

## 2. Components

```
┌──────────────────── Swiftology.app (not sandboxed, menu bar only) ────────────────────┐
│ UI (SwiftUI): MenuBarExtra · Sauvegardes · Restore · Journal · Problèmes · Login      │
│ AppModel: session, jobs, one JobRunner per enabled job                                │
│ Restore: RestoreModel + DSM client (deleted items)                                    │
└───────────────┬───────────────────────────────────────────────────────────────────────┘
┌───────────────▼──────── SwiftologyEngine (SprotoKit package) ─────────────────────────┐
│ JobRunner: Watcher (FSEvents) → Scanner → Planner (diff vs state DB) → Executor        │
│ StateDB · journal · ICloudGuard · RuleScan · RemoteStore (DriveRemote | fakes)         │
└───────────────┬───────────────────────────────────────────────────────────────────────┘
┌───────────────▼──────────────────────── SprotoKit ────────────────────────────────────┐
│ Channel: SwiftNIO + swift-nio-ssl (TLS added after encrypt_channel)                    │
│ PStream codec · MD4 (CMD4, C) · Drive API (port of tools/sproto.py)                    │
└───────────────────────────────────────────────────────────────────────────────────────┘
```

The app opens restore from Finder through a Services menu item (`NSServices` in `SwiftologyInfo.plist`; app.md, Restore). There is no Finder extension and no Finder badge.

### Why a classic engine, not File Provider
File Provider domains live in `~/Library/CloudStorage/…`, cannot sit on an existing folder and cannot be nested in iCloud. Backing up iCloud folders in place therefore needs our own engine: FSEvents to detect changes, our own state database, our own queue.

### Runner progress

`JobStatus` keeps `phaseStartedAt` and `lastActivityAt`, per-pass `examined`, `foldersRead`, `compared`,
`differences`, `verified`/`verifiedBytes`, `actionTotals`/`actionsDone` (successful actions only), and
`overwritesTotal`/`overwritesDone` (uploads over an existing version). `verifying` is a count-only phase while the
planner hashes same-size files with changed metadata. The latest analysis stage owns its count; planning replaces
initial NAS comparison counts. Producer callbacks carry count and relative path, throttled to 250 ms plus exact
final reports. Connection backoff reports `nextRetryAt`/`retryAttempts`, cleared online; `retryNow()` kicks that
wait and requests the normal issue retry/full re-plan. It does not bypass pause, login or confirmation.
`pendingRetries` counts pending DB rows independently of the plan queue, including after restart. Login reasons
persist across scans until resume; reconnect fields clear when preparation stops for login or a terminal error.

`RuleScan.swift` measures rule matches and suggestions in one cancellable metadata walk, without following
symlinks, hashing files, marking iCloud attributes or touching the NAS. Suggested patterns escape glob characters;
NAS totals include every outermost subtree matched by the basename rule. See app.md for its result API and limits.

## 3. Data on disk

Nothing is ever written inside a synced folder, except restores (by the user) and the iCloud guard's
`com.apple.fileprovider.ignore#P` attribute (metadata only, `ICloudGuard`).

```
~/Library/Application Support/Swiftology/
  jobs/<job-id>/state.sqlite     base state per file (see §4)
  jobs/<job-id>/journal.jsonl    every NAS-side change, for recovery and audit
```

`jobs.json`, `server.json` and the Keychain items: app.md, Where data lives.

Temp files (restore downloads) go to `FileManager.url(for: .itemReplacementDirectory, appropriateFor: target)`: same volume as the target, outside the tree, so the final `rename` is atomic.

## 4. State database (`state.sqlite`)

```sql
CREATE TABLE item (
  path        TEXT PRIMARY KEY,   -- relative to the job root, NFC
  kind        TEXT NOT NULL,      -- file | dir | symlink
  inode       INTEGER,            -- rename detection
  size        INTEGER,
  mtime_ns    INTEGER,
  md4         TEXT,               -- content hash, = NAS file_hash
  file_id     TEXT,               -- NAS id
  sync_id     INTEGER,            -- NAS version we last wrote
  state       TEXT NOT NULL,      -- synced | pending | issue | excluded
  issue_kind  TEXT,               -- permission | name | too_large | icloud | server | ...
  issue_msg   TEXT,
  attempts    INTEGER DEFAULT 0,
  retry_at    INTEGER
);
CREATE TABLE meta (key TEXT PRIMARY KEY, value TEXT);  -- job config hash, last full scan, server cursor
```

## 5. Sync engine (one job)

### 5.1 Detecting changes
- **FSEvents** stream on the job root with file-level events. Events are hints: the Planner always re-reads the file state (`lstat`) before acting.
- **Full scan** on start, after wake, after FSEvents reports `MustScanSubDirs`/dropped events, and every 24 h. A scan compares `(size, mtime_ns, inode)` with the DB; a hash is computed only when those differ.
- **Exclusions** (gitignore-style per job: `JobConfig.presets`, that is `ICloudGuard.presets` plus `.DS_Store` and `*.icloud`, then the job's own patterns; `effectivePresets` drops `.git/` when `backupGit` is on) are applied before anything else; excluded items get `state=excluded`.

### 5.2 Planning
For each changed path, compare local with the DB base:

| Local vs base | Action on the NAS |
|---|---|
| new file | `upload` (sync_id 0) |
| content changed (md4 differs) | `upload` with base `sync_id` |
| only mtime changed, md4 same | update DB, no transfer |
| missing locally, same inode at a new path | `rename` (keeps `file_id` and history) |
| missing locally | `remove` |
| new dir | `upload is_dir` (mkdir) |
| symlink | none: recorded, never sent (§5.6) |

Uploads use `conflict_policy: overwrite_client`. If the NAS answers `0x6003` (someone changed the NAS copy), the Mac still wins: refresh the node, re-upload on top of its current `sync_id`. The NAS version that was replaced stays in history, and the event is logged as a warning (it should not happen with one Mac per folder).

### 5.3 Safety threshold
Before executing a plan that **deletes or overwrites more than N items** (default 500, per job), the queue pauses and the UI shows a summary: counts per action, sample paths, "Vérifier / Continuer". Typical trigger: iCloud sign-out removing Desktop & Documents, a branch switch in a big repo, a restore from backup.

### 5.4 Queue and errors
- One queue per job, ordered: dirs first, then files by size (small first, so most files are safe quickly), deletes last.
- Every failure is classified:

| Class | Examples | Behaviour |
|---|---|---|
| connection | socket closed, TLS error, timeout | pause the whole queue, reconnect with backoff; items are **not** marked failed |
| temporary | `0x8004` throttle, NAS busy, file busy locally | retry the item with exponential backoff (5 s → 10 min cap), queue continues |
| permanent | unreadable file (EACCES), name invalid on NAS, quota | `state=issue`, shown in UI, no retry until the file changes or the user retries |
| auth | `0x4001/0x4002/0x4003` | pause queue, ask the user to log in again |

No single file can block the queue. Read-only files (`0400`) are only read, never a problem.

### 5.5 iCloud-only files
- Detected with `URLResourceValues.ubiquitousItemDownloadingStatus != .current`.
- `FileManager.startDownloadingUbiquitousItem(at:)`, wait (with timeout) for `.current`, hash, upload.
- If the file was evicted before, call `evictUbiquitousItem(at:)` after the upload to give the space back.
- Download failures → `issue_kind=icloud`, retried later.

### 5.6 Symlinks
Never followed and never sent: the planner records them (`state=excluded`, reason `symlink`). A folder replaced by a symlink keeps its NAS copy. Uploading links waits on the protocol's symlink format (§13).

### 5.7 Rebuilding a lost database
Bulk, not file by file: list the NAS job folder once (`list`, paginated, recursive), scan the disk once, match by path + size + mtime, hash only the mismatches. Explicit mode: **"Le Mac fait foi"** (`rebuild`): anything on the NAS that is not on the Mac is listed and deleted only after the safety threshold confirmation.

New jobs select `keepNASOnly` or `mirrorMac` for first sync. Both make the Mac win
same-path conflicts; only the latter adopts NAS-only rows for removal. Adoption and its persistent marker are
transactional and precede planning, so initial destructive actions use the normal safety checks. New app jobs are
saved stopped, then configured and enabled per job. A job JSON without these keys decodes to `keepNASOnly`, enabled. See `app.md`.

### 5.8 Compare local vs NAS
Same machinery as the rebuild, read-only on the NAS (`compare(job:remote:)`): lists "only on Mac", "only on NAS", "different". Command line only: `swiftology-engine compare` (§11).

## 6. Connection

- One `DriveRemote` (one connection) per job; the restore window and the NAS browser each open their own `Drive`. The connection: TCP 6690 → `encrypt_channel` (SCMD `0x16`) → TLS (pinned SHA-256, trust on first use) → `connect` (SCMD `0x0e`).
- A connection error pauses the job's queue and reconnects with backoff (`JobStatus.nextRetryAt`, `retryNow()`); items are not marked failed.

## 7. Restore

1. The restore window opens from the menu, from `swiftology://restore?job=<id>&path=<rel>`, or from the Services item on a file (app.md, Restore).
2. The restore window shows `list_version` for that file (or the folder content, including deleted items).
3. **Restaurer cette version**: confirmation sheet → `download` with `target_sync_id` into the replacement directory → MD4 check → `FileManager.replaceItemAt` on the original, under `NSFileCoordinator` so iCloud sees a normal edit. The Watcher then backs it up as the newest version.
4. **Enregistrer une copie…**: same download, written to the `NSSavePanel` destination or next to the original as `nom (version du <date>).ext`.
5. **Récupérer** (deleted item): restored on the NAS through the DSM WebAPI first, then as 3 (app.md, Restore).

Restore is the only time Swiftology writes into a synced folder, and it is always user-initiated.

## 8. Status and logging

- `JobRunner` publishes `JobStatus` (§2, Runner progress), consumed by the menu bar and the Sauvegardes window.
- Logs: `os_log` (subsystem `ParalaX-Engineering.swiftology`) + one JSONL line per NAS change in `journal.jsonl`. No per-file debug output by default.

## 9. Protocol facts (verified on Drive Server 4.0.3-17892, DSM 7.4)

Proven by `tools/sproto.py scenarios` and the `sproto-scenarios` target. Corrections to the [community spec](https://gist.github.com/m1guelpf/f807fea7d64b461cff455de71d76c9b2) in bold.

| Topic | Fact |
|---|---|
| Framing | 8-byte header (`0x25521814`, `0x46`, SCMD, len 0) + PStream; responses may omit the header |
| Client version | **Must equal the installed client daemon: `4.0.3-17892`**, else `0x5001` |
| OTP | **`0x1008` "Requires OTP"** (not `0x100D`) |
| Views | **`list_team_folder` needs `limit > 0`**; home is view 1 |
| Hash | **MD4** of the content |
| mtime | **`mtime: {mtime: N}`**; a bare int is stored as 0 |
| Upload | `upload`, `file_type: "file"`, whole content inline; resumable upload unusable (stores truncated files) |
| Download | **needs `sync_id: 0` + `file: {offset: 0}`**, else `refer=1` and no data; `file.offset` ignored; `target_sync_id` for old versions |
| Throttle | repeated download → `0x8004`, retry after a delay |
| Mkdir | `upload` with `is_dir: true, file_type: "dir"` |
| Rename / move | **`rename` with `src_path`, `dst_path`**; keeps `file_id` |
| Delete | **`remove`** (recursive for dirs); `batch_remove` is server-local only |
| Conflicts | `overwrite_client` + stale `sync_id` → `0x6003`; `compare_mtime` lets newer mtime win |
| Events | `pull_event`: compacted, `type` = modify / move / remove, one event for a removed dir |
| Long poll | `timeout ≥ 30`, needs `profile_digest`, wakes per view |
| Versions | `list_version` (SCMD `0x1c`), newest first |
| Names | stored NFC |

`long_poll` and `pull_event` are implemented in `Drive` but unused: the backup is driven by local changes.

## 10. Xcode project

| Item | Value |
|---|---|
| Project | `Swiftology.xcodeproj` at the repo root, filesystem-synchronized groups |
| App target | `Swiftology`, SwiftUI, Swift 6, macOS 26, not sandboxed (`ENABLE_APP_SANDBOX = NO`), Hardened Runtime, `LSUIElement` (menu bar only) |
| Bundle id / team | `$(PRODUCT_BUNDLE_PREFIX).swiftology`, from `Swiftology.xcconfig` (app.md, Build setup) |
| Keychain Sharing | `$(AppIdentifierPrefix)ParalaX-Engineering.swiftology` (`Swiftology/Swiftology.entitlements`) |
| Packages | local `SprotoKit/` (`swift-nio`, `swift-nio-ssl`); remote `ParalaXSwiftUI` (app target only) |
| Login item | `SMAppService.mainApp` |

## 11. Command-line tools

- `swiftology-engine` (`SprotoKit/Sources/swiftology-engine/main.swift`): one job from a JSON file, headless: `run`, `scan` (no network), `compare` (read-only). `run` and `compare` refuse a NAS folder outside the developer sandbox unless `--allow-any-view` (AGENTS.md hard rule 1).
- `sproto-scenarios`: the protocol scenarios against the NAS, in the sandbox.
- Both use the Keychain session `swiftology-dev` saved by `python3 tools/sproto.py login`. Usage: `SprotoKit/README.md`.

## 12. Risks

- **Undocumented protocol**: a Drive Server update can change behaviour or reject the pinned client version. Mitigation: run the scenarios before updating the NAS; the version is checked at connect with a clear error.
- **Data loss on the NAS**: a planner bug could delete files. Mitigations: deletion threshold, journal, NAS versioning and recycle bin, the developer sandbox.
- **iCloud interplay**: downloading evicted files for backup costs disk and bandwidth on the first run; evicting afterwards can race the user opening the file (`Executor.evictIfUnchanged`).
- **MD4 cost**: a first backup hashes every file once, in C, in the background, with progress.

## 13. Unverified

- Recycle bin and deleted listing actions (`list_trash`, `list_removed`).
- Symlink upload format on the protocol.
- Retention policy (30 days / 32 versions): read from the server (`keep_versions`, `keep_days`) when present, never hard-coded.
