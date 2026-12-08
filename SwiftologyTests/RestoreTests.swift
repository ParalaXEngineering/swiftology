import Foundation
import SwiftologyEngine
import SprotoKit
import Testing
@testable import Swiftology

// Restore window: pure mappings, the target-path safety check and the actions with injected NAS closures.

private let noon = try! Date("2026-10-06T12:00:00Z", strategy: .iso8601)

@Test func copyNames() {
    let fr = Locale(identifier: "fr_FR")
    #expect(copyName("Schéma_alim_v3.SchDoc", date: noon, locale: fr) == "Schéma_alim_v3 (version du 6 oct.).SchDoc")
    #expect(copyName("Makefile", date: noon, locale: fr) == "Makefile (version du 6 oct.)")
    #expect(copyName("archive.tar.gz", date: noon, locale: fr) == "archive.tar (version du 6 oct.).gz")
    #expect(longDate(noon, locale: fr).hasPrefix("6 octobre 2026"))
    let now = noon.addingTimeInterval(3600)
    #expect(restoreDate(noon, now: now, locale: fr).hasPrefix("Aujourd’hui, "))
    #expect(restoreDate(noon.addingTimeInterval(-86_400), now: now, locale: fr).hasPrefix("Hier, "))
    #expect(restoreDate(noon.addingTimeInterval(-3 * 86_400), now: now, locale: fr).hasPrefix("3 oct. 2026, "))
}

@Test func breadcrumbSegments() {
    #expect(breadcrumb("", rootName: "Projets") == [Crumb(name: "Projets", path: "")])
    #expect(breadcrumb("Alim/v3", rootName: "Projets")
            == [Crumb(name: "Projets", path: ""), Crumb(name: "Alim", path: "Alim"), Crumb(name: "v3", path: "Alim/v3")])
}

@Test func targetMustStayInsideTheRoot() throws {
    let root = tempDir(), outside = tempDir()
    try FileManager.default.createDirectory(at: root.appending(path: "a"), withIntermediateDirectories: true)
    try FileManager.default.createSymbolicLink(at: root.appending(path: "out"), withDestinationURL: outside)
    try FileManager.default.createSymbolicLink(at: root.appending(path: "in"), withDestinationURL: root.appending(path: "a"))
    try FileManager.default.createSymbolicLink(at: root.appending(path: "dangling"),
                                               withDestinationURL: outside.appending(path: "nope"))
    #expect(safeTarget(root: root, relPath: "a/b.txt") == root.appending(path: "a/b.txt"))
    #expect(safeTarget(root: root, relPath: "new/dir/c.txt") != nil)  // parents created later
    #expect(safeTarget(root: root, relPath: "in/b.txt") != nil)  // a symlink that stays inside
    #expect(safeTarget(root: root, relPath: "out/b.txt") == nil)
    #expect(safeTarget(root: root, relPath: "out") == nil)
    #expect(safeTarget(root: root, relPath: "dangling/x") == nil)
    #expect(safeTarget(root: root, relPath: "../x.txt") == nil)
    #expect(safeTarget(root: root, relPath: "a/../../x.txt") == nil)
    #expect(safeTarget(root: root, relPath: "/etc/passwd") == nil)
    #expect(safeTarget(root: root, relPath: "") == nil)
    #expect(safeTarget(root: root.appending(path: "missing"), relPath: "x") == nil)
}

@Test func versionRowsFromListVersion() {
    let items: [PValue] = [
        ["sync_id": 42, "mtime": ["mtime": 1_791_288_000], "file": ["size": 41_000_000], "client_id": "MacBook Pro"],
        ["sync_id": 30, "mtime": 1_791_200_000, "file": ["size": 40_700_000], "client_id": 7],
        ["no_sync_id": 1],
    ]
    let rows = versionRows(items)
    #expect(rows == [
        VersionRow(syncId: 42, date: Date(timeIntervalSince1970: 1_791_288_000), size: 41_000_000, device: "MacBook Pro", isCurrent: true),
        VersionRow(syncId: 30, date: Date(timeIntervalSince1970: 1_791_200_000), size: 40_700_000, device: "7", isCurrent: false),
    ])
    #expect(versionRows(items, deleted: true).allSatisfy { !$0.isCurrent })
}

