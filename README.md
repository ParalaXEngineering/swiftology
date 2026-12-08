# Swiftology

Swiftology is a macOS menu bar app that backs up folders from a Mac to a Synology NAS, one way. The Mac is the source of
truth; the NAS keeps every version of every file through Synology Drive's version history. From Swiftology you browse that
history and put back an old version of a file, a deleted file, or a whole folder as it was on a date.

It talks to Synology Drive Server with Drive's own sync protocol, so the NAS needs nothing beyond Drive Server. It is built
to sit next to iCloud Drive: Swiftology only reads the folders and sends a copy to the NAS, and it can keep heavy generated
folders (`node_modules`, `.venv`, build output) out of iCloud.

## Features

- Continuous one-way backup: changes are sent within about a second; renames stay renames on the NAS, so files keep
  their history.
- Safety: a confirmation before deleting or overwriting more than a set number of items on the NAS (500 by default).
- Rules per backup: patterns kept off the NAS, folders and patterns kept out of iCloud, with an analysis of what each
  rule covers.
- Restore window: every version of a file, restore in place or save a copy, compare two versions of a text file,
  recover deleted files and folders, put a folder back as it was on a date.
- Finder: right-click a file › **Show Versions in Swiftology** (Services / Quick Actions).
- French and English interface.

## Requirements

- macOS 26 or later on Apple silicon.
- A Synology NAS with DSM 7 and Synology Drive Server 4. Recovering a deleted item goes through the DSM web API on port
  5001; it may need a DSM administrator account.

## Download

Release builds are on the [GitHub releases page](https://github.com/ParalaXEngineering/swiftology/releases).

Try Swiftology on a test folder of the NAS first.

## Documentation

- [User help](docs/user/index.md)
- [Developer manual](docs/dev/index.md): setup, architecture, tests, trying a change on a NAS.
- [AGENTS.md](AGENTS.md) and [docs/ai-reference/](docs/ai-reference/): the precise specs (design, protocol facts, app rules).

## Build

You need Xcode on an Apple silicon Mac; [docs/dev/setup.md](docs/dev/setup.md) has the details. From the repository root:

```sh
swift test --package-path SprotoKit
xcodebuild -project Swiftology.xcodeproj -scheme Swiftology -destination 'platform=macOS' test \
  CODE_SIGN_IDENTITY=- CODE_SIGNING_ALLOWED=NO
```

To sign with your own team, copy `Local.xcconfig.example` to `Local.xcconfig` and set `DEVELOPMENT_TEAM` and
`PRODUCT_BUNDLE_PREFIX`. Tests are offline: they never reach a NAS or your Keychain.

## Licence

Swiftology is licensed under the [Mozilla Public License 2.0](LICENSE). Third-party components and their licences are
listed in [THIRD-PARTY-NOTICES.md](THIRD-PARTY-NOTICES.md). Contributions follow [CONTRIBUTING.md](CONTRIBUTING.md)
(Developer Certificate of Origin).

## Trademarks

Swiftology and its icon are trademarks of ParalaX Engineering; the licence does not grant trademark rights.

Synology, DSM and Synology Drive are trademarks of Synology Inc. Swiftology is an independent project, not affiliated with
or endorsed by Synology. It implements the Drive sync protocol for interoperability with the user's own NAS.
