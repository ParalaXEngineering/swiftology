import Darwin
import Foundation
import Observation
import SwiftologyEngine
import SprotoKit
import UniformTypeIdentifiers
import os

// Restore window data and actions (architecture section 7). Browsing reads the job's state.sqlite and journal
// (instant, offline); only versions, downloads and the max sync id go to the NAS.

/// swiftology://restore?job=<id>&path=<rel>, or a file sent by the Services menu (Finder right-click).
nonisolated struct RestoreRequest: Equatable {
    let jobId: String
    /// Relative to the job root, NFC; "" for the root.
    let path: String
}

nonisolated func parseRestoreURL(_ url: URL) -> RestoreRequest? {
    guard url.scheme == "swiftology", url.host() == "restore",
          let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems,
          let job = query.first(where: { $0.name == "job" })?.value, !job.isEmpty
    else { return nil }
    return RestoreRequest(jobId: job, path: normalizedPath(query.first { $0.name == "path" }?.value ?? ""))
}

/// The request for a file or folder on disk: the job whose source holds it, and its path relative to that source.
/// nil outside every job. Job sources never overlap (a config with overlapping ones does not start).
nonisolated func restoreRequest(forFile url: URL, jobs: [JobConfig]) -> RestoreRequest? {
    let path = url.standardizedFileURL.resolvingSymlinksInPath().path
    for job in jobs {
        let root = job.localRoot.standardizedFileURL.resolvingSymlinksInPath().path
        if path == root || path.hasPrefix(root + "/") {
            return RestoreRequest(jobId: job.id, path: normalizedPath(String(path.dropFirst(root.count))))
        }
    }
    return nil
}

nonisolated struct VersionRow: Identifiable, Equatable {
    var id: UInt64 { syncId }
    let syncId: UInt64
    let date: Date?
    let size: Int64?
    /// The NAS client_id that wrote it.
    let device: String
    let isCurrent: Bool
}

/// list_version items (newest first, kept in that order): sync_id, mtime ({mtime: N} or N), file.size, client_id.
/// The first one is the current version, unless the file was deleted.
nonisolated func versionRows(_ items: [PValue], deleted: Bool = false) -> [VersionRow] {
    items.enumerated().compactMap { i, v in
        guard let syncId = v["sync_id"]?.int else { return nil }
        let mtime = v["mtime"]?.int ?? v["mtime"]?["mtime"]?.int
        return VersionRow(syncId: syncId, date: mtime.map { Date(timeIntervalSince1970: TimeInterval($0)) },
                          size: v["file"]?["size"]?.int.map { Int64($0) },
                          device: v["client_id"]?.string ?? v["client_id"]?.int.map { String($0) } ?? "",
                          isCurrent: i == 0 && !deleted)
    }
}

nonisolated struct FileRow: Identifiable, Equatable {
    var id: String { path }
    let path: String
    let isDir: Bool
    let size: Int64?
    let modified: Date?
    /// Set for a deleted item; a folder row without it may lead to deleted items below it.
    let deleted: DeletedItem?
    var name: String { path.split(separator: "/").last.map(String.init) ?? path }
}

nonisolated func parentOf(_ path: String) -> String {
    path.lastIndex(of: "/").map { String(path[..<$0]) } ?? ""
}

/// The deleted items by folder, built once per load off the main actor: a folder's rows read only its own entries
/// (a job can hold hundreds of thousands of journaled removals).
nonisolated struct DeletedIndex: Sendable {
    /// folder -> the deleted items directly in it.
    private(set) var inFolder: [String: [DeletedItem]] = [:]
    /// folder -> its child folders that hold deleted items further down.
    private(set) var holders: [String: Set<String>] = [:]

    init(_ deleted: [DeletedItem] = []) {
        for d in deleted {
            inFolder[parentOf(d.path), default: []].append(d)
            var child = parentOf(d.path)
            // Once a child is recorded, its ancestors are too.
            while !child.isEmpty, holders[parentOf(child), default: []].insert(child).inserted { child = parentOf(child) }
        }
    }

    /// Whether anything below `folder` was deleted.
    func holdsDeleted(_ folder: String) -> Bool { inFolder[folder] != nil || holders[folder] != nil }
}

/// The rows of `folder`: the DB items in it (`items`, excluded ones left out), the deleted items in it, and a folder
/// row for each other child that holds deleted items further down. Folders first, then by name; `search` filters by
/// name.
nonisolated func folderRows(items: [Item], deleted: DeletedIndex, folder: String, search: String) -> [FileRow] {
    var rows = items.filter { parentOf($0.path) == folder && $0.state != .excluded }.map {
        FileRow(path: $0.path, isDir: $0.kind == .dir, size: $0.kind == .dir ? nil : $0.size,
                modified: $0.mtimeNs.map { Date(timeIntervalSince1970: TimeInterval($0) / 1e9) }, deleted: nil)
    }
    var seen = Set(rows.map(\.path))
    // A deleted folder is listed once, as itself, before the folder rows that only lead to deleted items.
    for d in deleted.inFolder[folder] ?? [] where seen.insert(d.path).inserted {
        rows.append(FileRow(path: d.path, isDir: d.kind == .dir, size: d.kind == .dir ? nil : d.size, modified: d.removedAt,
                            deleted: d))
    }
    for child in deleted.holders[folder] ?? [] where seen.insert(child).inserted {
        rows.append(FileRow(path: child, isDir: true, size: nil, modified: nil, deleted: nil))
    }
    let q = search.trimmingCharacters(in: .whitespaces)
    if !q.isEmpty { rows = rows.filter { $0.name.localizedCaseInsensitiveContains(q) } }
    return rows.sorted { $0.isDir != $1.isDir ? $0.isDir : $0.name.localizedStandardCompare($1.name) == .orderedAscending }
}