private func deletedItem(_ path: String, kind: Kind = .file, id: String = "f9", syncId: UInt64 = 9) -> DeletedItem {
    DeletedItem(path: path, fileId: id, syncId: syncId, kind: kind, size: 3, removedAt: noon)
}

@Test func deletedItemsShowNextToLiveOnes() {
    let items = [Item(path: "P/a.txt", kind: .file, size: 1, mtimeNs: 1_000_000_000, state: .synced),
                 Item(path: "P/Sub", kind: .dir, state: .synced),
                 Item(path: "P/.DS_Store", kind: .file, state: .excluded),
                 Item(path: "P/Sub/deep.txt", kind: .file, state: .synced)]
    let deleted = [deletedItem("P/old.txt"), deletedItem("P/Gone", kind: .dir), deletedItem("P/Gone/x.txt"),
                   deletedItem("P/Sub/y.txt"), deletedItem("Q/z.txt")]
    let rows = folderRows(items: items, deleted: DeletedIndex(deleted), folder: "P", search: "")
    // Live Sub once (it holds y.txt), the deleted folder Gone once, as itself.
    #expect(rows.map(\.path) == ["P/Gone", "P/Sub", "P/a.txt", "P/old.txt"])
    #expect(rows.map { $0.deleted != nil } == [true, false, false, true])
    #expect(folderRows(items: [], deleted: DeletedIndex(deleted), folder: "P/Gone", search: "").map(\.path) == ["P/Gone/x.txt"])
    #expect(folderRows(items: items, deleted: DeletedIndex(deleted), folder: "P", search: "OLD").map(\.path) == ["P/old.txt"])
    // Q is only in the journal: a plain folder row leads to z.txt.
    let top = folderRows(items: [], deleted: DeletedIndex(deleted), folder: "", search: "")
    #expect(top.map(\.path) == ["P", "Q"])
    #expect(top.allSatisfy { $0.isDir && $0.deleted == nil })
    let index = DeletedIndex(deleted)
    #expect(index.holdsDeleted("") && index.holdsDeleted("P") && index.holdsDeleted("P/Sub") && index.holdsDeleted("Q"))
    #expect(!index.holdsDeleted("P/Other") && !index.holdsDeleted("P/a.txt"))
}

@Test func folderTreeHoldsLiveAndDeletedFolders() {
    let items = [Item(path: "A", kind: .dir, state: .synced), Item(path: "A/b", kind: .dir, state: .synced),
                 Item(path: "A/f.txt", kind: .file, state: .synced), Item(path: "X", kind: .dir, state: .excluded)]
    let deleted = [deletedItem("A/Gone", kind: .dir), deletedItem("A/Gone/x.txt"), deletedItem("Q/R/z.txt")]
    let tree = folderTree(items: items, deleted: deleted)
    #expect(tree.map(\.path) == ["A", "Q"])
    #expect(tree[0].children.map(\.path) == ["A/b", "A/Gone"])
    #expect(tree[0].children.map(\.deleted) == [false, true])
    #expect(tree[1].children.map(\.path) == ["Q/R"])
    #expect(!tree[1].deleted && tree[1].children[0].children.isEmpty)
}

@Test func restoreRequestForAFileOnDisk() throws {
    let dir = FileManager.default.temporaryDirectory.appending(path: "swiftology-service-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: dir) }
    let (a, b) = (dir.appending(path: "A"), dir.appending(path: "AB"))
    try FileManager.default.createDirectory(at: a.appending(path: "Sub"), withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: b, withIntermediateDirectories: true)
    let jobs = [JobConfig(id: "a", localRoot: a, viewId: 4, remoteRoot: "/test/a"),
                JobConfig(id: "b", localRoot: b, viewId: 4, remoteRoot: "/test/b")]
    #expect(restoreRequest(forFile: a.appending(path: "Sub/Sche\u{301}ma.txt"), jobs: jobs)
            == RestoreRequest(jobId: "a", path: "Sub/Schéma.txt"))
    #expect(restoreRequest(forFile: a, jobs: jobs) == RestoreRequest(jobId: "a", path: ""))
    #expect(restoreRequest(forFile: b.appending(path: "x"), jobs: jobs)?.jobId == "b")  // AB is not under A
    #expect(restoreRequest(forFile: dir.appending(path: "other.txt"), jobs: jobs) == nil)
}

