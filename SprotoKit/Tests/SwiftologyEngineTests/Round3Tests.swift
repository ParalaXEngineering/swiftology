import Foundation
import SprotoKit
import Testing
@testable import SwiftologyEngine

/// FakeRemote whose job-root lookup fails `rootFailures` times, and which calls `onRemove` before each remove.
actor HookRemote: RemoteStore {
    let inner: FakeRemote
    var rootFailures: Int
    let onRemove: @Sendable () -> Void
    init(_ inner: FakeRemote, rootFailures: Int = 0, onRemove: @escaping @Sendable () -> Void = {}) {
        (self.inner, self.rootFailures, self.onRemove) = (inner, rootFailures, onRemove)
    }
    func mkdir(_ path: String) async throws -> RemoteNode { try await inner.mkdir(path) }
    func upload(_ path: String, file: URL, syncId: UInt64, mtime: UInt64) async throws -> RemoteNode {
        try await inner.upload(path, file: file, syncId: syncId, mtime: mtime)
    }
    func rename(_ path: String, syncId: UInt64, maxId: UInt64, isDir: Bool, to: String) async throws -> RemoteNode {
        try await inner.rename(path, syncId: syncId, maxId: maxId, isDir: isDir, to: to)
    }
    func remove(_ path: String, syncId: UInt64, maxId: UInt64, isDir: Bool) async throws {
        onRemove()
        try await inner.remove(path, syncId: syncId, maxId: maxId, isDir: isDir)
    }
    func node(_ path: String) async throws -> RemoteNode? {
        if path.isEmpty && rootFailures > 0 {
            rootFailures -= 1
            throw SprotoError.server(code: 0x1404, reason: "parent of the job folder missing")
        }
        return try await inner.node(path)
    }
    func listRecursive(_ path: String) async throws -> [RemoteNode] { try await inner.listRecursive(path) }
    func reconnect() async throws { try await inner.reconnect() }
}

extension FakeRemote {
    func removeNode(_ p: String) { nodes[p] = nil; contents[p] = nil }
}

func setMtime(_ url: URL, _ seconds: TimeInterval) throws {
    try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: seconds)], ofItemAtPath: url.path)
}

/// Regression tests for the third verification round.
@Suite struct Round3Tests {
    // A rename that fails, then the updateDB planned on its destination: the NAS copy must survive.
    @Test(arguments: [0x8004, 0x1234])
    func failedRenameThenUpdateDBKeepsTheNASCopy(code: Int) async throws {
        let remote = FakeRemote()
        let h = try Harness(remote: remote)
        defer { h.cleanup() }
        let f = try write(h.root, "a.txt", "precious")
        let r = runner(h, remote)
        await r.sync(paths: nil)
        try setMtime(f, 1_000_000)
        try mv(h, "a.txt", "b.txt")
        await remote.fail("b.txt", .server(code: UInt64(code), reason: "refused"))
        #expect(try h.scanPlan().actions.map(\.name) == ["rename", "updateDB"])
        await r.sync(paths: ["a.txt", "b.txt"])
        #expect(try h.db.item("b.txt") == nil)
        for var i in try h.db.items(state: .pending) { i.retryAt = 0; try h.db.upsert(i) }
        await r.sync(paths: nil)
        #expect(await remote.content("b.txt") == "precious")
        #expect(await remote.nodes["b.txt"]?.fileId == "f101")  // renamed, not re-uploaded
        #expect(try h.scanPlan().actions.isEmpty)
    }

    // The rename source is not on the NAS: the fallback's pending row is not turned synced by the updateDB.
    @Test func renameFallbackIsUploaded() async throws {
        let remote = FakeRemote()
        let h = try Harness(remote: remote)
        defer { h.cleanup() }
        let f = try write(h.root, "f.txt", "same")
        #expect(await h.executor.run(try h.scanPlan(), confirm: yes) == .done)
        await remote.removeNode("f.txt")
        try setMtime(f, 1_000_000)
        try mv(h, "f.txt", "g.txt")
        #expect(await h.executor.run(try h.scanPlan(), confirm: yes) == .done)
        #expect(await h.executor.run(try h.scanPlan(), confirm: yes) == .done)
        #expect(await remote.content("g.txt") == "same")
    }

