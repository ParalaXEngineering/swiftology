# Swiftology developer manual

Swiftology is a macOS menu bar app (macOS 26, Apple silicon) that backs a Mac folder up one way to a Synology Drive team
folder, over Drive's native sync protocol (TCP 6690), and restores versions and deleted items from it. The repository
owns the app (`Swiftology/`), the Swift package `SprotoKit/` (the protocol client, the backup engine and two command-line
tools) and the repo tools (`tools/`). It owns no server and no database of its own: the files are the user's, the history
is the NAS's (Drive versioning), and the app keeps only a state database and a journal per backup. Licence MPL-2.0 with a
Developer Certificate of Origin sign-off on every commit.

## Chapters

1. [Setup](setup.md)
2. [Architecture](architecture.md)
3. [Development](development.md)