nonisolated struct FolderNode: Identifiable, Equatable {
    var id: String { path }
    let path: String
    let deleted: Bool
    let children: [FolderNode]
    var name: String { path.split(separator: "/").last.map(String.init) ?? path }
}

/// The folders below the job root, for the sidebar: the DB's (excluded ones left out), the deleted ones, and those
/// that only hold deleted items. Sorted by name at each level.
nonisolated func folderTree(items: [Item], deleted: [DeletedItem]) -> [FolderNode] {
    var dirs: [String: Bool] = [:]  // path -> deleted
    for i in items where i.kind == .dir && i.state != .excluded { dirs[i.path] = false }
    for d in deleted {
        if d.kind == .dir, dirs[d.path] == nil { dirs[d.path] = true }
        var p = parentOf(d.path)
        while !p.isEmpty, dirs[p] == nil { (dirs[p], p) = (false, parentOf(p)) }
    }
    let byParent = Dictionary(grouping: dirs.keys, by: parentOf)
    func level(_ parent: String) -> [FolderNode] {
        (byParent[parent] ?? []).map { FolderNode(path: $0, deleted: dirs[$0] ?? false, children: level($0)) }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }
    return level("")
}

nonisolated struct Crumb: Equatable {
    let name: String
    let path: String
}

/// The job folder, then one segment per folder down to `path`.
nonisolated func breadcrumb(_ path: String, rootName: String) -> [Crumb] {
    var out = [Crumb(name: rootName, path: "")], acc = ""
    for part in path.split(separator: "/") {
        acc = acc.isEmpty ? String(part) : acc + "/" + part
        out.append(Crumb(name: String(part), path: acc))
    }
    return out
}

/// "Aujourd’hui, 14:12", "Hier, 18:47", "6 oct. 2026, 16:21" (Restore.dc.html).
nonisolated func restoreDate(_ date: Date, now: Date = .now, locale: Locale = appLocale) -> String {
    let cal = Calendar.current, time = date.formatted(.dateTime.hour().minute().locale(locale))
    if cal.isDate(date, inSameDayAs: now) { return String(localized: "Aujourd’hui, \(time)") }
    if let y = cal.date(byAdding: .day, value: -1, to: now), cal.isDate(date, inSameDayAs: y) { return String(localized: "Hier, \(time)") }
    return date.formatted(.dateTime.day().month(.abbreviated).year().locale(locale)) + ", " + time
}

/// "6 octobre 2026 à 16:21", for the confirmation sheet.
nonisolated func longDate(_ date: Date, locale: Locale = appLocale) -> String {
    date.formatted(.dateTime.day().month(.wide).year().hour().minute().locale(locale))
}

/// "nom (version du 6 oct.).ext" (ui-spec.md section 2).
nonisolated func copyName(_ name: String, date: Date, locale: Locale = appLocale) -> String {
    let ext = (name as NSString).pathExtension
    let base = ext.isEmpty ? name : (name as NSString).deletingPathExtension
    let day = date.formatted(.dateTime.day().month(.abbreviated).locale(locale))
    return String(localized: "\(base) (version du \(day))") + (ext.isEmpty ? "" : ".\(ext)")
}

private nonisolated func realPath(_ path: String) -> String? {
    guard let p = realpath(path, nil) else { return nil }
    defer { free(p) }
    return String(cString: p)
}

/// `root/relPath` when it lies inside the job root once standardized and every symlink resolved, else nil. The root
/// itself, absolute paths, "." and ".." segments, and a dangling symlink on the way are refused. Parts that do not
/// exist yet (a file to recover) are checked through their deepest existing ancestor.
nonisolated func safeTarget(root: URL, relPath: String) -> URL? {
    let parts = relPath.split(separator: "/", omittingEmptySubsequences: false)
    guard !relPath.isEmpty, !parts.contains(where: { $0.isEmpty || $0 == "." || $0 == ".." }),
          let realRoot = realPath(root.standardizedFileURL.path)
    else { return nil }
    let target = root.standardizedFileURL.appending(path: relPath)
    var existing = target.path, rest: [String] = []
    while realPath(existing) == nil {
        var st = stat()
        if lstat(existing, &st) == 0 { return nil }  // there but unresolvable: a dangling symlink
        rest.insert((existing as NSString).lastPathComponent, at: 0)
        let up = (existing as NSString).deletingLastPathComponent
        if up == existing { return nil }
        existing = up
    }
    guard let resolved = realPath(existing) else { return nil }
    let full = ([resolved] + rest).joined(separator: "/")
    return full.hasPrefix(realRoot + "/") ? target : nil
}

nonisolated struct RevertFile: Equatable {
    let path: String
    let version: VersionRow
}

/// What going back to `date` changes in `folder`: files to put back in an older version, deleted items to recover,
/// files with no version at that date (created since, or older versions expired), left alone.
nonisolated struct RevertPlan: Equatable {
    let folder: String
    let date: Date
    var revert: [RevertFile] = []
    var recover: [DeletedItem] = []
    var absent: [String] = []
    var unchanged = 0
    var failed: [String] = []
    var isEmpty: Bool { revert.isEmpty && recover.isEmpty }
}