@Test func windowURLs() {
    #expect(windowRoute(URL(string: "swiftology://window/backups")!) == "backups")
    #expect(windowRoute(URL(string: "swiftology://window/about")!) == "about")
    #expect(windowRoute(URL(string: "swiftology://window/login")!) == nil)
    #expect(windowRoute(URL(string: "swiftology://restore?job=j1")!) == nil)
}

@Test func restoreURLs() {
    #expect(parseRestoreURL(URL(string: "swiftology://restore?job=j1&path=Projets/Sch%C3%A9ma.txt")!)
            == RestoreRequest(jobId: "j1", path: "Projets/Schéma.txt"))
    #expect(parseRestoreURL(URL(string: "swiftology://restore?job=j1")!) == RestoreRequest(jobId: "j1", path: ""))
    #expect(parseRestoreURL(URL(string: "swiftology://restore?path=a")!) == nil)
    #expect(parseRestoreURL(URL(string: "swiftology://other?job=j1")!) == nil)
    #expect(parseRestoreURL(URL(string: "https://restore?job=j1")!) == nil)
}

private nonisolated final class Calls: @unchecked Sendable {
    private var items: [String] = []
    private let lock = NSLock()
    func add(_ s: String) { lock.withLock { items.append(s) } }
    var log: [String] { lock.withLock { items } }
}

private nonisolated final class NASState: @unchecked Sendable {
    private let lock = NSLock()
    private var gone: Set<String>, account: Bool
    init(gone: Set<String>, account: Bool) { (self.gone, self.account) = (gone, account) }
    private var lagging: Set<String> = []
    /// A restored path shows only from the second lookup on, as the sync listing lags behind DSM.
    func isGone(_ path: String) -> Bool {
        lock.withLock {
            if lagging.remove(path) != nil { return true }
            return gone.contains { path == $0 || path.hasPrefix($0 + "/") }
        }
    }
    func bringBack(_ path: String) { lock.withLock { _ = gone.remove(path); lagging.insert(path) } }
    var hasAccount: Bool {
        get { lock.withLock { account } }
        set { lock.withLock { account = newValue } }
    }
}

/// A restore model over a temp job root whose NAS closures record their calls. A node's file_id is its name without
/// extension; download writes `content`, or fails the MD4 check for the file ids in `failing`. The NAS paths in
/// `gone` (and below) are removed until restoreRemoved brings them back, which needs a DSM login when `dsmAccount`
/// is false (dsmLogin saves one).
private func restoreModel(content: String = "v3", failing: Set<String> = [], gone: Set<String> = [],
                          dsmAccount: Bool = true, versions: [String: [PValue]] = [:]) -> (RestoreModel, root: URL, calls: Calls) {
    let root = tempDir(), calls = Calls(), nas = NASState(gone: gone, account: dsmAccount)
    let job = JobConfig(id: "job-1", localRoot: root, viewId: 4, remoteRoot: "/test/relais")
    let remote = RestoreRemote(
        listVersions: { versions[$0] ?? [] },
        download: { id, maxId, target, dest in
            calls.add("download \(id) \(maxId) \(target.map(String.init) ?? "-") \(dest.lastPathComponent) \(dest.deletingLastPathComponent().path)")
            if failing.contains(id) { throw SprotoError.hashMismatch }
            try Data(content.utf8).write(to: dest)
        },
        node: { path in
            calls.add("node \(path)")
            if nas.isGone(path) { return nil }
            let id = ((path as NSString).lastPathComponent as NSString).deletingPathExtension
            return Node(["path": .string(path), "file_id": .string(id), "sync_id": 50, "max_id": 60, "file_type": "file"])
        },
        restoreRemoved: { path, fileId in
            guard nas.hasAccount else { throw DSMError.loginNeeded }
            calls.add("restore \(path) \(fileId)")
            nas.bringBack(path)
        },
        dsmLogin: { user, password, otp in
            calls.add("dsm login \(user)")
            nas.hasAccount = true
        })
    let model = RestoreModel(job: job, stateDir: tempDir(), remote: remote)
    model.backupWait = .zero
    return (model, root, calls)
}

