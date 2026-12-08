import Foundation
import SprotoKit
import Testing
@testable import SwiftologyEngine

@Suite struct ConfigTests {
    @Test func decodesPlainPathAndDefaults() throws {
        let json = #"{"id": "j", "localRoot": "/tmp/x", "viewId": 4, "remoteRoot": "/test/relais-job"}"#
        let j = try JSONDecoder().decode(JobConfig.self, from: Data(json.utf8))
        #expect(j.localRoot.isFileURL && j.localRoot.path == "/tmp/x")
        #expect(j.exclusions == [] && j.downloadICloudFiles && j.deletionThreshold == 500)
        let back = try JSONDecoder().decode(JobConfig.self, from: JSONEncoder().encode(j))
        #expect(back == j)
        #expect(j.defaultStateDir.path.hasSuffix("Library/Application Support/Swiftology/jobs/j"))
    }
}

@Suite struct ExclusionsTests {
    let x = Exclusions(JobConfig.presets + ["build/", "docs/*.md", "*.tmp"])

    @Test func presets() {
        #expect(x.isExcluded(".git", isDir: true))
        #expect(x.isExcluded("a/.git/config", isDir: false))
        #expect(x.isExcluded("web/node_modules/react/index.js", isDir: false))
        #expect(x.isExcluded("p/.venv", isDir: true) && x.isExcluded("p/__pycache__/m.pyc", isDir: false))
        #expect(x.isExcluded(".DS_Store", isDir: false) && x.isExcluded("a/b/.DS_Store", isDir: false))
        #expect(x.isExcluded("a/.photo.jpg.icloud", isDir: false))
        #expect(!x.isExcluded("a/git/config", isDir: false))
    }

    @Test func escapingLiteralPathsPreservesMetacharactersAndNFC() {
        let path = "cafe\u{301}/" + #"[notes]*?\draft"#
        let escaped = escapeGlob(path)
        #expect(escaped == #"café/\[notes\]\*\?\\draft"#)
        let rule = Exclusions([escaped])
        #expect(rule.matches(path.precomposedStringWithCanonicalMapping, isDir: false))
        #expect(!rule.matches("café/nanythingdraft", isDir: false))
        #expect(escapeGlob("plain/path") == "plain/path")
    }

    @Test func threePatternKinds() {
        // "name/": directories only, by basename, with everything below.
        #expect(x.isExcluded("build", isDir: true) && x.isExcluded("src/build/out.o", isDir: false))
        #expect(!x.isExcluded("build", isDir: false))
        // With a "/": the relative path, "*" not crossing "/".
        #expect(x.isExcluded("docs/a.md", isDir: false))
        #expect(!x.isExcluded("docs/sub/a.md", isDir: false) && !x.isExcluded("other/docs/a.md", isDir: false))
        // Otherwise: the basename anywhere.
        #expect(x.isExcluded("a/b/c.tmp", isDir: false) && !x.isExcluded("a/b/c.txt", isDir: false))
    }

    @Test func excludedDirsAreNotDescended() throws {
        let root = try tempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        try write(root, "node_modules/x/y.js", "y")
        try write(root, "build/out.o", "o")
        try write(root, "keep.txt", "k")
        let entries = try Scanner(root: root, exclusions: x).scan()
        #expect(Set(entries.map(\.relPath)) == ["node_modules", "build", "keep.txt"])
        #expect(entries.filter(\.excluded).map(\.relPath).sorted() == ["build", "node_modules"])
    }
}

@Suite struct StateDBTests {
    func open() throws -> (StateDB, URL) {
        let dir = try tempDir()
        let url = dir.appendingPathComponent("sub/state.sqlite")
        return (try StateDB(url: url), url)
    }