nonisolated enum AtDate: Equatable { case unchanged, revert(VersionRow), absent }

/// A live file at `date`, from its list_version items (newest first): the newest version the NAS stored (ctime) by
/// then; `.unchanged` when that is the current one.
nonisolated func versionAt(_ items: [PValue], _ date: Date) -> AtDate {
    guard let i = items.firstIndex(where: { $0["ctime"]?.int.map { TimeInterval($0) <= date.timeIntervalSince1970 } ?? false })
    else { return .absent }
    guard i > 0 else { return .unchanged }
    return versionRows([items[i]], deleted: true).first.map(AtDate.revert) ?? .absent
}

/// The deleted items under `folder` removed after `date`, without those inside a deleted folder already listed
/// (recovering the folder brings them back).
nonisolated func deletedSince(_ deleted: [DeletedItem], under folder: String, after date: Date) -> [DeletedItem] {
    let prefix = folder.isEmpty ? "" : folder + "/"
    var out: [DeletedItem] = []
    for d in deleted where d.path.hasPrefix(prefix) && d.removedAt > date {  // sorted by path: a folder first
        if !out.contains(where: { $0.kind == .dir && d.path.hasPrefix($0.path + "/") }) { out.append(d) }
    }
    return out
}

/// Comparer: the selected version against the current one; the current one against the one before it.
nonisolated struct ComparePair: Identifiable, Equatable {
    var id: UInt64 { old.syncId }
    let old: VersionRow
    let new: VersionRow
}

/// `versions` newest first; nil with fewer than two.
nonisolated func comparePair(_ versions: [VersionRow], selected: VersionRow?) -> ComparePair? {
    guard versions.count > 1, let selected, let i = versions.firstIndex(of: selected) else { return nil }
    return i == 0 ? ComparePair(old: versions[1], new: selected) : ComparePair(old: selected, new: versions[0])
}

/// Whether Comparer is offered for a file name: known text types and any unknown extension (`decodedText` decides).
nonisolated func mayBeText(_ name: String) -> Bool {
    let ext = (name as NSString).pathExtension.lowercased()
    // macOS types .ts as MPEG-2 video; here it is far more likely TypeScript.
    guard !ext.isEmpty, ext != "ts", let type = UTType(filenameExtension: ext) else { return true }
    // Only known binary families are ruled out: an app may declare a text format (Altium .SchDoc) without .text.
    return ![UTType.image, .audiovisualContent, .archive, .pdf, .executable, .font].contains { type.conforms(to: $0) }
}

/// A file's content as text: UTF-16 with a BOM, else UTF-8, else Latin-1; nil for a NUL byte (binary).
nonisolated func decodedText(_ data: Data) -> String? {
    if data.starts(with: [0xFF, 0xFE]) || data.starts(with: [0xFE, 0xFF]) { return String(data: data, encoding: .utf16) }
    if data.contains(0) { return nil }
    return String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1)
}

nonisolated struct DiffLine: Equatable {
    enum Kind: Equatable {
        case same, added, removed
        /// That many identical lines left out.
        case gap(Int)
    }
    let kind: Kind
    var old: Int?
    var new: Int?
    var text = ""
}

/// A unified diff by lines, with `context` identical lines around each change; empty when the lines are the same.
/// ponytail: `difference(from:)` (Myers) needs memory in the square of the changes, so a changed region over 4,000 lines
/// shows as all removed, then all added; a real line matcher if big files need better.
nonisolated func diffLines(old: String, new: String, context: Int = 3) -> [DiffLine] {
    let a = old.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
    let b = new.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
    let shorter = min(a.count, b.count)
    var head = 0, tail = 0
    while head < shorter, a[head] == b[head] { head += 1 }
    while tail < shorter - head, a[a.count - 1 - tail] == b[b.count - 1 - tail] { tail += 1 }
    let midA = Array(a[head..<(a.count - tail)]), midB = Array(b[head..<(b.count - tail)])
    var removed = Set<Int>(), added = Set<Int>()
    if midA.count + midB.count <= 4000 {
        for change in midB.difference(from: midA) {
            switch change {
            case .remove(let offset, _, _): removed.insert(offset + head)
            case .insert(let offset, _, _): added.insert(offset + head)
            }
        }
    } else {
        removed = Set(head..<(a.count - tail))
        added = Set(head..<(b.count - tail))
    }
    var lines: [DiffLine] = [], x = 0, y = 0
    while x < a.count || y < b.count {
        if removed.contains(x) {
            lines.append(DiffLine(kind: .removed, old: x + 1, text: String(a[x])))
            x += 1
        } else if added.contains(y) {
            lines.append(DiffLine(kind: .added, new: y + 1, text: String(b[y])))
            y += 1
        } else {
            lines.append(DiffLine(kind: .same, old: x + 1, new: y + 1, text: String(a[x])))
            x += 1
            y += 1
        }
    }
    var keep = [Bool](repeating: false, count: lines.count)
    for (i, line) in lines.enumerated() where line.kind != .same {
        for k in max(0, i - context)...min(lines.count - 1, i + context) { keep[k] = true }
    }
    guard keep.contains(true) else { return [] }
    var out: [DiffLine] = [], skipped = 0
    for (i, line) in lines.enumerated() {
        if !keep[i] { skipped += 1; continue }
        if skipped > 0 { out.append(DiffLine(kind: .gap(skipped))) }
        skipped = 0
        out.append(line)
    }
    if skipped > 0 { out.append(DiffLine(kind: .gap(skipped))) }
    return out
}

