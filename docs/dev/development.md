# Development

How to test a change, how to try it against a NAS without risking data, the traps that cost the most time, and where to
start reading the code. Build commands are in [setup](setup.md#build-and-run).

## Tests to run

| Tests | Where | How |
|---|---|---|
| Protocol tests | `SprotoKit/Tests/SprotoKitTests/` | `swift test --package-path SprotoKit`, narrowed with `--filter <Suite>`. A fake Drive server runs inside the test process on 127.0.0.1. |
| Engine tests | `SprotoKit/Tests/SwiftologyEngineTests/` | Same command. An in-memory NAS, a temporary folder and FSEvents; no network. |
| App tests | `SwiftologyTests/` | `xcodebuild ... test` (setup). Hosted by the app, in French; NAS calls are closures injected on `AppModel`. |

The suites use Swift Testing: read the line `Test run with N tests in M suites passed`, not XCTest's `Executed 0 tests`.
The protocol suites run one at a time (parent suite `All` in `CodecTests.swift` is serialized) because one test
measures peak memory while streaming 64 MiB.

What a change needs:

- Every behaviour change adds the smallest test that fails without it, next to the module that does the work: the
  engine's tests for planning, execution and state; the app's for what `AppModel`, `Format.swift` or restore decide.
- Tests stay offline: no NAS, no Keychain, no real Application Support folder. Use the `RemoteStore` fakes in
  `SwiftologyEngineTests/Support.swift`, the fake server in `ChannelTests.swift`, and the closures on `AppModel`
  (`remote:`, `restoreRemote`, `saveSession`, `driveFingerprint`).
- A change to deletions, overwrites, the threshold or restore targets adds a test that shows the data stays safe.
- A new UI string is French in code with its English entry in `Swiftology/Localizable.xcstrings`.

## Trying a change on a NAS

The tests cannot cover the real protocol or DSM: try those by hand, on a NAS of your own, in a folder made for it.

The developer tools write only inside the **developer sandbox**: an absolute folder `SWIFTOLOGY_TEST_FOLDER` on the
Drive view `SWIFTOLOGY_TEST_VIEW` (defaults: view 4, `/test`, the maintainers' sandbox). Any other write is refused.
Point both at an empty folder of your own:

```sh
export SWIFTOLOGY_TEST_VIEW=4 SWIFTOLOGY_TEST_FOLDER=/swiftology-dev   # your view id and folder
python3 tools/sproto.py login nas.local     # once: user, password, code; Keychain item swiftology-dev
python3 tools/sproto.py find-test           # lists a folder named "test" at the root of each view (find the view id)
```

Then, from `SprotoKit/`:

```sh
swift run sproto-scenarios all              # lifecycle, large, events, conflicts, stream; each in its own folder
swift run swiftology-engine scan job.json   # what would be done; no network
swift run swiftology-engine compare job.json
swift run swiftology-engine run job.json    # back up, then keep watching
```

A job file needs `id`, `localRoot`, `viewId` and `remoteRoot` (inside the sandbox); see `SprotoKit/README.md`. `run` and
`compare` refuse a folder outside the sandbox unless given `--allow-any-view`. `SPROTO_DEBUG=1` hex-dumps the traffic.

In the app, a Debug build's job setup warns about a NAS folder outside the sandbox. Back up a scratch folder, delete more
files than the threshold to see the confirmation, then try the restores: an old version, a deleted file, a deleted folder,
**Revenir au …** on a folder. `open 'swiftology://restore?job=<id>&path=<rel>'` opens the restore window on an item.

## Demo mode

A Debug build started with `-SwiftologyDemo` (`Swiftology/Demo.swift`) shows a made-up backup of
`/Users/Shared/Swiftology Demo` into an in-memory NAS: no Keychain, no network, no real settings. It feeds the website
screenshots (`tools/capture-screenshots.sh`, run by the maintainer) and is a quick way to look at the windows. Quit an
installed Swiftology before starting it.

## Releases

Releases are made by the maintainer: the version is bumped, the Release app is built, signed with Developer ID and
notarized, and a zip is published on the GitHub releases page with that version's notes. Contributors do not touch
version numbers.

## Pitfalls

| Trap | Avoid it by |
|---|---|
| `TestingMacros` not found, or `no such module 'Testing'` | Run with `DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer`. |
| `swift test` fails CodeSign: "resource fork, Finder information, or similar detritus not allowed" | The checkout is in an iCloud-synced folder: `--scratch-path ~/Library/Caches/SprotoKit-build` ([setup](setup.md#test-prerequisites)). |
| The app build fails on provisioning | Build unsigned (`CODE_SIGN_IDENTITY=- CODE_SIGNING_ALLOWED=NO`) or set your team in `Local.xcconfig`. |
| A text shows in French in the English UI | `Text(cond ? "a" : "b")` is verbatim: write `cond ? Text("a") : Text("b")`; a helper returning a UI `String` uses `String(localized:)`. |
| Two Swiftology processes run | Never run a Debug build next to an installed copy: both engines would back up the same jobs. |
| Login fails with `0x5001` after a NAS update | Drive Server rejected the announced client version (`Protocol.swift`): run the scenarios and update the version. |
| `0x8004` during a test on the NAS | Drive throttles repeated downloads: wait and retry (the client does). |
| A sheet closes by itself | A sheet on a `MenuBarExtra` window closes with the menu: use a separate window. |
| Paths compare unequal in tests | macOS temporary folders are symlinks (`/var` to `/private/var`): resolve them first. |

## Where to start reading

| To understand | Start at |
|---|---|
| The rules, layout and hard rules | [AGENTS.md](../../AGENTS.md) |
| Engine design and protocol facts | [architecture (AI doc)](../ai-reference/architecture.md) |
| App wiring, restore rules, known shortcuts | [app (AI doc)](../ai-reference/app.md) |
| One backup job | `SprotoKit/Sources/SwiftologyEngine/JobRunner.swift`, `Planner.swift`, `Executor.swift` |
| State and journal | `SprotoKit/Sources/SwiftologyEngine/StateDB.swift` |
| The NAS seen by the engine | `SprotoKit/Sources/SwiftologyEngine/Remote.swift` |
| The protocol | `SprotoKit/Sources/SprotoKit/Drive.swift`, `Channel.swift`, `PStream.swift` |
| The app model | `Swiftology/AppModel.swift`, `Swiftology/SwiftologyApp.swift` |
| Restore and recovery | `Swiftology/Restore.swift`, `Swiftology/DSM.swift` |
| The UI design | [ui-spec (AI doc)](../ai-reference/ui-spec.md) |