private func row(_ path: String, deleted: DeletedItem? = nil) -> FileRow {
    FileRow(path: path, isDir: deleted?.kind == .dir, size: 3, modified: nil, deleted: deleted)
}

/// Writes `content` at `path` and records it in the job's state DB with its on-disk stats, as the engine does after
/// an upload; then the model reloads.
private func backedUp(_ model: RestoreModel, _ root: URL, _ path: String, _ content: String,
                      state: Item.State = .synced) async throws {
    let url = root.appending(path: path)
    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data(content.utf8).write(to: url)
    var st = stat()
    lstat(url.path, &st)
    try StateDB(url: model.stateDir.appending(path: "state.sqlite")).upsert(Item(
        path: path, kind: .file, size: Int64(st.st_size),
        mtimeNs: Int64(st.st_mtimespec.tv_sec) * 1_000_000_000 + Int64(st.st_mtimespec.tv_nsec), state: state))
    await model.load()
}

/// Journal remove lines, as the engine writes them; then the model reloads.
private func journalRemoves(_ model: RestoreModel, _ items: [(path: String, id: String, kind: String)]) async throws {
    let lines = items.map {
        #"{"ts":"2026-10-06T12:00:00Z","action":"remove","path":"\#($0.path)","result":"ok","fileId":"\#($0.id)","syncId":9,"kind":"\#($0.kind)"}"#
    }
    try (lines.joined(separator: "\n") + "\n").write(to: model.stateDir.appending(path: "journal.jsonl"), atomically: true, encoding: .utf8)
    await model.load()
}

@Test func restoreReplacesTheFileInPlace() async throws {
    let (model, root, calls) = restoreModel()
    let target = root.appending(path: "a/b.txt")
    try await backedUp(model, root, "a/b.txt", "old")
    let v = VersionRow(syncId: 30, date: noon, size: 2, device: "", isCurrent: false)
    await model.restore(row("a/b.txt"), v)
    #expect(model.error == nil && model.done?.hasPrefix("Version du ") == true)
    #expect(try String(contentsOf: target, encoding: .utf8) == "v3")
    let log = calls.log
    #expect(log.first == "node /test/relais/a/b.txt")
    let parts = try #require(log.last?.split(separator: " ", maxSplits: 5).map(String.init))
    #expect(parts[0...4] == ["download", "b", "60", "30", "b.txt"])
    // Downloaded outside the job folder, and the temp dir is gone.
    #expect(!parts[5].hasPrefix(root.resolvingSymlinksInPath().path) && !parts[5].hasPrefix(root.path))
    #expect(!FileManager.default.fileExists(atPath: parts[5]))
}

@Test func restoreRefusesATargetOutsideTheRoot() async throws {
    let (model, root, calls) = restoreModel()
    try FileManager.default.createSymbolicLink(at: root.appending(path: "out"), withDestinationURL: tempDir())
    let v = VersionRow(syncId: 30, date: noon, size: 2, device: "", isCurrent: false)
    for path in ["../x.txt", "out/x.txt"] {
        await model.restore(row(path), v)
        #expect(model.error == "Emplacement refusé : il sort du dossier sauvegardé.")
    }
    #expect(calls.log.isEmpty)
}