    @Test func schemaAndWAL() throws {
        let (_, url) = try open()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent().deletingLastPathComponent()) }
        let raw = try SQLite(path: url.path)
        #expect(try raw.query("SELECT name FROM sqlite_master WHERE type = 'table' ORDER BY name").map { $0[0].text }
            == ["item", "meta"])
        #expect(try raw.query("PRAGMA journal_mode")[0][0].text == "wal")
        let cols = try raw.query("PRAGMA table_info(item)").map { $0[1].text ?? "" }
        #expect(cols == ["path", "kind", "inode", "size", "mtime_ns", "md4", "file_id", "sync_id", "state", "issue_kind",
                         "issue_msg", "attempts", "retry_at"])
    }

    @Test func crud() throws {
        let (db, url) = try open()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent().deletingLastPathComponent()) }
        let a = Item(path: "a.txt", kind: .file, inode: UInt64.max, size: 3, mtimeNs: 1_700_000_000_123_456_789,
                     md4: "h", fileId: "42", syncId: 7, state: .synced)
        let b = Item(path: "d", kind: .dir, state: .issue, issueKind: "permission", issueMsg: "denied", attempts: 2,
                     retryAt: 99)
        try db.upsert(a)
        try db.upsert(b)
        #expect(try db.item("a.txt") == a)
        #expect(try db.all() == [a, b])
        #expect(try db.items(state: .issue) == [b])
        #expect(try db.issueCounts() == ["permission": 1])
        var a2 = a
        a2.syncId = 8
        try db.upsert(a2)
        #expect(try db.item("a.txt")?.syncId == 8)
        try db.delete("a.txt")
        #expect(try db.item("a.txt") == nil)
        try db.setMeta("k", "v")
        #expect(try db.meta("k") == "v")
        try db.setMeta("k", nil)
        #expect(try db.meta("k") == nil)
    }

    @Test func treesMoveAndDelete() throws {
        let (db, url) = try open()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent().deletingLastPathComponent()) }
        for p in ["a", "a/x", "a/y/z", "ab", "a_b%"] { try db.upsert(Item(path: p, kind: .file, state: .synced)) }
        #expect(try db.items(under: "a").map(\.path) == ["a", "a/x", "a/y/z"])
        try db.move("a", to: "c")
        #expect(try db.all().map(\.path) == ["a_b%", "ab", "c", "c/x", "c/y/z"])
        try db.deleteTree("c")
        #expect(try db.all().map(\.path) == ["a_b%", "ab"])
        try db.deleteTree("")
        #expect(try db.all().isEmpty)
    }

    @Test func transactionRollsBack() throws {
        let (db, url) = try open()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent().deletingLastPathComponent()) }
        struct Boom: Error {}
        #expect(throws: Boom.self) {
            try db.transaction {
                try db.upsert(Item(path: "a", kind: .file, state: .synced))
                throw Boom()
            }
        }
        #expect(try db.item("a") == nil)
        try db.transaction { try db.upsert(Item(path: "b", kind: .file, state: .synced)) }
        #expect(try db.item("b") != nil)
    }

    @Test func pathsAreNFC() throws {
        let (db, url) = try open()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent().deletingLastPathComponent()) }
        let nfd = "/Schéma été/ü.txt".decomposedStringWithCanonicalMapping
        try db.upsert(Item(path: nfd, kind: .file, state: .synced))
        let stored = try #require(try db.all().first?.path)
        #expect(stored.unicodeScalars.elementsEqual("Schéma été/ü.txt".precomposedStringWithCanonicalMapping.unicodeScalars))
        #expect(try db.item("Schéma été/ü.txt".precomposedStringWithCanonicalMapping) != nil)
        #expect(try db.item(nfd) != nil)
    }
}