nonisolated enum RestoreError: Error, Equatable {
    case outsideRoot, notOnNAS, exists, noData, unsaved, notAFile, tooLarge, notText
}

/// A restore failure message; server errors keep their code.
func restoreErrorMessage(_ error: Error) -> String {
    switch error {
    case RestoreError.outsideRoot: String(localized: "Emplacement refusé : il sort du dossier sauvegardé.")
    case RestoreError.notOnNAS: String(localized: "Ce fichier est introuvable sur le NAS.")
    case RestoreError.exists: String(localized: "Un fichier existe déjà à cet emplacement. Utilisez « Enregistrer une copie… ».")
    case RestoreError.noData: String(localized: "Le NAS n’a envoyé aucune donnée pour cette version.")
    case RestoreError.unsaved: String(localized: "Ce fichier a des modifications pas encore sauvegardées ; utilisez « Enregistrer une copie… ».")
    case RestoreError.notAFile: String(localized: "Un dossier occupe maintenant cet emplacement ; utilisez « Enregistrer une copie… ».")
    case RestoreError.tooLarge: String(localized: "La comparaison est limitée aux versions de moins de 5 Mo.")
    case RestoreError.notText: String(localized: "Ce fichier n’est pas un fichier texte.")
    case DSMError.notFound: String(localized: "Le NAS ne conserve plus cet élément (corbeille vidée ou durée de conservation écoulée).")
    case DSMError.api(105): String(localized: "Ce compte DSM n’a pas le droit de restaurer (code 105) ; il faut un compte administrateur.")
    case DSMError.api(let code): String(localized: "DSM a refusé la demande (code \(code)).")
    case DSMError.authFailed(let code): String(localized: "DSM a refusé la connexion (code \(code)).")
    case SprotoError.hashMismatch: String(localized: "Le fichier reçu ne correspond pas à l’empreinte du NAS ; rien n’a été modifié.")
    case SprotoError.server(let code, let reason):
        String(localized: "Le NAS a refusé la demande (code 0x\(String(code, radix: 16))\(reason.isEmpty ? "" : " · \(reason)")).")
    case let e as NSError where e.domain == NSCocoaErrorDomain || e.domain == NSPOSIXErrorDomain: e.localizedDescription
    default: loginErrorMessage(error).message
    }
}

