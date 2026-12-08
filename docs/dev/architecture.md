# Architecture

Swiftology is one Swift package (`SprotoKit`) plus a thin menu bar app. The package holds everything that talks to the
NAS and everything that decides what to back up; the app holds the SwiftUI windows, the Keychain, restore and the DSM
client. The `swiftology-engine` CLI is a second client of the same engine. The precise specification is the AI
reference: [architecture](../ai-reference/architecture.md) (engine design, protocol facts) and
[app](../ai-reference/app.md) (app wiring, restore rules, known shortcuts).

## Why its own engine

Apple's File Provider framework only serves folders it owns under `~/Library/CloudStorage`: it cannot sit on an existing
folder, nor inside iCloud Drive. Backing up a folder where it is, iCloud Drive included, needs a classic engine: watch
the files, remember what was sent, queue the differences. iCloud stays the only thing that syncs those folders between
devices; Swiftology only reads them.

## Modules

```mermaid
flowchart TD
    App[Swiftology app - SwiftUI, AppModel, restore, DSM]
    CLI[swiftology-engine CLI]
    Scen[sproto-scenarios]
    Engine[SwiftologyEngine - one backup job]
    Proto[SprotoKit - Drive protocol client]
    MD4[CMD4 - MD4 in C]
    UI[ParalaXSwiftUI]
    App --> Engine
    App --> Proto
    App --> UI
    CLI --> Engine
    Scen --> Proto
    Scen --> Engine
    Engine --> Proto
    Proto --> MD4
```

An arrow means "depends on". The engine reaches the NAS only through the `RemoteStore` protocol (`Remote.swift`):
`DriveRemote` implements it over SprotoKit, and the tests and the demo mode use in-memory stand-ins.

| Module (target) | Owns |
|---|---|
| `CMD4` | MD4 in C: the content hash Drive uses (`file_hash`). |
| `SprotoKit` | The Drive protocol: the PStream codec (`PStream.swift`), the TLS connection (`Channel.swift`, SwiftNIO, certificate pinned by SHA-256), the Drive calls (`Drive.swift`: login, list, upload, download, rename, remove, versions). |
| `SwiftologyEngine` | One backup job, headless: config and exclusions (`Config.swift`), scanner, FSEvents watcher, planner, executor, state database, journal, `JobRunner`, the iCloud guard and the rule analysis. |
| `swiftology-engine` | CLI over the engine: `scan` (no network), `compare` (read-only), `run`. |
| `sproto-scenarios` | The protocol scenarios, run against a NAS in the developer sandbox. |
| App (`Swiftology/`) | `AppModel` (the one model: session, jobs, one `JobRunner` per enabled job), the menu bar and windows, `Restore.swift` (restore data and actions), `DSM.swift` (recovery of deleted items), `Keychain.swift`. |

## A backup pass

```mermaid
flowchart LR
    F[Job folder] -->|FSEvents hints| W[Watcher]
    W --> S[Scanner - lstat]
    S --> P[Planner]
    DB[(state.sqlite)] <--> P
    P --> T{Over the threshold?}
    T -->|no| X[Executor]
    T -->|yes, user confirms| X
    X -->|port 6690| NAS[(Drive team folder)]
    X --> DB
    X --> J[journal.jsonl]
```

1. **Detect.** A full scan at start, after wake, when FSEvents drops events, and every 24 h; in between, FSEvents hints
   batched for 2 s. Hints are only hints: the scanner re-reads each path (`lstat`, symlinks never followed).
2. **Plan.** The planner compares each item with its row in `state.sqlite` (size, mtime, inode); MD4 is computed only
   when those differ. The result is a list of `mkdir`, `upload`, `rename` (same inode at a new path: the NAS file keeps
   its history) and `remove`, ordered folders first, small files first, removals last.
3. **Confirm.** A plan that removes or overwrites more than the job's threshold (500 by default) waits for the user.
4. **Execute.** One action at a time. Failures are classified: connection (pause the queue, reconnect with backoff),
   temporary (retry the item with backoff up to 10 min), permanent (an issue shown to the user), auth (ask for login).
   No single file blocks the queue.
5. **Record.** Each NAS change updates the item's row and appends a line to `journal.jsonl` (file id, sync id, kind,
   size), which the Journal window and the recovery of deleted items read.

Uploads always win on the NAS (`overwrite_client`): if someone changed the NAS copy, the Mac copy goes on top, and the
replaced version stays in Drive's history. iCloud-only files are downloaded to be backed up, then evicted again.

## Restore

The restore window (`RestoreView`, `RestoreModel` in `Restore.swift`) reads the folder tree from the job's state database
(offline), deleted items from the journal, and versions from the NAS (`list_version`). Every write is user-initiated,
confirmed, and lands inside the job's local folder only:

| Action | How |
|---|---|
| Restore a version | Download that version to a replacement folder on the same volume, check its MD4, replace the file under `NSFileCoordinator`. Refused unless the file on disk is the backed-up one. |
| Save a copy | Same download, written where the save panel says. |
| Compare | Two text versions downloaded to a temp folder, shown as a diff (up to 5 MB). |
| Recover a deleted item | The sync protocol never serves a removed node, so the item is first restored on the NAS through the DSM WebAPI (port 5001, same pinned certificate), then downloaded. |
| Revert a folder to a date | For each file below, the newest version stored by then; deleted items are recovered first. |

Restore never writes to the NAS itself: the watcher sees the restored file and backs it up as a new version.

## Data on disk

| What | Where |
|---|---|
| NAS session, DSM login | Keychain |
| Backups and their rules | `~/Library/Application Support/Swiftology/jobs.json` |
| Per-backup state and journal | `~/Library/Application Support/Swiftology/jobs/<id>/state.sqlite`, `journal.jsonl` |

Nothing is written inside a backed-up folder except a restore the user asks for, and the iCloud guard's
`com.apple.fileprovider.ignore#P` attribute on the folders the job's rules keep out of iCloud (metadata only).

## Safety invariants

These hold everywhere; a change that touches them needs a test that shows the new behaviour is safe.

- The Mac is the source of truth: the engine never writes NAS-only content to the Mac.
- Every NAS write stays under the job's NAS folder; the engine refuses to remove that folder itself.
- Removals and overwrites above the threshold wait for the user's confirmation.
- Restore targets are checked after resolving every symlink: `..`, absolute paths and links leading out are refused.
- Developer tools write only inside the developer sandbox ([development](development.md#trying-a-change-on-a-nas)).

## The protocol

Drive's sync protocol is undocumented. SprotoKit follows a community description, corrected by tests against Drive
Server 4.0.3-17892 on DSM 7.4; the verified facts are in the AI reference,
[architecture section 9](../ai-reference/architecture.md#9-protocol-facts-verified-on-drive-server-403-17892-dsm-74).
The client announces the version of the installed Drive client daemon (`Protocol.swift`): a Drive Server update can
refuse it or change behaviour, so the scenarios run before every NAS update.