    // The destination folder's mkdir failed permanently: the rename waits and the NAS copy stays.
    @Test func renameIntoAnIssueFolderKeepsTheNASCopy() async throws {
        let remote = FakeRemote()
        let h = try Harness(remote: remote)
        defer { h.cleanup() }
        let f = try write(h.root, "f.txt", "same")
        #expect(await h.executor.run(try h.scanPlan(), confirm: yes) == .done)
        try FileManager.default.createDirectory(at: h.root.appendingPathComponent("N"), withIntermediateDirectories: true)
        try setMtime(f, 1_000_000)
        try mv(h, "f.txt", "N/f.txt")
        await remote.fail("N", .server(code: 0x1234, reason: "x"))
        #expect(await h.executor.run(try h.scanPlan(), confirm: yes) == .done)
        #expect(await h.executor.run(try h.scanPlan(), confirm: yes) == .done)
        let n = await remote.nodes
        #expect(n["f.txt"] != nil || n["N/f.txt"] != nil)
    }

    // Moved inside the job and linked back: the exclude must not change the row the rename moves.
    @Test func fileMovedAndLinkedBackIsNotRemovedOnNAS() async throws {
        let remote = FakeRemote()
        let h = try Harness(remote: remote)
        defer { h.cleanup() }
        try write(h.root, "notes.txt", "keep me")
        try FileManager.default.createDirectory(at: h.root.appendingPathComponent("archive"), withIntermediateDirectories: true)
        #expect(await h.executor.run(try h.scanPlan(), confirm: yes) == .done)
        try mv(h, "notes.txt", "archive/notes.txt")
        try FileManager.default.createSymbolicLink(atPath: h.root.appendingPathComponent("notes.txt").path,
                                                   withDestinationPath: "archive/notes.txt")
        #expect(await h.executor.run(try h.scanPlan(), confirm: yes) == .done)
        #expect(try h.db.item("archive/notes.txt")?.kind == .file)
        await remote.clearCalls()
        #expect(await h.executor.run(try h.scanPlan(), confirm: yes) == .done)
        #expect(await remote.calls.isEmpty)
        #expect(await remote.content("archive/notes.txt") == "keep me")
    }

    @Test func dirMovedAndLinkedBackKeepsChildrenOnNAS() async throws {
        let remote = FakeRemote()
        let h = try Harness(remote: remote)
        defer { h.cleanup() }
        try write(h.root, "Photos/a.jpg", "a")
        try FileManager.default.createDirectory(at: h.root.appendingPathComponent("Archive"), withIntermediateDirectories: true)
        #expect(await h.executor.run(try h.scanPlan(), confirm: yes) == .done)
        try mv(h, "Photos", "Archive/Photos")
        try FileManager.default.createSymbolicLink(atPath: h.root.appendingPathComponent("Photos").path,
                                                   withDestinationPath: "Archive/Photos")
        #expect(await h.executor.run(try h.scanPlan(), confirm: yes) == .done)
        #expect(try h.scanPlan().actions.isEmpty)
        #expect(await remote.content("Archive/Photos/a.jpg") == "a")
    }

    // Children marked issue because their folder's mkdir failed are sent once the folder is created.
    @Test func childrenOfAFolderThatFailedOnceAreUploadedLater() async throws {
        let remote = FakeRemote()
        let h = try Harness(remote: remote)
        defer { h.cleanup() }
        try write(h.root, "D/a.txt", "a")
        await remote.fail("D", .server(code: 0x1234, reason: "unknown"))
        #expect(await h.executor.run(try h.scanPlan(), confirm: yes) == .done)
        #expect(try h.db.item("D/a.txt")?.state == .issue)
        try write(h.root, "D/c.txt", "c")  // D's mtime changes: its mkdir is planned again
        #expect(await h.executor.run(try h.scanPlan(), confirm: yes) == .done)
        #expect(await remote.content("D/a.txt") == "a")
        #expect(await remote.content("D/c.txt") == "c")
        #expect(try h.db.issueCounts().isEmpty)
    }

    // Case-only rename on a case-insensitive volume, seen as a delta: a NAS rename, no duplicate tree.
    @Test func caseOnlyRenameDelta() async throws {
        let remote = FakeRemote()
        let h = try Harness(remote: remote, threshold: 1)
        defer { h.cleanup() }
        try write(h.root, "Docs/x.txt", "x")
        try write(h.root, "Docs/y.txt", "y")
        let asked = Recorder<Int>()
        let r = runner(h, remote) { asked.append($0.destructive); return true }
        await r.sync(paths: nil)
        try mv(h, "Docs", "docs")
        await r.sync(paths: ["Docs", "docs"])
        #expect(await remote.nodes.keys.sorted() == ["docs", "docs/x.txt", "docs/y.txt"])
        await r.sync(paths: nil)
        #expect(asked.all.isEmpty)
        #expect(try h.db.all().map(\.path) == ["docs", "docs/x.txt", "docs/y.txt"])
    }

