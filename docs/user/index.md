# Swiftology user help

Swiftology backs up folders from your Mac to a Synology NAS, one way. The Mac is the source of truth; the NAS keeps every
version of every file through Synology Drive's version history. Swiftology lives in the menu bar. Its interface follows
the language of macOS (English or French; System Settings › General › Language & Region › Applications sets it per app).

Try your first backup on a test folder of the NAS.

## 1. Connect to the NAS

From the menu bar icon, **Sign In…** asks for the NAS address, your user name, your password and, if your account uses
two-factor authentication, the one-time code. On the first connection Swiftology shows the SHA-256 fingerprint of the
NAS certificate. Compare it with the one in DSM (Security › Certificate), then click **Trust**. Your password is sent only
after that, and from then on Swiftology refuses any other certificate: if the NAS certificate changes, it shows the old
and new fingerprints and asks again. The session is kept in the macOS Keychain.

**Settings…** has two tabs: **General** (open Swiftology at login) and **Account** (the NAS, its Drive Server version,
**Sign Out**).

## 2. Create a backup

**New Backup…** asks for a folder on the Mac, then a folder on the NAS (My Drive or a team folder; **New Folder** creates
one). A new backup is saved stopped: check its rules in the **Backups** window, then click **Start**.

## 3. What gets backed up

Swiftology watches the folder and sends each change to the NAS within about a second. New and changed files are
uploaded; renames and moves stay renames on the NAS, so files keep their history; deletions are done on the NAS too, and
the deleted file stays in the NAS history for as long as the NAS keeps versions.

- A full check of the folder also runs at start, after the Mac wakes, and every 24 hours. A file is only sent when its
  content changed.
- Generated folders are never sent: Git internals (unless you choose to back up Git repositories), `node_modules`,
  Python environments, build output, caches, `.DS_Store`, iCloud placeholders, plus your own patterns.
- Files kept only in iCloud ("Optimize Mac Storage") are downloaded, backed up, then evicted again.
- A lost connection pauses the backup and Swiftology reconnects on its own. A file that cannot be read or sent becomes
  an issue, retried later.

**Deletion threshold.** Before deleting or overwriting more items on the NAS than the backup's threshold (500 by default),
Swiftology stops and asks: **Review** shows the list, **Continue** goes ahead. Signing out of iCloud or switching branch in
a large repository are typical causes.

## 4. The Backups window

**Backups…** shows every backup of this Mac with its live state. For the selected backup:

- **Overview**: what it is doing now, with progress when the total is known, recent activity, and links to the Log,
  Issues and Restore windows. **Start**, **Pause**, **Resume** and **Retry** are in the toolbar.
- **Rules**:
  - **Excluded from the NAS**: the Git switch, the built-in exclusions and your own patterns (`.gitignore` style:
    `*.log`, `build/`).
  - **Kept out of iCloud**, for a folder in iCloud Drive: folders Swiftology marks so iCloud leaves them on the Mac. Type
    a pattern (`.claude/` matches every `.claude` folder at any depth) or **Add Folder…**, then **Apply**.
  - **Analyze** measures how many files and how much space each rule covers, and suggests rules.
- **Options**: backup on or off, iCloud downloads, the confirmation threshold, the first-sync policy, and **Remove
  Backup** (forgets the backup; the files stay on the Mac and on the NAS).

Changes on Rules and Options are a draft until you click **Save**.

## 5. Issues and Log

**Issues** lists the files Swiftology could not back up, with the reason and the number of attempts: **Retry**, **Show in
Finder**, or **Ignore** (adds it to the exclusions). **Log** lists every change Swiftology made on the NAS, newest first;
**Show Versions…** on a line opens the restore window on that item.

## 6. Restore files

**Restore Files…** (or, in the Finder, right-click a file or folder › **Show Versions in Swiftology**, under Services or
Quick Actions) opens the restore window. On the left, the backed-up folders and the deleted items; in the middle, the
files of the folder; on the right, the selected file's **Version history**. The status bar says what is being read.

| You want to… | Do this |
|---|---|
| Put back an older version | Select the version, **Restore This Version**, confirm. The current version stays in the NAS history. |
| Keep the current file and get an old version beside it | **Save a Copy…** |
| See what changed in a text file | **Compare with Current Version** (or **Compare with Previous Version** on the current one). Versions up to 5 MB. |
| Bring back a deleted file or folder | Show **Deleted**, select it, **Recover**, confirm. |
| Put a whole folder back as it was on a date | Select the folder, pick a date in **Revert to**, **Preview**, then **Apply**. |

Every restore is confirmed by you and writes only inside the backup's folder. The file is downloaded next to the original,
its checksum is verified, and only then it replaces the original. If the file has changes that are not backed up yet,
Swiftology backs them up first, so nothing is lost.

**Recover** first restores the item on the NAS through DSM, then downloads it. The first time, Swiftology asks for the DSM
account (**Sign In to DSM**) and keeps it in the Keychain. This may need a DSM administrator account.

## 7. What Swiftology never does

- It never writes a file to the Mac that exists only on the NAS: only a restore you start writes into your folders.
- It never writes on the NAS outside each backup's folder.
- It never resolves a difference in favour of the NAS: the Mac's version is uploaded on top, and the NAS version stays in
  the history.