@Suite struct ScannerTests {
    @Test func entriesAndInodes() throws {
        let root = try tempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let a = try write(root, "a.txt", "hello")
        try write(root, "sub/deep/c.txt", "c")
        try write(root, "node_modules/m.js", "m")
        try write(root, ".DS_Store", "x")
        try write(root, "Été.txt".decomposedStringWithCanonicalMapping, "e")
        try FileManager.default.createSymbolicLink(atPath: root.appendingPathComponent("link").path,
                                                   withDestinationPath: "/etc")
        let scanner = Scanner(root: root, exclusions: Exclusions(JobConfig.presets))
        let entries = try scanner.scan()
        let by = Dictionary(uniqueKeysWithValues: entries.map { ($0.relPath, $0) })
        #expect(Set(by.keys) == ["a.txt", "sub", "sub/deep", "sub/deep/c.txt", "node_modules", ".DS_Store", "link",
                                 "Été.txt".precomposedStringWithCanonicalMapping])
        let attrs = try FileManager.default.attributesOfItem(atPath: a.path)
        #expect(by["a.txt"]?.inode == (attrs[.systemFileNumber] as? NSNumber)?.uint64Value)
        #expect(by["a.txt"]?.size == 5 && by["a.txt"]?.kind == .file && by["a.txt"]?.isEvicted == false)
        let mtime = try #require(attrs[.modificationDate] as? Date)
        #expect(abs(Double(by["a.txt"]!.mtimeNs) / 1e9 - mtime.timeIntervalSince1970) < 0.001)
        #expect(by["sub"]?.kind == .dir && by["link"]?.kind == .symlink)
        #expect(by["node_modules"]?.excluded == true && by[".DS_Store"]?.excluded == true && by["a.txt"]?.excluded == false)

        #expect(try scanner.refresh("a.txt") == by["a.txt"])
        #expect(try scanner.refresh("missing.txt") == nil)
        #expect(try scanner.refresh("node_modules/m.js")?.excluded == true)
        #expect(Set(try scanner.scan("sub").map(\.relPath)) == ["sub/deep", "sub/deep/c.txt"])
    }

    @Test func unreadableDirAndMissingRootAreErrorsNotDeletions() throws {
        let root = try tempDir()
        let locked = root.appendingPathComponent("locked")
        defer {
            chmod(locked.path, 0o755)
            try? FileManager.default.removeItem(at: root)
        }
        try write(root, "locked/b.txt", "b")
        try write(root, "ok/a.txt", "a")
        #expect(chmod(locked.path, 0) == 0)
        let scanner = Scanner(root: root, exclusions: Exclusions([]))
        let by = Dictionary(uniqueKeysWithValues: try scanner.scan().map { ($0.relPath, $0) })
        #expect(Set(by.keys) == ["locked", "ok", "ok/a.txt"])
        #expect(by["locked"]?.readError == "permission" && by["ok"]?.readError == nil)
        #expect(throws: (any Error).self) { try scanner.refresh("locked/b.txt") }
        #expect(throws: (any Error).self) { try scanner.scan("locked") }
        #expect(throws: (any Error).self) {
            try Scanner(root: root.appendingPathComponent("missing"), exclusions: Exclusions([])).scan()
        }
    }
}

// MARK: - Planner

func e(_ path: String, _ kind: Kind = .file, inode: UInt64 = 1, size: Int64 = 1, mtime: Int64 = 1) -> LocalEntry {
    LocalEntry(relPath: path, kind: kind, inode: inode, size: size, mtimeNs: mtime)
}

func synced(_ path: String, _ kind: Kind = .file, inode: UInt64 = 1, size: Int64 = 1, mtime: Int64 = 1,
            md4: String? = "h", syncId: UInt64 = 7) -> Item {
    Item(path: path, kind: kind, inode: inode, size: size, mtimeNs: mtime, md4: md4, fileId: "id-\(path)", syncId: syncId,
         state: .synced)
}

let noHash: @Sendable (String) -> String? = { p in Issue.record("unexpected hash of \(p)"); return nil }

@Suite struct PlannerTests {
    @Test func newFileAndDir() {
        let p = plan(local: [e("d", .dir, inode: 1), e("d/f", inode: 2)], base: [], hash: noHash)
        #expect(p.actions == [.mkdir(e("d", .dir, inode: 1)), .upload(e("d/f", inode: 2), syncId: 0)])
        #expect(!p.needsConfirmation && p.destructive == 0)
    }

    @Test func unchangedDoesNothing() {
        #expect(plan(local: [e("f")], base: [synced("f")], hash: noHash).actions.isEmpty)
    }

