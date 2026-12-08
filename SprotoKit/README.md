# SprotoKit

Swift client for the Synology Drive Server native protocol (TCP 6690), ported from `../tools/sproto.py`,
the spike verified against Drive Server 4.0.3-17892 on DSM 7.4. Used by the Swiftology app (see
`../docs/ai-reference/architecture.md`).

- `CMD4`: MD4 in C (Drive's content hash).
- `SprotoKit`: PStream codec (`PValue`, `PReader`), `Channel` (SwiftNIO, TLS added after
  `encrypt_channel`, pinned SHA-256), `Drive` (login, list, upload, download, rename, remove,
  versions, events, long poll, with sproto.py's retry policy).
- `sproto-scenarios`: the sproto.py scenarios, run against the NAS.
- `SwiftologyEngine`: the one-job backup engine, headless (architecture sections 3 to 6 and 8): exclusions,
  state DB (system SQLite), scanner, FSEvents watcher, planner, executor, `JobRunner`, compare and rebuild.
  It talks to the NAS only through the `RemoteStore` protocol (`DriveRemote` over SprotoKit; the tests use
  an in-memory fake).
- `swiftology-engine`: CLI over SwiftologyEngine (see below).

`Channel` is a plain NIO channel, not an `NIOAsyncChannel` (its long-lived `inbound`/`outbound` accessors are
deprecated in favour of the scoped `executeThenClose`, which does not fit a connection object). It runs with
`autoRead` off: a small handler (`Pull`) reads the socket only while `PReader` waits for bytes, so a slow reader
leaves data in the kernel and TCP holds the server back; memory stays bounded by one read whatever the body size.
Writes await `writeAndFlush` per 1 MiB chunk. `ChannelTests.slowReaderHoldsBackServer` checks this.

## Build and test

```sh
swift build
swift test
```

The tests use no network beyond 127.0.0.1 (a fake server inside the test process). `SwiftologyEngineTests`
use no network at all; they need FSEvents (the watcher and JobRunner tests write to a temp folder).

If `swift test` fails with `CodeSign ... resource fork, Finder information, or similar detritus not
allowed`, the iCloud file provider has tagged the bundles in `.build` (this folder is under
`~/Documents`). Build outside the synced tree instead:

```sh
swift test --scratch-path ~/Library/Caches/SprotoKit-build
```

Or, once, point `.build` there so plain `swift build && swift test` works (`.build/` is gitignored):

```sh
rm -rf .build && mkdir -p ~/Library/Caches/SprotoKit-build && ln -s ~/Library/Caches/SprotoKit-build .build
```

The suites run one at a time (parent suite `All` is serialized) because the 64 MiB streaming test measures
process-wide peak memory. `DriveTests.retriesOnLostConnection` takes 5 s (Drive's retry wait).

## Scenarios (against the NAS)

They read the session saved by `python3 ../tools/sproto.py login` (Keychain item `swiftology-dev`)
and only write inside the developer sandbox; any other write is refused. The sandbox is
`SWIFTOLOGY_TEST_VIEW` (a view id) and `SWIFTOLOGY_TEST_FOLDER` (an absolute folder on it), default view 4
`/test`: point them at an empty folder made for this. Each scenario works in its own
`<folder>/relais-<name>-<time>` folder and removes it afterwards. The CLI's `run` and `compare` use the same
sandbox unless `--allow-any-view` is given.

```sh
swift run sproto-scenarios lifecycle      # or: large, events, conflicts, stream; several at once is fine
swift run sproto-scenarios all            # all five (tools/sproto.py has the first four)
swift run sproto-scenarios selftest       # codec and MD4 checks, no network
SPROTO_DEBUG=1 swift run sproto-scenarios lifecycle   # hex-dump the traffic
```

## swiftology-engine (one job, headless)

A job is a JSON file. Only `id`, `localRoot`, `viewId` and `remoteRoot` are required:

```json
{
  "id": "swiftology-test",
  "localRoot": "~/Documents/swiftology-test",
  "viewId": 4,
  "remoteRoot": "/test/relais-job",
  "exclusions": ["*.tmp", "build/"],
  "downloadICloudFiles": true,
  "deletionThreshold": 500,
  "firstSyncPolicy": "keepNASOnly"
}
```

```sh
swift run swiftology-engine scan job.json            # what the planner would do against the state DB; no network
swift run swiftology-engine compare job.json         # only on Mac / only on NAS / different; read-only on the NAS
swift run swiftology-engine run job.json             # initial sync, then watch; Ctrl-C stops after the current request
swift run swiftology-engine run job.json --yes       # also apply a plan over the deletion threshold
```

- `run` and `compare` refuse a folder outside the developer sandbox unless `--allow-any-view` is given. `DriveRemote` also refuses any write outside the job's `remoteRoot`.
- State lives in `~/Library/Application Support/Swiftology/jobs/<id>/` (`state.sqlite`, `journal.jsonl`, one
  JSON line per NAS change); `--state-dir DIR` puts it elsewhere.
- A plan that removes or overwrites more than `deletionThreshold` NAS items is printed and not applied
  (exit 2) unless `--yes` is given. The count adds up over the plans of the last 10 minutes, and any removal
  needs a confirmation after the job folder was replaced by another one (new inode).
- First sync adopts the existing NAS copy **before** planning, so overwrites count toward the threshold.
  `keepNASOnly` (default when the JSON has no `firstSyncPolicy`) keeps NAS-only files; `mirrorMac` removes them through the normal
  safety confirmation. Both make the Mac win same-path conflicts. Excluded/unreadable subtrees are protected.
  An interrupted or declined first sync resumes from its saved state; this choice does not continually remove
  files another NAS writer adds later. The app saves new jobs stopped (`enabled: false`); CLI `run` also honors it.
- Listings fetch all pages. Generated-folder NAS exclusions include `.build`, DerivedData, environments/caches
  and Synology working folders. Use `backupGit: true` to preserve Git metadata on the NAS.
- A folder that cannot be listed (permissions, iCloud) becomes a `permission`/`read` issue and nothing below
  it is removed on the NAS. A missing job folder stops planning (state `rootMissing`).
- The session comes from the same Keychain item as the scenarios (`python3 ../tools/sproto.py login`).
- Logs: `log stream --predicate 'subsystem == "ParalaX-Engineering.swiftology"'`.
