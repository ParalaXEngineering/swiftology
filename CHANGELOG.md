# Changelog

All notable changes to Swiftology are listed here, newest first. The format follows
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/); versions are `0.1.N`, one number per release.

## [0.1.0] - 2026-12-08

First public release, for macOS 26 or later on Apple silicon, with a Synology NAS running DSM 7 and Synology Drive
Server 4.

### Added

- One-way backup of Mac folders to Synology Drive team folders or My Drive, over Drive's sync protocol: changes sent
  within about a second, renames kept as renames, iCloud-only files downloaded for the backup and evicted again.
- Safety: deletion and overwrite confirmation above a per-backup threshold, adoption of an existing NAS copy without
  re-uploading, certificate pinning on first use.
- Backups window: live state per backup, rules (kept off the NAS, kept out of iCloud, with analysis and suggestions),
  options, confirmations.
- Restore window: version history, restore in place, save a copy, compare text versions, recover deleted files and
  folders through DSM, put a folder back as it was on a date.
- Finder: right-click › Show Versions in Swiftology.
- Issues and Log windows; French and English interface.