    @Test func contentChanged() {
        // Same size, new mtime, different hash.
        let p = plan(local: [e("f", mtime: 2)], base: [synced("f")]) { _ in "new" }
        #expect(p.actions == [.upload(e("f", mtime: 2), syncId: 7)])
        #expect(p.destructive == 1)
        // A new size is a new content: no hash needed.
        #expect(plan(local: [e("f", size: 2)], base: [synced("f")], hash: noHash).actions == [.upload(e("f", size: 2), syncId: 7)])
    }

    @Test func mtimeOnlyUpdatesDB() {
        let hashed = Recorder<String>()
        let p = plan(local: [e("f", mtime: 2)], base: [synced("f")]) { hashed.append($0); return "h" }
        #expect(p.actions == [.updateDB(e("f", mtime: 2), md4: "h")])
        #expect(hashed.all == ["f"])
    }

    @Test func renameFileByInode() {
        let p = plan(local: [e("new", inode: 9)], base: [synced("old", inode: 9)], hash: noHash)
        #expect(p.actions == [.rename(from: synced("old", inode: 9), to: e("new", inode: 9))])
    }

    @Test func renameDirByInodeCarriesChildren() {
        let base = [synced("a", .dir, inode: 1), synced("a/x", inode: 2), synced("a/y", inode: 3, syncId: 8)]
        let local = [e("b", .dir, inode: 1), e("b/x", inode: 2), e("b/y", inode: 3, size: 5)]
        let p = plan(local: local, base: base, hash: noHash)
        #expect(p.actions == [.rename(from: base[0], to: local[0]), .upload(local[2], syncId: 8)])
    }