@Test func recoverWritesAtTheOriginalPathButNeverOverAFile() async throws {
    let (model, root, calls) = restoreModel(content: "back", gone: ["/test/relais/new/c.txt"])
    await model.recover(row("new/c.txt", deleted: deletedItem("new/c.txt", id: "5", syncId: 14)))
    #expect(model.error == nil)
    #expect(try String(contentsOf: root.appending(path: "new/c.txt"), encoding: .utf8) == "back")
    // Restored on the NAS first, then downloaded by its new file_id, found by path.
    #expect(calls.log.contains("restore /test/relais/new/c.txt 5"))
    #expect(calls.log.last?.hasPrefix("download c 60 - c.txt ") == true)

    try Data("mine".utf8).write(to: root.appending(path: "here.txt"))
    await model.recover(row("here.txt", deleted: deletedItem("here.txt")))
    #expect(model.error == "Un fichier existe déjà à cet emplacement. Utilisez « Enregistrer une copie… ».")
    #expect(try String(contentsOf: root.appending(path: "here.txt"), encoding: .utf8) == "mine")
    #expect(calls.log.count { $0.hasPrefix("download") } == 1)
}

@Test func saveCopyGoesToTheChosenFile() async throws {
    let (model, _, calls) = restoreModel()
    let dest = tempDir().appending(path: "b (version du 6 oct.).txt")
    await model.saveCopy(row("a/b.txt"), VersionRow(syncId: 30, date: noon, size: 2, device: "", isCurrent: false), to: dest)
    #expect(model.error == nil)
    #expect(try String(contentsOf: dest, encoding: .utf8) == "v3")
    #expect(calls.log.last?.hasPrefix("download b 60 30 b (version") == true)
}

@Test func restoreNeverOverwritesWhatIsNotBackedUp() async throws {
    let (model, root, calls) = restoreModel()
    let v = VersionRow(syncId: 30, date: noon, size: 2, device: "", isCurrent: false)
    let unsaved = "Ce fichier a des modifications pas encore sauvegardées ; utilisez « Enregistrer une copie… »."
    // Edited since the last upload (the DB row still has the old stats).
    try await backedUp(model, root, "edited.txt", "old")
    try Data("new edit".utf8).write(to: root.appending(path: "edited.txt"))
    await model.restore(row("edited.txt"), v)
    #expect(model.error == unsaved)
    #expect(try String(contentsOf: root.appending(path: "edited.txt"), encoding: .utf8) == "new edit")
    // Not uploaded yet (pending), or never in the DB.
    try await backedUp(model, root, "pending.txt", "p", state: .pending)
    await model.restore(row("pending.txt"), v)
    #expect(model.error == unsaved)
    try Data("x".utf8).write(to: root.appending(path: "untracked.txt"))
    await model.restore(row("untracked.txt"), v)
    #expect(model.error == unsaved)
    // Replaced on disk by a folder of the same name, not synced yet.
    try await backedUp(model, root, "f.txt", "file")
    try FileManager.default.removeItem(at: root.appending(path: "f.txt"))
    try FileManager.default.createDirectory(at: root.appending(path: "f.txt"), withIntermediateDirectories: true)
    try Data("inner".utf8).write(to: root.appending(path: "f.txt/inner.txt"))
    await model.restore(row("f.txt"), v)
    #expect(model.error == "Un dossier occupe maintenant cet emplacement ; utilisez « Enregistrer une copie… ».")
    #expect(try String(contentsOf: root.appending(path: "f.txt/inner.txt"), encoding: .utf8) == "inner")
    #expect(!calls.log.contains { $0.hasPrefix("download") })
}

@Test func restoreWaitsForTheBackup() async throws {
    let (model, root, _) = restoreModel()
    model.backupWait = .seconds(10)
    try await backedUp(model, root, "w.txt", "mine", state: .pending)
    // The runner uploads it a moment later.
    _ = Task {
        try await Task.sleep(for: .milliseconds(1500))
        try await backedUp(model, root, "w.txt", "mine")
    }
    await model.restore(row("w.txt"), VersionRow(syncId: 30, date: noon, size: 2, device: "", isCurrent: false))
    #expect(model.error == nil)
    #expect(try String(contentsOf: root.appending(path: "w.txt"), encoding: .utf8) == "v3")
}