/// Moves `tmp` to `target` under a file coordinator, so iCloud sees a normal edit. `replace`: the target exists and
/// is replaced (FileManager.replaceItemAt); otherwise it must not exist (renamex_np RENAME_EXCL, atomic). `verify`
/// runs inside the coordinated write, just before the move, and cancels it by throwing.
nonisolated func coordinatedPlace(_ tmp: URL, at target: URL, replace: Bool, verify: (URL) throws -> Void = { _ in }) throws {
    var coordinationError: NSError?, failure: Error?
    NSFileCoordinator().coordinate(writingItemAt: target, options: replace ? .forReplacing : [],
                                   error: &coordinationError) { url in
        do {
            try verify(url)
            if replace {
                _ = try FileManager.default.replaceItemAt(url, withItemAt: tmp)
            } else if renamex_np(tmp.path, url.path, UInt32(RENAME_EXCL)) != 0 {
                throw errno == EEXIST ? RestoreError.exists as Error : POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
        } catch { failure = error }
    }
    if let e = coordinationError ?? failure { throw e }
}

/// Creates `url` (job-relative `relPath`) and its missing parents; with the iCloud guard on, the matching ones get
/// its attribute before anything is written in them.
nonisolated func createFolders(_ url: URL, relPath: String, icloud: ICloudGuard?) throws {
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    guard let icloud else { return }
    var acc = ""
    for part in relPath.split(separator: "/") {
        acc = acc.isEmpty ? String(part) : acc + "/" + part
        try icloud.markIfMatching(acc)
    }
}

nonisolated func exists(_ url: URL) -> Bool {
    var st = stat()
    return lstat(url.path, &st) == 0
}

/// Throws unless `target` is missing, or a regular file the state DB (`item`) has as synced with the same size and
/// mtime: anything else may hold content the NAS does not have, which replacing it would lose for good.
nonisolated func checkBackedUp(_ target: URL, _ item: Item?) throws {
    var st = stat()
    guard lstat(target.path, &st) == 0 else {
        if errno == ENOENT { return }
        throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }
    guard st.st_mode & S_IFMT == S_IFREG else { throw RestoreError.notAFile }
    let mtimeNs = Int64(st.st_mtimespec.tv_sec) * 1_000_000_000 + Int64(st.st_mtimespec.tv_nsec)
    guard let item, item.kind == .file, item.state == .synced, item.size == Int64(st.st_size), item.mtimeNs == mtimeNs
    else { throw RestoreError.unsaved }
}

/// The NAS calls of the restore window, as closures so tests inject them (like AppModel's login closures).
nonisolated struct RestoreRemote: Sendable {
    var listVersions: @Sendable (_ path: String) async throws -> [PValue]
    /// MD4-checked by Drive.download, written at `dest`.
    var download: @Sendable (_ fileId: String, _ maxId: UInt64, _ targetSyncId: UInt64?, _ dest: URL) async throws -> Void
    var node: @Sendable (_ path: String) async throws -> Node?
    /// Restores the removed item at a NAS path in place (DSM, saved account), given its journaled file_id.
    var restoreRemoved: @Sendable (_ path: String, _ fileId: String) async throws -> Void
    /// Logs in to DSM and saves the account with the device token DSM returns.
    var dsmLogin: @Sendable (_ user: String, _ password: String, _ otp: String?) async throws -> Void

    /// One Drive session on the job's view, opened on first use.
    static func live(session: SessionConfig, viewId: UInt64) -> RestoreRemote {
        let c = DriveConnection(session: session, viewId: viewId)
        return RestoreRemote(
            listVersions: { try await c.drive().listVersions($0) },
            download: { id, maxId, target, dest in
                guard try await c.drive().download(fileId: id, maxId: maxId, targetSyncId: target, dest: dest) != nil
                else { throw RestoreError.noData }
            },
            node: { try await c.drive().node($0) },
            restoreRemoved: { path, fileId in
                guard let creds = await Keychain.loadDSM() else { throw DSMError.loginNeeded }
                let target = try await c.dsmTarget()
                var dsm = DSM(host: session.host, fingerprint: session.certSha256)
                do {
                    _ = try await dsm.login(creds)
                } catch DSMError.otpRequired {
                    throw DSMError.loginNeeded  // device token revoked
                } catch DSMError.authFailed(400) {
                    throw DSMError.loginNeeded  // password changed
                }
                do {
                    try await dsm.restoreRemoved(path: path, fileId: fileId, target: target, user: creds.user)
                } catch {
                    await dsm.logout()
                    throw error
                }
                await dsm.logout()
            },
            dsmLogin: { user, password, otp in
                var dsm = DSM(host: session.host, fingerprint: session.certSha256)
                var creds = DSMCredentials(user: user, password: password)
                creds.deviceId = try await dsm.login(creds, otp: otp)
                await dsm.logout()
                try await Keychain.saveDSM(creds)
            })
    }
}

/// ponytail: one session per restore window, dropped with it; share AppModel's once a ConnectionManager exists.
private actor DriveConnection {
    let session: SessionConfig, viewId: UInt64
    private var opening: Task<Drive, Error>?
    init(session: SessionConfig, viewId: UInt64) { (self.session, self.viewId) = (session, viewId) }

    func drive() async throws -> Drive {
        let (s, v) = (session, viewId)
        let task = opening ?? Task { try await Drive(cfg: s, viewId: v) }
        opening = task
        do { return try await task.value } catch {
            opening = nil  // offline at first use: the next call tries again
            throw error
        }
    }

    /// The view as DSM names it: "@<team folder>". ponytail: "Drive" for My Drive (view 1) is unverified.
    func dsmTarget() async throws -> String {
        if viewId == 1 { return "Drive" }
        let name = try await drive().listTeamFolders().first { $0["view_id"]?.int == viewId }?["name"]?.string
        guard let name else { throw RestoreError.notOnNAS }
        return "@" + name
    }
}

/// One restore window: browses one job, restores versions and recovers deleted files.
@MainActor @Observable final class RestoreModel {
    let job: JobConfig
    let stateDir: URL
    var folder = ""
    var search = ""
    var selection: FileRow.ID?
    var selectedVersion: VersionRow.ID?
    @ObservationIgnored private var items: [Item] = []
    private(set) var byParent: [String: [Item]] = [:]
    private(set) var deleted: [DeletedItem] = []
    private(set) var deletedIndex = DeletedIndex()
    /// What the window is reading, for the status bar; nil once loaded.
    private(set) var loading: String?
    private(set) var tree: [FolderNode] = []
    private(set) var syncedFiles = 0
    private(set) var versions: [VersionRow] = []
    /// path -> versions on the NAS, once loaded for that file.
    private(set) var versionCounts: [String: Int] = [:]
    private(set) var loadingVersions = false
    private(set) var busy = false
    private(set) var progress: String?
    var error: String?
    var done: String?
    /// Shows the DSM login sheet; `afterLogin` runs again what asked for it.
    var askDSMLogin = false
    @ObservationIgnored private var afterLogin: (@MainActor () async -> Void)?
    /// The last Aperçu, until applied or the folder or date changes.
    var revertPlan: RevertPlan?
    /// How long a restore waits for the runner to back up a file with unsaved changes before giving up.
    var backupWait: Duration = .seconds(300)
    let remote: RestoreRemote
    /// The running write, cancelled when the window closes (a folder recovery stops between two files).
    @ObservationIgnored private var work: Task<Void, Never>?
    private static let log = Logger(subsystem: "ParalaX-Engineering.swiftology", category: "restore")

    init(job: JobConfig, stateDir: URL, remote: RestoreRemote) {
        self.job = job
        self.stateDir = stateDir
        self.remote = remote
    }

    var rows: [FileRow] {
        folderRows(items: byParent[folder] ?? [], deleted: deletedIndex, folder: folder, search: search)
    }

    var selected: FileRow? { selection.flatMap { id in rows.first { $0.id == id } } }
    var version: VersionRow? { selectedVersion.flatMap { id in versions.first { $0.id == id } } }

    /// Reads state.sqlite (own connection, WAL: the runner keeps writing), then the journal.
    func load() async {
        await loadItems()
        await loadDeleted()
    }

    /// The backed-up items, shown as soon as they are read; everything is built off the main actor.
    /// ponytail: every row in memory, grouped by folder once; a per-folder query if 100k+ rows weigh too much.
    func loadItems() async {
        let db = stateDir.appending(path: "state.sqlite")
        loading = String(localized: "Lecture de la sauvegarde locale…")
        let (items, grouped, liveTree, synced) = await Task.detached(priority: .userInitiated) {
            let items = (try? StateDB(url: db).all()) ?? []
            return (items, Dictionary(grouping: items) { parentOf($0.path) }, folderTree(items: items, deleted: []),
                    items.count { $0.kind == .file && $0.state == .synced })
        }.value
        (self.items, byParent, syncedFiles) = (items, grouped, synced)
        if deleted.isEmpty { tree = liveTree }  // a reload keeps the deleted folders shown until the journal is read
    }

    /// The journaled removals (the whole journal is replayed: seconds on a large job), with the status bar saying so.
    /// ponytail: replays the whole journal each time; keep the replay state with its byte offset if it stays slow.
    func loadDeleted() async {
        let journal = stateDir.appending(path: "journal.jsonl")
        let (root, items) = (job.localRoot, self.items)
        loading = String(localized: "Lecture de l’historique des suppressions…")
        let (removed, index, fullTree) = await Task.detached(priority: .userInitiated) {
            let live = Set(items.map(\.path))
            // A journaled removal whose path is back (a DB row, or on disk and not scanned yet: just recovered, a
            // folder renamed onto it) is not deleted any more.
            let removed = deletedItems(journal: journal).filter {
                !live.contains($0.path) && !exists(root.appending(path: $0.path))
            }
            return (removed, DeletedIndex(removed), folderTree(items: items, deleted: removed))
        }.value
        (deleted, deletedIndex, tree, loading) = (removed, index, fullTree, nil)
    }

    func enter(_ path: String) {
        (folder, selection, search) = (path, nil, "")
    }

    /// Opens `path` (swiftology:// URL): a folder is entered, a file selected in its folder.
    func focus(_ path: String) {
        let parent = parentOf(path)
        let live = byParent[parent]?.first { $0.path == path }
        if path.isEmpty || live?.kind == .dir || live == nil && deleted.contains(where: { $0.path == path && $0.kind == .dir }) {
            return enter(path)
        }
        enter(parent)
        selection = path
    }

    /// NAS path of a job-relative path.
    func remotePath(_ rel: String) -> String {
        let r = normalizedPath(rel)
        return job.remoteRoot == "/" ? "/" + r : r.isEmpty ? job.remoteRoot : job.remoteRoot + "/" + r
    }

    /// list_version of the selected file (SCMD 0x1c); its count fills the Versions column.
    func loadVersions() async {
        (versions, selectedVersion, error, done, loadingVersions) = ([], nil, nil, nil, false)
        guard let row = selected, !row.isDir else { return }
        loadingVersions = true
        defer { if selection == row.id { loadingVersions = false } }
        do {
            let v = versionRows(try await remote.listVersions(remotePath(row.path)), deleted: row.deleted != nil)
            guard selection == row.id else { return }
            (versions, selectedVersion) = (v, v.first?.id)
            versionCounts[row.path] = v.count
        } catch {
            guard selection == row.id else { return }
            // ponytail: unverified whether list_version answers for a removed file; quiet for those.
            if row.deleted == nil { self.error = restoreErrorMessage(error) }
        }
    }

    /// Restaurer cette version: download it next to the target (same volume), then replace the file in place.
    /// Only over the backed-up file (the dialog promises the current version stays on the NAS): unsaved edits or a
    /// file not uploaded yet are waited for (`backupWait`) while the runner backs them up; a folder there is refused.
    func restore(_ row: FileRow, _ v: VersionRow) async {
        await run {
            try await self.restoreVersion(row.path, syncId: v.syncId)
            self.done = String(localized: "Version du \(v.date.map { restoreDate($0) } ?? "\(v.syncId)") restaurée · la précédente reste dans l’historique")
        }
    }

    private func restoreVersion(_ path: String, syncId: UInt64) async throws {
        guard let target = safeTarget(root: job.localRoot, relPath: path) else { throw RestoreError.outsideRoot }
        let item = try await backedUpItem(path, target)  // before downloading, and again just before the swap
        guard let n = try await remote.node(remotePath(path)) else { throw RestoreError.notOnNAS }
        try await fetch(fileId: n.fileId, maxId: try n.maxId, syncId: syncId, to: target, replace: true) {
            try checkBackedUp($0, item)
        }
        Self.log.notice("restored version \(syncId) of \(path, privacy: .private)")
    }

    /// Récupérer: the removed item is restored on the NAS first (DSM: the sync protocol cannot read it), then a file
    /// is downloaded to its original path (never over an existing file); a folder's journaled files one by one, then
    /// its empty folders. Without a saved DSM account, the login sheet asks for one and the recovery runs after it.
    func recover(_ row: FileRow) async {
        guard let d = row.deleted else { return }
        await run {
            let (ok, failed) = try await self.recoverItem(d)
            if d.kind == .file {
                self.done = String(localized: "\(row.name) récupéré dans \(breadcrumb(parentOf(d.path), rootName: self.job.localRoot.lastPathComponent).map(\.name).joined(separator: " › "))")
            } else {
                self.done = ok == 0 && failed.isEmpty ? String(localized: "Dossier \(row.name) récupéré")
                    : String(localized: "\(String(localized: "\(ok) fichiers récupérés")) dans \(row.name)")
            }
            if !failed.isEmpty { self.error = String(localized: "\(failed.count) échecs :") + "\n" + failed.joined(separator: "\n") }
        }
    }

    /// Recovers `d`: throws for a file; for a folder, returns the files recovered and the failures.
    private func recoverItem(_ d: DeletedItem) async throws -> (ok: Int, failed: [String]) {
        // Already back on the NAS (an earlier try whose download failed): only the download is left.
        if try await remote.node(remotePath(d.path)) == nil {
            progress = String(localized: "Restauration sur le NAS…")
            try await remote.restoreRemoved(remotePath(d.path), d.fileId)
            try await waitOnNAS(d.path)
        }
        guard d.kind == .dir else {
            try await recoverFile(d)
            return (1, [])
        }
        let below = deleted.filter { $0.path.hasPrefix(d.path + "/") }
        let files = below.filter { $0.kind == .file }
        var failed: [String] = [], ok = 0
        for (i, f) in files.enumerated() {
            guard !Task.isCancelled else { break }  // the window closed
            progress = String(localized: "Récupération \(i + 1) sur \(files.count) : \(String(f.path.split(separator: "/").last ?? ""))")
            do {
                try await recoverFile(f)
                ok += 1
            } catch {
                failed.append(String(localized: "\(f.path) : \(restoreErrorMessage(error))"))
            }
        }
        // Empty folders too, once every file is back (a failed run leaves nothing extra for the watcher).
        if failed.isEmpty, !Task.isCancelled {
            for dir in [d] + below.filter({ $0.kind == .dir }) {
                do {
                    guard let url = safeTarget(root: job.localRoot, relPath: dir.path) else { throw RestoreError.outsideRoot }
                    try createFolders(url, relPath: dir.path, icloud: ICloudGuard(job: job))
                } catch { failed.append(String(localized: "\(dir.path) : \(restoreErrorMessage(error))")) }
            }
        }
        if Task.isCancelled { Self.log.notice("folder recovery stopped after \(ok) files") }
        return (ok, failed)
    }

    /// Aperçu: what `folder` (and below) was at `date`, from each file's version history (one list_version per
    /// file, ctime = when the NAS stored a version) and the journal. Nothing is written.
    /// ponytail: one request per file, sequential; slow past a few thousand files.
    func analyzeRevert(_ folder: String, at date: Date) async {
        guard !busy else { return }
        (busy, error, done, revertPlan) = (true, nil, nil, nil)
        defer { (busy, progress) = (false, nil) }
        let prefix = folder.isEmpty ? "" : folder + "/"
        let files = byParent.values.joined().filter { $0.kind == .file && $0.state != .excluded && $0.path.hasPrefix(prefix) }
            .map(\.path).sorted()
        var plan = RevertPlan(folder: folder, date: date, recover: deletedSince(deleted, under: folder, after: date))
        for (i, path) in files.enumerated() {
            guard !Task.isCancelled else { return }
            progress = String(localized: "Analyse \(i + 1) sur \(files.count)")
            do {
                switch versionAt(try await remote.listVersions(remotePath(path)), date) {
                case .unchanged: plan.unchanged += 1
                case .revert(let v): plan.revert.append(RevertFile(path: path, version: v))
                case .absent: plan.absent.append(path)
                }
            } catch {
                plan.failed.append(String(localized: "\(path) : \(restoreErrorMessage(error))"))
            }
        }
        revertPlan = plan
    }

    /// Appliquer: recovers the items deleted since (first: they may ask for the DSM login), then puts each changed
    /// file back in its version of that date, with the same safety as Restaurer cette version.
    func applyRevert() async {
        guard let plan = revertPlan else { return }
        await run {
            var failed: [String] = [], ok = 0
            for d in plan.recover {
                guard !Task.isCancelled else { break }
                do {
                    let r = try await self.recoverItem(d)
                    (ok, failed) = (ok + r.ok, failed + r.failed)
                } catch DSMError.loginNeeded {
                    throw DSMError.loginNeeded
                } catch {
                    failed.append(String(localized: "\(d.path) : \(restoreErrorMessage(error))"))
                }
            }
            for (i, f) in plan.revert.enumerated() {
                guard !Task.isCancelled else { break }
                self.progress = String(localized: "Retour \(i + 1) sur \(plan.revert.count) : \(String(f.path.split(separator: "/").last ?? ""))")
                do {
                    try await self.restoreVersion(f.path, syncId: f.version.syncId)
                    ok += 1
                } catch {
                    failed.append(String(localized: "\(f.path) : \(restoreErrorMessage(error))"))
                }
            }
            self.revertPlan = nil
            self.done = String(localized: "\(String(localized: "\(ok) fichiers remis")) comme au \(longDate(plan.date))")
            if !failed.isEmpty { self.error = String(localized: "\(failed.count) échecs :") + "\n" + failed.joined(separator: "\n") }
        }
    }

    /// Waits until the sync protocol sees what DSM just restored: its listing lags behind for a moment.
    private func waitOnNAS(_ path: String) async throws {
        for _ in 0..<30 {
            if try await remote.node(remotePath(path)) != nil { return }
            try await Task.sleep(for: .seconds(1))
        }
        throw RestoreError.notOnNAS
    }

    /// The DSM login sheet: saves the account, then runs again what asked for it. nil when done, else what to show
    /// (`DSMError.otpRequired`: the code field).
    func dsmLogin(user: String, password: String, otp: String?) async -> DSMError? {
        do {
            try await remote.dsmLogin(user, password, otp)
        } catch let e as DSMError {
            return e
        } catch {
            return .api(-1)
        }
        askDSMLogin = false
        if let retry = afterLogin {
            afterLogin = nil
            start { await retry() }
        }
        return nil
    }

    /// Enregistrer une copie…: the version at `dest`, chosen in the save panel (which asked before replacing an
    /// existing file). ponytail: not for a deleted file (the NAS serves it only once restored in place).
    func saveCopy(_ row: FileRow, _ v: VersionRow?, to dest: URL) async {
        await run {
            let replace = exists(dest)
            guard let n = try await self.remote.node(self.remotePath(row.path)) else { throw RestoreError.notOnNAS }
            try await self.fetch(fileId: n.fileId, maxId: try n.maxId, syncId: v?.isCurrent == false ? v?.syncId : nil,
                                 to: dest, replace: replace)
            Self.log.notice("saved a copy of \(row.path, privacy: .private)")
            self.done = String(localized: "Copie enregistrée : \(dest.lastPathComponent)")
        }
    }

    /// Comparer: both versions downloaded to a temp dir removed afterwards, then compared off the main actor. Refused over
    /// 5 MB (ponytail: the limit that keeps the download and the sheet quick; a version of unknown size is let through).
    func compare(_ row: FileRow, _ pair: ComparePair) async throws -> [DiffLine] {
        guard (pair.old.size ?? 0) <= 5_000_000, (pair.new.size ?? 0) <= 5_000_000 else { throw RestoreError.tooLarge }
        guard let n = try await remote.node(remotePath(row.path)) else { throw RestoreError.notOnNAS }
        let fm = FileManager.default, dir = fm.temporaryDirectory.appending(path: UUID().uuidString)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: dir) }
        var urls: [URL?] = []
        for (v, name) in [(pair.old, "old"), (pair.new, "new")] {
            // The NAS sends no data for an empty file.
            guard v.size != 0 else { urls.append(nil); continue }
            let url = dir.appending(path: name)
            try await remote.download(n.fileId, try n.maxId, v.isCurrent ? nil : v.syncId, url)
            urls.append(url)
        }
        let files = urls
        return try await Task.detached {
            let texts = try files.map { url -> String in
                guard let url else { return "" }
                guard let text = decodedText(try Data(contentsOf: url)) else { throw RestoreError.notText }
                return text
            }
            return diffLines(old: texts[0], new: texts[1])
        }.value
    }

    /// The state DB row of `path` once `target` is the backed-up file, re-read every second until `backupWait` ends.
    private func backedUpItem(_ path: String, _ target: URL) async throws -> Item? {
        let db = stateDir.appending(path: "state.sqlite"), deadline = ContinuousClock.now + backupWait
        while true {
            let item = try await Task.detached { try StateDB(url: db).item(path) }.value
            do {
                try checkBackedUp(target, item)
                return item
            } catch RestoreError.unsaved where ContinuousClock.now < deadline {
                progress = String(localized: "En attente de la sauvegarde de \(target.lastPathComponent)…")
                try await Task.sleep(for: .seconds(1))
            }
        }
    }

    /// The restored NAS file (new file_id: found by path) at `d`'s original path.
    private func recoverFile(_ d: DeletedItem) async throws {
        guard let target = safeTarget(root: job.localRoot, relPath: d.path) else { throw RestoreError.outsideRoot }
        if exists(target) { throw RestoreError.exists }
        guard let n = try await remote.node(remotePath(d.path)) else { throw RestoreError.notOnNAS }
        // Parents only once the download succeeded: a refused one leaves no empty folder for the watcher to send.
        let (icloud, parent) = (ICloudGuard(job: job), parentOf(d.path))
        try await fetch(fileId: n.fileId, maxId: try n.maxId, syncId: nil, to: target, replace: false) {
            try createFolders($0.deletingLastPathComponent(), relPath: parent, icloud: icloud)
        }
        Self.log.notice("recovered \(d.path, privacy: .private)")
    }

    /// Downloads into a replacement directory on the target's volume (outside the synced tree), then moves it in
    /// place off the main actor (the coordinator waits for iCloud's file provider). The temp dir is removed whatever
    /// happens. The watcher backs the result up as a new version.
    private func fetch(fileId: String, maxId: UInt64, syncId: UInt64?, to target: URL, replace: Bool,
                       verify: @escaping @Sendable (URL) throws -> Void = { _ in }) async throws {
        let fm = FileManager.default, parent = target.deletingLastPathComponent()
        let dir = try fm.url(for: .itemReplacementDirectory, in: .userDomainMask,
                             appropriateFor: exists(parent) ? parent : job.localRoot, create: true)
        defer { try? fm.removeItem(at: dir) }
        let tmp = dir.appending(path: target.lastPathComponent)
        try await remote.download(fileId, maxId, syncId, tmp)
        try await Task.detached { try coordinatedPlace(tmp, at: target, replace: replace, verify: verify) }.value
    }

    /// Runs a write from the view, kept so closing the window cancels it.
    func start(_ op: @escaping @MainActor () async -> Void) { work = Task { await op() } }
    func cancel() { work?.cancel() }

    private func run(_ op: @escaping @MainActor () async throws -> Void) async {
        guard !busy else { return }
        (busy, error, done) = (true, nil, nil)
        do { try await op() } catch is CancellationError {
            Self.log.notice("restore cancelled")
        } catch DSMError.loginNeeded {
            afterLogin = { [weak self] in await self?.run(op) }
            askDSMLogin = true
        } catch {
            Self.log.error("restore failed: \(error, privacy: .public)")
            self.error = restoreErrorMessage(error)
        }
        // A write changes the rows (a recovered item leaves Supprimés); the messages outlive the reload.
        let (e, d) = (error, done)
        await load()
        await loadVersions()
        (error, done, busy, progress) = (e, d, false, nil)
    }
}
