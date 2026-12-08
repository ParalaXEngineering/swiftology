# Setup

How to get a working build of the app, the package and the command-line tools on a developer Mac, and what
configuration and secrets a developer needs.

## Requirements

| Need | Detail |
|---|---|
| Machine | A Mac on Apple silicon with macOS 26. There is no iOS, Windows or Linux build. |
| Xcode | Xcode 27 (`LastUpgradeCheck = 2700`, `objectVersion = 90`); the app builds in Swift 6 language mode, `SprotoKit` declares `swift-tools-version: 6.2`. Prefix every Swift or Xcode command with `DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer`: the Command Line Tools alone lack the Swift Testing macro plugin. |
| Python 3 | Only for `tools/sproto.py` (protocol research) and the repo tools. No third-party module; nothing is installed system-wide. |
| A Synology NAS | Only to try changes by hand: DSM 7 with Synology Drive Server 4, and an empty test folder of your own (see [development](development.md#trying-a-change-on-a-nas)). The automated tests never need one. |

## Repository layout

| Folder | Holds |
|---|---|
| `Swiftology/` | The app: SwiftUI views, `AppModel`, Keychain, restore, the DSM client, the String Catalog. |
| `SwiftologyTests/` | App tests (Swift Testing, hosted by the app, offline). |
| `Swiftology.xcodeproj` | The app project; folder membership is filesystem-synchronized, so new files are picked up. |
| `SprotoKit/` | The Swift package: `CMD4`, `SprotoKit`, `SwiftologyEngine`, the `swiftology-engine` and `sproto-scenarios` tools, and their tests. |
| `tools/` | `sproto.py` (protocol research script), `capture-screenshots.sh` (website screenshots, maintainer only). |
| `docs/` | `ai-reference/` (precise specs), `dev/` (this manual), `user/` (user help). |

## Dependencies

| Package | Used by | Pinned in |
|---|---|---|
| [ParalaXSwiftUI](https://github.com/ParalaXEngineering/ParalaXSwiftUI) (MPL-2.0, from 1.2.0) | the app target only: status bar, modal buttons, theme tokens, `inDock()` | `Swiftology.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved` |
| `swift-nio`, `swift-nio-ssl` (Apache-2.0) | `SprotoKit` (connection and TLS) | `SprotoKit/Package.resolved` |

Xcode fetches them over HTTPS. A new dependency needs the maintainer's approval and an entry in `THIRD-PARTY-NOTICES.md`.

## Build and run

From the repository root:

```sh
# Package tests (protocol and engine)
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer swift test --package-path SprotoKit

# App build and tests, unsigned
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer xcodebuild -project Swiftology.xcodeproj -scheme Swiftology \
  -destination 'platform=macOS' test CODE_SIGN_IDENTITY=- CODE_SIGNING_ALLOWED=NO
```

Both must pass before a commit. The Swift Testing result line reads `Test run with N tests in M suites passed`.

### Signing

The app uses the Keychain sharing entitlement (`keychain-access-groups`), which needs a Mac App
Development provisioning profile. Two ways to build:

- **Unsigned**: add `CODE_SIGN_IDENTITY=- CODE_SIGNING_ALLOWED=NO`. The app then keeps its session in the login keychain
  without an access group. Enough for the tests and for most work.
- **With your own team**: copy `Local.xcconfig.example` to `Local.xcconfig` (gitignored) and set `DEVELOPMENT_TEAM` and
  `PRODUCT_BUNDLE_PREFIX`. `Swiftology.xcconfig` (committed) holds the maintainer's defaults and includes
  `Local.xcconfig` when it exists. Bundle ids are `$(PRODUCT_BUNDLE_PREFIX).swiftology` and
  `$(PRODUCT_BUNDLE_PREFIX).swiftologyTests`. The entitlements (`Swiftology/Swiftology.entitlements`) and the Keychain
  service names keep the maintainer's `ParalaX-Engineering` whatever the prefix; never commit a change to them.

The app runs without the App Sandbox (it has to read any folder the user picks), with the Hardened Runtime, as a menu
bar app (`LSUIElement`).

### Running a Debug build

Quit any installed Swiftology first: two copies would run the same backups. A Debug build reads and writes the same
backups (`~/Library/Application Support/Swiftology/`) and Keychain session as an installed copy. Try changes with a
backup of a scratch folder into your test folder, never with real data.

## Configuration and secrets

| What | Where it lives | Notes |
|---|---|---|
| NAS session | Keychain, service `ParalaX-Engineering.swiftology`, account = NAS host | Written after login; JSON of `SessionConfig`, with the pinned certificate fingerprint. Never written to a file. |
| DSM account and device token | Keychain, service `ParalaX-Engineering.swiftology.dsm` | Asked once, for recovering deleted items only. |
| Backups (jobs) | `~/Library/Application Support/Swiftology/jobs.json` | One entry per backup: local folder, NAS view and folder, rules. |
| Server info | `~/Library/Application Support/Swiftology/server.json` | Drive Server and DSM versions. |
| Per-backup state | `~/Library/Application Support/Swiftology/jobs/<id>/state.sqlite`, `journal.jsonl` | Shared with the `swiftology-engine` CLI. |
| Logs | `log stream --predicate 'subsystem == "ParalaX-Engineering.swiftology"'` | |
| Developer sandbox | `SWIFTOLOGY_TEST_VIEW`, `SWIFTOLOGY_TEST_FOLDER` (environment) | The only NAS place the developer tools write to; see [development](development.md#trying-a-change-on-a-nas). |
| Developer session | Keychain, service `swiftology-dev` | Saved by `python3 tools/sproto.py login`; read by `sproto-scenarios` and the CLI. |

## Test prerequisites

- Nothing beyond the build. Tests never reach the network (beyond a fake server on 127.0.0.1) or the user's Keychain.
- The app test host starts with an empty temporary folder and no session, so no backup runs and nothing reaches a NAS.
- If `swift test` fails CodeSign with "resource fork, Finder information, or similar detritus not allowed", the
  checkout is under an iCloud-synced folder that tagged the build products: build outside it with
  `swift test --package-path SprotoKit --scratch-path ~/Library/Caches/SprotoKit-build`.