    @Test func renameInsideRenamedDir() {
        let base = [synced("a", .dir, inode: 1), synced("a/x", inode: 2)]
        let local = [e("b", .dir, inode: 1), e("b/z", inode: 2)]
        var moved = base[1]
        moved.path = "b/x"
        #expect(plan(local: local, base: base, hash: noHash).actions
            == [.rename(from: base[0], to: local[0]), .rename(from: moved, to: local[1])])
    }

    @Test func missingIsRemoved() {
        let p = plan(local: [], base: [synced("f")], hash: noHash)
        #expect(p.actions == [.remove(synced("f"))] && p.destructive == 1)
    }

    @Test func vanishedDirIsOneRemove() {
        let base = [synced("d", .dir, inode: 1), synced("d/x", inode: 2), synced("d/s", .dir, inode: 3),
                    synced("d/s/y", inode: 4)]
        let p = plan(local: [], base: base, hash: noHash)
        #expect(p.actions == [.remove(base[0])])
        #expect(p.destructive == 4)
    }

    @Test func symlinksAndExclusions() {
        var link = e("l", .symlink, inode: 5)
        var nm = e("node_modules", .dir, inode: 6)
        nm.excluded = true
        let p = plan(local: [link, nm], base: [synced("node_modules", .dir, inode: 6), synced("node_modules/x", inode: 7)],
                     hash: noHash)
        #expect(p.actions == [.forget("node_modules/x"), .exclude(link, reason: "symlink"), .exclude(nm, reason: "excluded")])
        // Already recorded: nothing to do.
        link.inode = 5
        let recorded = Item(path: "l", kind: .symlink, state: .excluded, issueMsg: "symlink")
        #expect(plan(local: [link], base: [recorded], hash: noHash).actions.isEmpty)
        // An excluded item that vanished is forgotten, never removed on the NAS.
        #expect(plan(local: [], base: [recorded], hash: noHash).actions == [.forget("l")])
    }

    @Test func issuesAndPendingRetries() {
        var issue = synced("f", size: 1, mtime: 1)
        issue.state = .issue
        #expect(plan(local: [e("f")], base: [issue], hash: noHash).actions.isEmpty)
        #expect(plan(local: [e("f", size: 2)], base: [issue], hash: noHash).actions == [.upload(e("f", size: 2), syncId: 7)])
        var pending = synced("f")
        pending.state = .pending
        pending.retryAt = 100
        #expect(plan(local: [e("f")], base: [pending], now: 99, hash: noHash).actions.isEmpty)
        #expect(plan(local: [e("f")], base: [pending], now: 100, hash: noHash).actions == [.upload(e("f"), syncId: 7)])
    }

    @Test func kindChangeRemovesFirst() {
        let p = plan(local: [e("x", .dir, inode: 2)], base: [synced("x", .file, inode: 1)], hash: noHash)
        #expect(p.actions == [.remove(synced("x", .file, inode: 1)), .mkdir(e("x", .dir, inode: 2))])
    }

    @Test func ordering() {
        let local = [e("big", inode: 1, size: 900), e("a/b", .dir, inode: 2), e("small", inode: 3, size: 5),
                     e("a", .dir, inode: 4), e("a/b/f", inode: 5, size: 50), e("moved", inode: 6)]
        let base = [synced("gone", inode: 7), synced("was", inode: 6)]
        let p = plan(local: local, base: base, hash: noHash)
        #expect(p.actions.map(\.name) == ["mkdir", "rename", "mkdir", "upload", "upload", "upload", "remove"])
        #expect(p.actions.map(\.path) == ["a", "moved", "a/b", "small", "a/b/f", "big", "gone"])
    }

    @Test func unreadableDirKeepsItsContent() {
        var locked = e("d", .dir, inode: 1)
        locked.readError = "permission"
        let base = [synced("d", .dir, inode: 1), synced("d/x", inode: 2), synced("d/s", .dir, inode: 3),
                    synced("d/s/y", inode: 4)]
        let p = plan(local: [locked], base: base, hash: noHash)
        #expect(p.actions == [.issue(locked, kind: "permission")] && p.destructive == 0)
        // Recorded (no mtime in the row): nothing more while unreadable; synced again, nothing sent, once readable.
        var issue = base[0]
        (issue.state, issue.issueKind, issue.mtimeNs) = (.issue, "permission", nil)
        let recorded = [issue] + base.dropFirst()
        #expect(plan(local: [locked], base: recorded, hash: noHash).actions.isEmpty)
        let readable = [e("d", .dir, inode: 1), e("d/x", inode: 2), e("d/s", .dir, inode: 3), e("d/s/y", inode: 4)]
        #expect(plan(local: readable, base: recorded, hash: noHash).actions == [.updateDB(readable[0], md4: nil)])
    }

    @Test func reuploadsOverNASVersionsCountAsDestructive() {
        var pending = synced("f")  // e.g. "differs from the NAS" after a rebuild
        pending.state = .pending
        var excluded = synced("g")  // re-included
        excluded.state = .excluded
        let p = plan(local: [e("f"), e("g")], base: [pending, excluded], threshold: 1, hash: noHash)
        #expect(p.counts == ["upload": 2] && p.destructive == 2 && p.needsConfirmation)
    }

    @Test func renamedDirWhosePathNowHoldsAFile() {
        let base = [synced("x", .dir, inode: 10), synced("x/f", inode: 11)]
        let local = [e("x", inode: 20), e("y", .dir, inode: 10), e("y/f", inode: 11)]
        let p = plan(local: local, base: base, hash: noHash)
        #expect(p.actions == [.rename(from: base[0], to: local[1]), .upload(local[0], syncId: 0)] && p.destructive == 0)
    }

    @Test func treeActionsRunInDependencyOrder() {
        // Out of a renamed dir, even when the dir came from deeper than its child goes.
        let base = [synced("a", .dir, inode: 1), synced("a/b", .dir, inode: 2), synced("a/b/d", .dir, inode: 3),
                    synced("a/b/d/f", inode: 4)]
        let local = [e("a", .dir, inode: 1), e("a/b", .dir, inode: 2), e("x", .dir, inode: 3), e("g", inode: 4)]
        var moved = base[3]
        moved.path = "x/f"
        #expect(plan(local: local, base: base, hash: noHash).actions
            == [.rename(from: base[2], to: local[2]), .rename(from: moved, to: local[3])])
        // A dir replaced by a file after a child moved out of it: mkdir, rename, then the remove, then the upload.
        let base2 = [synced("x", .dir, inode: 1), synced("x/f", inode: 2)]
        let local2 = [e("x", inode: 3), e("y", .dir, inode: 4), e("y/f", inode: 2)]
        #expect(plan(local: local2, base: base2, hash: noHash).actions.map { "\($0.name) \($0.path)" }
            == ["mkdir y", "rename y/f", "remove x", "upload x"])
    }

    @Test func newInodeWithSameStatsIsHashed() {
        #expect(plan(local: [e("f", inode: 2)], base: [synced("f")]) { _ in "h" }.actions
            == [.updateDB(e("f", inode: 2), md4: "h")])
        let p = plan(local: [e("f", inode: 2)], base: [synced("f")]) { _ in "other" }  // cp -p over it
        #expect(p.actions == [.upload(e("f", inode: 2), syncId: 7)] && p.destructive == 1)
    }

    @Test func safetyThreshold() {
        let base = (0..<12).map { synced("f\($0)", inode: UInt64($0) + 10) }
        let local = [e("f0", inode: 10, size: 9)]  // one overwrite
        let p = plan(local: local, base: base, threshold: 5, hash: noHash)
        #expect(p.needsConfirmation)
        #expect(p.counts == ["remove": 11, "upload": 1])
        #expect(p.destructive == 12)
        #expect(p.samples.count == 10)
        #expect(!plan(local: local, base: base, threshold: 12, hash: noHash).needsConfirmation)
    }
}