@Test func aFailedDownloadChangesNothing() async throws {
    let (model, root, _) = restoreModel(failing: ["b", "c"])
    try await backedUp(model, root, "a/b.txt", "old")
    await model.restore(row("a/b.txt"), VersionRow(syncId: 30, date: noon, size: 2, device: "", isCurrent: false))
    #expect(model.error == "Le fichier reçu ne correspond pas à l’empreinte du NAS ; rien n’a été modifié.")
    #expect(try String(contentsOf: root.appending(path: "a/b.txt"), encoding: .utf8) == "old")
    // No parent folder is left behind for the watcher to send.
    await model.recover(row("new/sub/c.txt", deleted: deletedItem("new/sub/c.txt", id: "5")))
    #expect(model.error != nil)
    #expect(!exists(root.appending(path: "new")))
}

@Test func recoverLeavesTheDeletedList() async throws {
    let (model, _, calls) = restoreModel(content: "back", gone: ["/test/relais/c.txt"])
    try await journalRemoves(model, [("c.txt", "5", "file")])
    let d = try #require(model.deleted.first)
    await model.recover(row("c.txt", deleted: d))
    #expect(model.error == nil && model.done?.hasPrefix("c.txt récupéré") == true)
    #expect(calls.log.last?.hasPrefix("download c 60 - c.txt ") == true)
    // Back on disk: no longer listed as deleted, so Récupérer is not offered again.
    #expect(model.deleted.isEmpty)
}

@Test func folderRecoveryReportsEachFailureAndRecreatesEmptyFolders() async throws {
    let (model, root, calls) = restoreModel(failing: ["bad"], gone: ["/test/relais/D", "/test/relais/E"])
    try await journalRemoves(model, [("D", "d", "dir"), ("D/bad.txt", "bad", "file"), ("D/ok.txt", "ok", "file"),
                                     ("E", "e", "dir"), ("E/Sub", "s", "dir")])
    let gone = Dictionary(uniqueKeysWithValues: model.deleted.map { ($0.path, $0) })
    await model.recover(row("D", deleted: gone["D"]))
    #expect(model.done == "1 fichier récupéré dans D")
    #expect(model.error == "1 échec :\nD/bad.txt : Le fichier reçu ne correspond pas à l’empreinte du NAS ; rien n’a été modifié.")
    #expect(exists(root.appending(path: "D/ok.txt")) && !exists(root.appending(path: "D/bad.txt")))
    // The failed file stays recoverable.
    #expect(model.deleted.map(\.path) == ["D/bad.txt", "E", "E/Sub"])
    // One NAS restore for the whole folder.
    #expect(calls.log.filter { $0.hasPrefix("restore") } == ["restore /test/relais/D d"])
    // A folder with no files: the folders come back.
    await model.recover(row("E", deleted: gone["E"]))
    #expect(model.error == nil && model.done == "Dossier E récupéré")
    var isDir: ObjCBool = false
    #expect(FileManager.default.fileExists(atPath: root.appending(path: "E/Sub").path, isDirectory: &isDir) && isDir.boolValue)
}

@Test func recoverAsksForTheDSMAccountOnceThenGoesOn() async throws {
    let (model, root, calls) = restoreModel(content: "back", gone: ["/test/relais/c.txt"], dsmAccount: false)
    let r = row("c.txt", deleted: deletedItem("c.txt", id: "5"))
    await model.recover(r)
    #expect(model.askDSMLogin && model.error == nil)
    #expect(!calls.log.contains { $0.hasPrefix("download") })
    #expect(await model.dsmLogin(user: "me", password: "pw", otp: nil) == nil)
    #expect(!model.askDSMLogin)
    for _ in 0..<100 where model.done == nil { try await Task.sleep(for: .milliseconds(20)) }
    #expect(try String(contentsOf: root.appending(path: "c.txt"), encoding: .utf8) == "back")
    #expect(calls.log.contains("dsm login me") && calls.log.contains("restore /test/relais/c.txt 5"))
}

private func version(_ syncId: UInt64, ctime: Int) -> PValue {
    ["sync_id": .int(syncId), "ctime": .int(UInt64(ctime)), "mtime": ["mtime": .int(UInt64(ctime - 5))], "file": ["size": 3]]
}