    @Test func recreatedWithOtherCaseIsRemovedOnNAS() async throws {
        let remote = FakeRemote()
        let h = try Harness(remote: remote)
        defer { h.cleanup() }
        try write(h.root, "Report.pdf", "v1")
        let r = runner(h, remote)
        await r.sync(paths: nil)
        try FileManager.default.removeItem(at: h.root.appendingPathComponent("Report.pdf"))
        try write(h.root, "report.pdf", "v2")
        await r.sync(paths: nil)
        #expect(await remote.nodes["Report.pdf"] == nil)
        #expect(await remote.content("report.pdf") == "v2")
        #expect(try Scanner(root: h.root, exclusions: Exclusions([])).refresh("REPORT.pdf") == nil)
    }

    // A kind change inside a renamed dir: its remove runs after the rename brings the old item there.
    @Test func kindChangeInsideRenamedDirIsOrderedAfterTheRename() async throws {
        let remote = FakeRemote()
        let h = try Harness(remote: remote)
        defer { h.cleanup() }
        try write(h.root, "A/x/k.txt", "k")
        try write(h.root, "A/y.txt", "y")
        #expect(await h.executor.run(try h.scanPlan(), confirm: yes) == .done)
        try mv(h, "A", "B")
        try FileManager.default.removeItem(at: h.root.appendingPathComponent("B/x"))
        try write(h.root, "B/x", "now a file")
        let p = try h.scanPlan()
        #expect(p.actions.map(\.name) == ["rename", "remove", "upload"])
        #expect(await h.executor.run(p, confirm: yes) == .done)
        #expect(h.journalLines().contains { $0["action"] == "remove" && $0["path"] == "B/x" && $0["result"] == "ok" })
        #expect(await remote.content("B/x") == "now a file")
        #expect(try h.db.item("B/x/k.txt") == nil)
    }

    @Test func nfdExclusionPattern() {
        #expect(Exclusions(["Re\u{301}sume\u{301}/"]).matches(normalizedPath("Résumé"), isDir: true))
    }

    // A job-root check that fails is never blamed on the items: it waits, then everything is sent.
    @Test func rootCheckFailureMarksNoItem() async throws {
        let fake = FakeRemote()
        let remote = HookRemote(fake, rootFailures: 4)
        let h = try Harness(remote: fake)
        defer { h.cleanup() }
        try write(h.root, "a.txt", "a")
        try write(h.root, "d/b.txt", "b")
        let r = JobRunner(job: h.job, db: h.db, remote: remote, journal: h.journal, confirm: yes,
                          backoff: .milliseconds(10), monitorNetwork: false)
        await r.sync(paths: nil)
        #expect(try h.db.issueCounts().isEmpty)
        #expect(await fake.content("a.txt") == "a")
        #expect(await fake.content("d/b.txt") == "b")
    }

    // After a declined plan, an unrelated delta does not hide the pending confirmation behind idle.
    @Test func declinedPlanStaysVisible() async throws {
        let remote = FakeRemote()
        let h = try Harness(remote: remote, threshold: 2)
        defer { h.cleanup() }
        for i in 0..<3 { try write(h.root, "old/f\(i)", "\(i)") }
        await runner(h, remote).sync(paths: nil)
        let r = runner(h, remote) { _ in false }
        for i in 0..<3 { try FileManager.default.removeItem(at: h.root.appendingPathComponent("old/f\(i)")) }
        await r.sync(paths: nil)
        #expect(await r.status.state == .needsConfirmation)
        try write(h.root, "other.txt", "o")
        await r.sync(paths: ["other.txt"])
        #expect(await remote.content("other.txt") == "o")
        #expect(await r.status.state == .needsConfirmation)
    }

    // The remove that was to free a path failed: the file is not sent with the folder's sync_id or over its row.
    @Test func failedKindChangeRemoveBlocksTheUpload() async throws {
        let remote = FakeRemote()
        let h = try Harness(remote: remote)
        defer { h.cleanup() }
        try write(h.root, "x/a.txt", "a")
        #expect(await h.executor.run(try h.scanPlan(), confirm: yes) == .done)
        let dirSync = try #require(try h.db.item("x")?.syncId)
        try FileManager.default.removeItem(at: h.root.appendingPathComponent("x"))
        try write(h.root, "x", "now a file")
        await remote.fail("x", .server(code: 0x8004, reason: "busy"))
        await remote.clearCalls()
        #expect(await h.executor.run(try h.scanPlan(), confirm: yes) == .done)
        #expect(await remote.calls == ["remove x"])
        #expect(try h.db.item("x")?.kind == .dir && h.db.item("x/a.txt") != nil)
        for var i in try h.db.items(state: .pending) { i.retryAt = 0; try h.db.upsert(i) }
        #expect(await h.executor.run(try h.scanPlan(), confirm: yes) == .done)
        #expect(await !remote.calls.contains("upload x \(dirSync)"))
        #expect(await remote.content("x") == "now a file")
        #expect(try h.db.all().map(\.path) == ["x"])
    }