@Suite struct DriveRemoteTests {
    @Test func pathMapping() {
        let session = SessionConfig(host: "nas", user: "u", session: "s", serverId: "", certSha256: "", deviceUuid: "d",
                                    restoreId: "r")
        let r = DriveRemote(session: session, viewId: 4, remoteRoot: "/test/relais-job/")
        #expect(r.remoteRoot == "/test/relais-job")
        #expect(r.remotePath("") == "/test/relais-job")
        #expect(r.remotePath("a/b.txt") == "/test/relais-job/a/b.txt")
        let nfd = "Été/ü.txt".decomposedStringWithCanonicalMapping
        #expect(r.remotePath(nfd).unicodeScalars.elementsEqual(
            "/test/relais-job/Été/ü.txt".precomposedStringWithCanonicalMapping.unicodeScalars))
        #expect(r.relPath("/test/relais-job") == "")
        #expect(r.relPath("/test/relais-job/a/b.txt") == "a/b.txt")
        #expect(r.relPath("/test/relais-jobx/a") == nil && r.relPath("/test") == nil)
        #expect(r.relPath(r.remotePath(nfd)) == "Été/ü.txt".precomposedStringWithCanonicalMapping)
    }

    @Test func neverRemovesOrMovesTheJobRoot() async {
        let session = SessionConfig(host: "nas.invalid", user: "u", session: "s", serverId: "", certSha256: "",
                                    deviceUuid: "d", restoreId: "r")
        let r = DriveRemote(session: session, viewId: 4, remoteRoot: "/test/relais-job")
        // Refused before any connection is opened.
        await #expect(throws: EngineError.self) { try await r.remove("", syncId: 1, maxId: 1, isDir: true) }
        await #expect(throws: EngineError.self) { try await r.rename("/", syncId: 1, maxId: 1, isDir: true, to: "x") }
    }
}

@Suite struct SmallFixesTests {
    @Test func iCloudDownloadFailureIsRetried() {
        #expect(classify(ICloudError.failed("network")) == .temporary("iCloud download failed: network"))
        #expect(classify(ICloudError.disabled) == .permanent(kind: "icloud", ICloudError.disabled.description))
    }

    @Test func failedOpenThrowsWithoutDoubleClose() {
        #expect(throws: EngineError.self) { try SQLite(path: "/nonexistent-swiftology-dir/state.sqlite") }
    }
}