@Test func versionAtPicksWhatTheNASHeldAtThatDate() {
    let items = [version(30, ctime: 3000), version(20, ctime: 2000), version(10, ctime: 1000)]
    #expect(versionAt(items, Date(timeIntervalSince1970: 3500)) == .unchanged)
    #expect(versionAt(items, Date(timeIntervalSince1970: 3000)) == .unchanged)
    guard case .revert(let v) = versionAt(items, Date(timeIntervalSince1970: 2500)) else { return #expect(Bool(false)) }
    #expect(v.syncId == 20 && !v.isCurrent)
    #expect(versionAt(items, Date(timeIntervalSince1970: 500)) == .absent)
    #expect(versionAt([], .now) == .absent)
}

@Test func deletedSinceSkipsWhatAFolderBringsBack() {
    let old = DeletedItem(path: "P/old.txt", fileId: "o", syncId: 1, kind: .file, size: 1, removedAt: Date(timeIntervalSince1970: 100))
    let gone = [old, deletedItem("P/D", kind: .dir), deletedItem("P/D/x.txt"), deletedItem("P/y.txt"), deletedItem("Q/z.txt")]
        .sorted { $0.path < $1.path }  // as deletedItems(journal:) returns them
    #expect(deletedSince(gone, under: "P", after: Date(timeIntervalSince1970: 1000)).map(\.path) == ["P/D", "P/y.txt"])
    #expect(deletedSince(gone, under: "", after: Date(timeIntervalSince1970: 50)).map(\.path) == ["P/D", "P/old.txt", "P/y.txt", "Q/z.txt"])
}

@Test func folderRevertPreviewsThenApplies() async throws {
    let (model, root, calls) = restoreModel(content: "old", gone: ["/test/relais/P/c.txt"], versions: [
        "/test/relais/P/a.txt": [version(30, ctime: 3000), version(20, ctime: 2000)],
        "/test/relais/P/same.txt": [version(15, ctime: 1500)],
    ])
    try await backedUp(model, root, "P/a.txt", "new")
    try await backedUp(model, root, "P/same.txt", "s")
    try await backedUp(model, root, "P/fresh.txt", "f")  // no version at that date
    try await journalRemoves(model, [("P/c.txt", "5", "file")])  // removed now, after the date
    await model.analyzeRevert("P", at: Date(timeIntervalSince1970: 2500))
    let plan = try #require(model.revertPlan)
    #expect(plan.revert.map(\.path) == ["P/a.txt"] && plan.revert[0].version.syncId == 20)
    #expect(plan.recover.map(\.path) == ["P/c.txt"])
    #expect(plan.absent == ["P/fresh.txt"] && plan.unchanged == 1)
    #expect(!calls.log.contains { $0.hasPrefix("download") || $0.hasPrefix("restore") })  // a preview writes nothing

    await model.applyRevert()
    #expect(model.error == nil && model.revertPlan == nil)
    #expect(try String(contentsOf: root.appending(path: "P/a.txt"), encoding: .utf8) == "old")
    #expect(try String(contentsOf: root.appending(path: "P/c.txt"), encoding: .utf8) == "old")
    #expect(try String(contentsOf: root.appending(path: "P/fresh.txt"), encoding: .utf8) == "f")
    #expect(calls.log.contains { $0.hasPrefix("download a 60 20 a.txt") })
}

@Test func foldersSwiftologyCreatesGetTheICloudAttributeFirst() throws {
    let root = tempDir()
    let icloud = ICloudGuard(root: root, patterns: ICloudGuard.presets)
    try createFolders(root.appending(path: "p/.venv/lib"), relPath: "p/.venv/lib", icloud: icloud)
    #expect(ICloudGuard.isMarked(root.appending(path: "p/.venv")))
    #expect(!ICloudGuard.isMarked(root.appending(path: "p")) && !ICloudGuard.isMarked(root.appending(path: "p/.venv/lib")))
    try createFolders(root.appending(path: "q/node_modules"), relPath: "q/node_modules", icloud: nil)
    #expect(!ICloudGuard.isMarked(root.appending(path: "q/node_modules")))
}

private func version(_ id: UInt64, size: Int64? = 3, current: Bool = false) -> VersionRow {
    VersionRow(syncId: id, date: nil, size: size, device: "", isCurrent: current)
}

@Test func comparePairs() {
    let (a, b, c) = (version(3, current: true), version(2), version(1))
    #expect(comparePair([a, b, c], selected: c) == ComparePair(old: c, new: a))
    #expect(comparePair([a, b, c], selected: a) == ComparePair(old: b, new: a))
    #expect(comparePair([a], selected: a) == nil)
    #expect(comparePair([a, b], selected: nil) == nil)
}

@Test func textCandidates() {
    for name in ["a.txt", "a.swift", "a.json", "a.ts", "Makefile", ".gitignore", "a.SchDoc"] { #expect(mayBeText(name), "\(name)") }
    for name in ["a.png", "a.zip", "a.pdf", "a.mov"] { #expect(!mayBeText(name), "\(name)") }
    #expect(decodedText(Data("é".utf8)) == "é")
    #expect(decodedText(Data([0xE9])) == "é")  // Latin-1
    #expect(decodedText(Data([0xFF, 0xFE, 0x61, 0x00])) == "a")
    #expect(decodedText(Data([0x61, 0x00, 0x62])) == nil)
}

@Test func unifiedDiff() {
    #expect(diffLines(old: "a\nb", new: "a\nb").isEmpty)
    let old = (1...20).map { "l\($0)" }
    var new = old
    new[9] = "changed"
    new.insert("added", at: 15)
    let lines = diffLines(old: old.joined(separator: "\n"), new: new.joined(separator: "\n"), context: 1)
    #expect(lines.map(\.kind) == [.gap(8), .same, .removed, .added, .same, .gap(3), .same, .added, .same, .gap(4)])
    #expect(lines[2] == DiffLine(kind: .removed, old: 10, text: "l10"))
    #expect(lines[3] == DiffLine(kind: .added, new: 10, text: "changed"))
    #expect(lines[7] == DiffLine(kind: .added, new: 16, text: "added"))
    #expect(lines[8] == DiffLine(kind: .same, old: 16, new: 17, text: "l16"))
    #expect(diffLines(old: "", new: "a").map(\.kind) == [.removed, .added])
    // Past the matcher's limit: the changed region as a block, the common ends kept out of it.
    let many = (0..<3000).map(String.init)
    let big = diffLines(old: (["top"] + many).joined(separator: "\n"), new: (["top"] + many.map { "x" + $0 }).joined(separator: "\n"), context: 0)
    #expect(big.first?.kind == .gap(1))
    #expect(big.count { $0.kind == .removed } == 3000 && big.count { $0.kind == .added } == 3000)
}

@MainActor @Test func compareDownloadsBothVersions() async throws {
    let (model, _, calls) = restoreModel(content: "same\n")
    let pair = ComparePair(old: version(7), new: version(9, current: true))
    #expect(try await model.compare(row("a.txt"), pair).isEmpty)
    let downloads = calls.log.filter { $0.hasPrefix("download") }
    #expect(downloads.count == 2 && downloads[0].hasPrefix("download a 60 7 old") && downloads[1].hasPrefix("download a 60 - new"))
    let dir = String(downloads[0].split(separator: " ").last ?? "")
    #expect(!FileManager.default.fileExists(atPath: dir))
    // An empty version is not downloaded (the NAS sends no data for it).
    let empty = ComparePair(old: version(7, size: 0), new: version(9, current: true))
    #expect(try await model.compare(row("a.txt"), empty).map(\.kind).contains(.added))
    await #expect(throws: RestoreError.tooLarge) {
        try await model.compare(row("a.txt"), ComparePair(old: version(7, size: 5_000_001), new: version(9, current: true)))
    }
    let (binary, _, _) = restoreModel(content: "a\0b")
    await #expect(throws: RestoreError.notText) { try await binary.compare(row("a.bin"), pair) }
}