    @Test func failedDirRenameThenNewFileAtOldPath() async throws {
        let remote = FakeRemote()
        let h = try Harness(remote: remote)
        defer { h.cleanup() }
        try write(h.root, "D/a.txt", "a")
        #expect(await h.executor.run(try h.scanPlan(), confirm: yes) == .done)
        try mv(h, "D", "E")
        try write(h.root, "D", "a new file named D")
        await remote.fail("E", .server(code: 0x8004, reason: "busy"))
        await remote.clearCalls()
        #expect(await h.executor.run(try h.scanPlan(), confirm: yes) == .done)
        #expect(await remote.calls == ["rename D E"])
        #expect(try h.db.item("D")?.kind == .dir)
        for var i in try h.db.items(state: .pending) { i.retryAt = 0; try h.db.upsert(i) }
        #expect(await h.executor.run(try h.scanPlan(), confirm: yes) == .done)
        #expect(await remote.content("E/a.txt") == "a")
        #expect(await remote.content("D") == "a new file named D")
        #expect(try h.scanPlan().actions.isEmpty)
    }

    // ponytail: node("") for a view root is not asserted here: if it regressed, the test would open a connection.
    @Test func slashRootMapping() {
        let session = SessionConfig(host: "nas.invalid", user: "u", session: "s", serverId: "", certSha256: "",
                                    deviceUuid: "d", restoreId: "r")
        let r = DriveRemote(session: session, viewId: 4, remoteRoot: "/")
        #expect(r.remotePath("a") == "/a" && r.remotePath("") == "/")
        #expect(r.relPath("/a") == "a" && r.relPath("/") == "")
    }

    // A plan counts in the 10-minute window before it runs (a kill mid-plan still counts); a decline does not.
    @Test func destructiveCountedBeforeTheRun() async throws {
        let fake = FakeRemote()
        let h = try Harness(remote: fake, threshold: 5)
        defer { h.cleanup() }
        for i in 0..<10 { try write(h.root, "f\(i)", "\(i)") }
        await runner(h, fake).sync(paths: nil)
        let seen = Recorder<Int>()
        let db = h.db
        let remote = HookRemote(fake) { seen.append(recentDestructive(db)) }
        let r = JobRunner(job: h.job, db: h.db, remote: remote, journal: h.journal, confirm: { _ in false },
                          backoff: .milliseconds(10), monitorNetwork: false)
        for i in 0..<4 { try FileManager.default.removeItem(at: h.root.appendingPathComponent("f\(i)")) }
        await r.sync(paths: nil)
        #expect(seen.all.first == 4)
        for i in 4..<10 { try FileManager.default.removeItem(at: h.root.appendingPathComponent("f\(i)")) }
        await r.sync(paths: nil)  // 6 more > 5 - 4: declined
        #expect(await r.status.state == .needsConfirmation)
        #expect(recentDestructive(h.db) == 4)
    }

    // A due row below an unreadable folder does not start a full scan.
    @Test func dueRetryBelowAnIssueFolderIsNoFullScan() async throws {
        let remote = FakeRemote()
        let h = try Harness(remote: remote)
        let d = h.root.appendingPathComponent("d")
        defer { chmod(d.path, 0o755); h.cleanup() }
        try write(h.root, "d/x.txt", "x")
        await remote.fail("d/x.txt", .server(code: 0x8004, reason: "busy"))
        let r = runner(h, remote)
        await r.sync(paths: nil)
        #expect(chmod(d.path, 0) == 0)
        await r.sync(paths: nil)
        #expect(try h.db.item("d")?.state == .issue)
        try write(h.root, "new.txt", "n")  // only a full scan would see it
        var x = try #require(try h.db.item("d/x.txt"))
        x.retryAt = 0
        try h.db.upsert(x)
        await r.retryDue()
        #expect(await remote.content("new.txt") == nil)
        #expect(try h.db.item("d/x.txt")?.attempts == x.attempts + 1)
    }
}
