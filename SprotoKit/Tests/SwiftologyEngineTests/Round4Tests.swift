import CoreServices
import Foundation
import SprotoKit
import Testing
@testable import SwiftologyEngine

/// Applies the first rename on the NAS, then drops the connection before the reply.
actor DropAfterRename: RemoteStore {
    let inner: FakeRemote
    var dropped = false
    init(_ inner: FakeRemote) { self.inner = inner }
    func mkdir(_ path: String) async throws -> RemoteNode { try await inner.mkdir(path) }
    func upload(_ path: String, file: URL, syncId: UInt64, mtime: UInt64) async throws -> RemoteNode {
        try await inner.upload(path, file: file, syncId: syncId, mtime: mtime)
    }
    func rename(_ path: String, syncId: UInt64, maxId: UInt64, isDir: Bool, to: String) async throws -> RemoteNode {
        let n = try await inner.rename(path, syncId: syncId, maxId: maxId, isDir: isDir, to: to)
        if !dropped {
            dropped = true
            throw SprotoError.connectionClosed
        }
        return n
    }
    func remove(_ path: String, syncId: UInt64, maxId: UInt64, isDir: Bool) async throws {
        try await inner.remove(path, syncId: syncId, maxId: maxId, isDir: isDir)
    }
    func node(_ path: String) async throws -> RemoteNode? { try await inner.node(path) }
    func listRecursive(_ path: String) async throws -> [RemoteNode] { try await inner.listRecursive(path) }
    func reconnect() async throws { try await inner.reconnect() }
}

/// Regression tests for the fourth verification round.
@Suite struct Round4Tests {
    // 1: a rename into a folder that cannot be listed fails: the issue row at the destination must not turn the
    // next plan into a recursive remove of the source.
    @Test(arguments: [0x8004, 0x1234])
    func failedRenameIntoAnUnreadableDirKeepsTheNASCopy(code: Int) async throws {
        let remote = FakeRemote()
        let h = try Harness(remote: remote)
        let newDir = h.root.appendingPathComponent("new")
        defer {
            chmod(newDir.path, 0o755)
            h.cleanup()
        }
        try write(h.root, "old/a.txt", "a")
        try write(h.root, "old/sub/b.txt", "b")
        let r = runner(h, remote)
        await r.sync(paths: nil)
        try mv(h, "old", "new")
        #expect(chmod(newDir.path, 0) == 0)
        await remote.fail("new", .server(code: UInt64(code), reason: "refused"))
        await r.sync(paths: ["old", "new"])
        await r.sync(paths: nil)
        let nodes = await remote.nodes.keys.sorted()
        #expect(nodes == ["new", "new/a.txt", "new/sub", "new/sub/b.txt"])
        #expect(try h.db.item("new")?.state == .issue)
        #expect(!h.journalLines().contains { $0["action"] == "remove" })
    }

    // 2: a hard link next to an unreadable folder, in a renamed parent: the row below the unreadable folder stays.
    @Test func hardLinkInARenamedParentLeavesTheUnreadableRow() async throws {
        let remote = FakeRemote()
        let h = try Harness(remote: remote)
        let u = h.root.appendingPathComponent("b/u")
        defer {
            chmod(u.path, 0o755)
            h.cleanup()
        }
        try write(h.root, "a/u/f.txt", "f")
        #expect(await h.executor.run(try h.scanPlan(), confirm: yes) == .done)
        try mv(h, "a", "b")
        #expect(link(u.appendingPathComponent("f.txt").path, h.root.appendingPathComponent("b/link.txt").path) == 0)
        #expect(chmod(u.path, 0) == 0)
        #expect(await h.executor.run(try h.scanPlan(), confirm: yes) == .done)
        #expect(await remote.nodes["b/u/f.txt"] != nil)
    }

    // 3: a crash between the NAS dir rename and the DB move: the replay adopts the moved dir, no re-upload.
    @Test func crashAfterTheNASRenameIsNotAReupload() async throws {
        let remote = FakeRemote()
        let h = try Harness(remote: remote)
        defer { h.cleanup() }
        for i in 0..<3 { try write(h.root, "d/x\(i).txt", "content \(i)") }
        #expect(await h.executor.run(try h.scanPlan(), confirm: yes) == .done)
        try mv(h, "d", "e")
        let n = await remote.nodes["d"]!
        _ = try await remote.rename("d", syncId: n.syncId, maxId: n.maxId, isDir: true, to: "e")
        await remote.clearCalls()
        #expect(await h.executor.run(try h.scanPlan(), confirm: yes) == .done)
        #expect(await remote.calls.isEmpty)
        #expect(try h.db.all().map { "\($0.path)=\($0.state)" } == ["e=synced", "e/x0.txt=synced", "e/x1.txt=synced", "e/x2.txt=synced"])
        #expect(try h.scanPlan().actions.isEmpty)
        #expect(h.journalLines().last?["result"] == "already done on the NAS")
    }

    // 4: dir -> symlink (NAS copy kept) -> file: the kept NAS dir is removed first, and only after a confirmation.
    @Test func fileOverAKeptNASDirAsksAndReplacesIt() async throws {
        let remote = FakeRemote()
        let h = try Harness(remote: remote)
        let ext = try tempDir()
        defer {
            h.cleanup()
            try? FileManager.default.removeItem(at: ext)
        }
        for i in 0..<5 { try write(h.root, "d/a\(i).txt", "a") }
        #expect(await h.executor.run(try h.scanPlan(), confirm: yes) == .done)
        try FileManager.default.moveItem(at: h.root.appendingPathComponent("d"), to: ext.appendingPathComponent("d"))
        try FileManager.default.createSymbolicLink(at: h.root.appendingPathComponent("d"), withDestinationURL: ext.appendingPathComponent("d"))
        #expect(await h.executor.run(try h.scanPlan(), confirm: yes) == .done)
        try FileManager.default.removeItem(at: h.root.appendingPathComponent("d"))
        try write(h.root, "d", "now a file")
        let p = try h.scanPlan()
        #expect(p.actions.map(\.name) == ["remove", "upload"] && p.untracked && p.needsConfirmation)
        #expect(await h.executor.run(p, confirm: { _ in false }) == .declined)
        #expect(await remote.nodes["d/a0.txt"] != nil)
        #expect(await h.executor.run(p, confirm: yes) == .done)
        #expect(await remote.content("d") == "now a file")
        #expect(try h.scanPlan().actions.isEmpty)
    }

    // 5: coalesced flags with ItemIsDir and ItemIsFile: a file named like a "dir/" pattern keeps its hint.
    @Test func coalescedFlagsKeepAFileHint() async {
        let (stream, cont) = AsyncStream.makeStream(of: WatchEvent.self)
        let box = WatchBox(root: "/r", exclusions: Exclusions(["build/"]), continuation: cont)
        let both = FSEventStreamEventFlags(kFSEventStreamEventFlagItemIsDir | kFSEventStreamEventFlagItemIsFile
            | kFSEventStreamEventFlagItemRemoved | kFSEventStreamEventFlagItemCreated)
        box.handle(["/r/build", "/r/other.txt"], [both, FSEventStreamEventFlags(kFSEventStreamEventFlagItemIsFile)])
        box.handle(["/r/build"], [FSEventStreamEventFlags(kFSEventStreamEventFlagItemIsDir)])
        cont.finish()
        var got: [WatchEvent] = []
        for await e in stream { got.append(e) }
        #expect(got == [.paths(["build", "other.txt"])])
    }

    // 6: a file moved out of a folder that is then deleted, the move throttled: the folder's remove waits.
    @Test func failedRenameOutOfARemovedDirKeepsTheNASCopy() async throws {
        let remote = FakeRemote()
        let h = try Harness(remote: remote)
        defer { h.cleanup() }
        try write(h.root, "Old/keep.txt", "precious")
        try write(h.root, "Old/junk.txt", "junk")
        let r = runner(h, remote)
        await r.sync(paths: nil)
        try FileManager.default.createDirectory(at: h.root.appendingPathComponent("New"), withIntermediateDirectories: true)
        try mv(h, "Old/keep.txt", "New/keep.txt")
        try FileManager.default.removeItem(at: h.root.appendingPathComponent("Old"))
        await remote.fail("New/keep.txt", .server(code: 0x8004, reason: "busy"))
        await r.sync(paths: ["Old", "New"])
        #expect(await remote.content("Old/keep.txt") == "precious")
        #expect(try h.db.item("Old/keep.txt")?.state == .pending)
        #expect(h.journalLines().last?["result"] == "skipped: a move out of it is waiting")
        await r.sync(paths: nil)
        #expect(await remote.nodes.keys.sorted() == ["New", "New/keep.txt"])
        #expect(await remote.content("New/keep.txt") == "precious")
    }

    // 7: a renamed dir whose rename is throttled, with a new file in it: the file waits with the rename and is
    // sent once it goes through.
    @Test func newFileInAWaitingRenamedDirIsNotDropped() async throws {
        let remote = FakeRemote()
        let h = try Harness(remote: remote)
        defer { h.cleanup() }
        try write(h.root, "D/a.txt", "a")
        let r = runner(h, remote)
        await r.sync(paths: nil)
        try mv(h, "D", "E")
        try write(h.root, "E/new.txt", "new")
        await remote.fail("E", .server(code: 0x8004, reason: "busy"))
        await r.sync(paths: ["D", "E"])
        #expect(try h.db.item("E/new.txt")?.state == .pending)
        for var i in try h.db.items(state: .pending) {
            i.retryAt = 0
            try h.db.upsert(i)
        }
        await r.retryDue()
        #expect(await remote.content("E/a.txt") == "a")
        #expect(await remote.content("E/new.txt") == "new")
        #expect(try h.scanPlan().actions.isEmpty)
    }

    // StateDB.move replaces only the paths the moved tree takes.
    @Test func moveKeepsOtherRowsAtTheDestination() throws {
        let h = try Harness(remote: FakeRemote())
        defer { h.cleanup() }
        for p in ["D", "D/a.txt"] { try h.db.upsert(Item(path: p, kind: p == "D" ? .dir : .file, state: .synced)) }
        for p in ["E", "E/a.txt", "E/new.txt"] { try h.db.upsert(Item(path: p, kind: p == "E" ? .dir : .file, state: .issue)) }
        try h.db.move("D", to: "E")
        #expect(try h.db.all().map { "\($0.path)=\($0.state)" } == ["E=synced", "E/a.txt=synced", "E/new.txt=issue"])
    }

    // 8: a kill while asking (or the CLI's exit 2) leaves the window and a decline: the restart asks again.
    @Test func unansweredConfirmationKeepsTheWindow() async throws {
        let fake = FakeRemote()
        let h = try Harness(remote: fake, threshold: 5)
        defer { h.cleanup() }
        for i in 0..<8 { try write(h.root, "f\(i)", "\(i)") }
        await runner(h, fake).sync(paths: nil)
        for i in 0..<4 { try FileManager.default.removeItem(at: h.root.appendingPathComponent("f\(i)")) }
        await runner(h, fake).sync(paths: nil)
        #expect(recentDestructive(h.db) == 4)
        for i in 4..<6 { try FileManager.default.removeItem(at: h.root.appendingPathComponent("f\(i)")) }
        let db = h.db
        let atPrompt = Recorder<Int>()
        let asked = Recorder<Int>()
        let restarted = runner(h, fake) { asked.append($0.destructive); return false }
        await runner(h, fake) { _ in
            atPrompt.append(recentDestructive(db))
            await restarted.sync(paths: nil)  // the process restarted while the question was open
            return false
        }.sync(paths: nil)
        #expect(atPrompt.all == [4])
        #expect(asked.all == [2])
        #expect(await fake.nodes["f4"] != nil)
        #expect(recentDestructive(h.db) == 4)
        // Confirmed: counted (a confirmed plan clears the window) and the decline is gone after the full scan.
        await runner(h, fake).sync(paths: nil)
        #expect(await fake.nodes["f4"] == nil)
        #expect(try h.db.meta("declined") == nil)
    }

    // 10: removing the parent of a dir kept on the NAS on purpose (linked back from another disk) always asks.
    @Test func removingTheParentOfAKeptSymlinkedDirAsks() async throws {
        let remote = FakeRemote()
        let h = try Harness(remote: remote, threshold: 5)
        let ext = try tempDir()
        defer {
            h.cleanup()
            try? FileManager.default.removeItem(at: ext)
        }
        for i in 0..<10 { try write(h.root, "Media/Photos/p\(i).jpg", "\(i)") }
        let asked = Recorder<String>()
        let r = runner(h, remote) { asked.append($0.summary); return false }
        await r.sync(paths: nil)
        try FileManager.default.moveItem(at: h.root.appendingPathComponent("Media/Photos"), to: ext.appendingPathComponent("Photos"))
        try FileManager.default.createSymbolicLink(at: h.root.appendingPathComponent("Media/Photos"),
                                                   withDestinationURL: ext.appendingPathComponent("Photos"))
        await r.sync(paths: nil)
        #expect(asked.all.isEmpty)
        try FileManager.default.removeItem(at: h.root.appendingPathComponent("Media"))  // the link, not the photos
        await r.sync(paths: nil)
        #expect(asked.all.count == 1 && asked.all.first?.contains("2+ NAS items") == true)
        #expect(await remote.nodes.keys.filter { $0.hasPrefix("Media/Photos/") }.count == 10)
    }

    // 11: a rename applied on the NAS whose reply is lost: the retry adopts it, no re-upload.
    @Test func renameWithLostReplyIsNotAReupload() async throws {
        let fake = FakeRemote()
        let remote = DropAfterRename(fake)
        let h = try Harness(remote: fake)
        defer { h.cleanup() }
        for i in 0..<5 { try write(h.root, "D/f\(i)", "\(i)") }
        let ex = Executor(job: h.job, db: h.db, remote: remote, journal: h.journal, backoff: .milliseconds(10))
        #expect(await ex.run(try h.scanPlan(), confirm: yes) == .done)
        let fileId = try h.db.item("D")?.fileId
        try mv(h, "D", "E")
        await fake.clearCalls()
        #expect(await ex.run(try h.scanPlan(), confirm: yes) == .done)
        #expect(try h.scanPlan().actions.isEmpty)
        #expect(await fake.calls == ["rename D E"])
        #expect(try h.db.item("E")?.fileId == fileId && h.db.item("E/f0")?.fileId != nil)
    }

    // 12: after a declined mass deletion, an ordinary edit keeps the normal threshold.
    @Test func declinedPlanDoesNotHoldBackEdits() async throws {
        let remote = FakeRemote()
        let h = try Harness(remote: remote, threshold: 2)
        defer { h.cleanup() }
        for i in 0..<3 { try write(h.root, "old/f\(i)", "\(i)") }
        try write(h.root, "doc.txt", "v1")
        await runner(h, remote).sync(paths: nil)
        let asked = Recorder<String>()
        let r = runner(h, remote) { asked.append($0.summary); return false }
        for i in 0..<3 { try FileManager.default.removeItem(at: h.root.appendingPathComponent("old/f\(i)")) }
        await r.sync(paths: nil)
        try write(h.root, "doc.txt", "v2 edited")
        await r.sync(paths: ["doc.txt"])
        #expect(asked.all.count == 1)
        #expect(await remote.content("doc.txt") == "v2 edited")
        // A removal still asks while declined.
        try FileManager.default.removeItem(at: h.root.appendingPathComponent("doc.txt"))
        await r.sync(paths: ["doc.txt"])
        #expect(asked.all.count == 2)
        #expect(await remote.content("doc.txt") != nil)
    }

    // 14: the network coming back cuts the connection backoff short.
    @Test func networkBackCutsTheConnectionBackoff() async throws {
        let remote = FakeRemote()
        let h = try Harness(remote: remote)
        defer { h.cleanup() }
        let ex = Executor(job: h.job, db: h.db, remote: remote, journal: h.journal, backoff: .seconds(60))
        try write(h.root, "a.txt", "a")
        await remote.fail("a.txt", .connectionClosed)
        let p = try h.scanPlan()
        let run = Task { await ex.run(p, confirm: yes) }
        try await Task.sleep(for: .milliseconds(300))
        let t0 = ContinuousClock.now
        await ex.setPaused(false)
        #expect(await run.value == .done)
        #expect(ContinuousClock.now - t0 < .seconds(5))
        #expect(await remote.content("a.txt") == "a")
    }

    // 15: the CLI's sandbox guard needs a folder below /test.
    @Test func sandboxGuardNeedsAFolderBelowTest() {
        func j(_ root: String, view: UInt64 = 4) -> JobConfig {
            JobConfig(id: "t", localRoot: URL(fileURLWithPath: "/tmp"), viewId: view, remoteRoot: root)
        }
        #expect(j("/test/relais-job").isTestSandbox && j("/test/a/b/").isTestSandbox)
        for bad in ["/test/", "/test//", "/test", "/test/..", "/test/../x", "/test/./", "/testx/a", "test/a"] {
            #expect(!j(bad).isTestSandbox, "\(bad)")
        }
        #expect(!j("/test/x", view: 3).isTestSandbox)
        // SWIFTOLOGY_TEST_VIEW / SWIFTOLOGY_TEST_FOLDER: another view and a nested folder.
        #expect(j("/dev/sandbox/run1", view: 7).isInSandbox(view: 7, folder: "/dev/sandbox/"))
        for bad in ["/dev/sandbox", "/dev/sandboxes/run1", "/dev/x/run1"] {
            #expect(!j(bad, view: 7).isInSandbox(view: 7, folder: "/dev/sandbox"), "\(bad)")
        }
        #expect(!j("/test/x").isInSandbox(view: 4, folder: "/"))
    }

    // 16: the user retries an issue: the next full scan sends it again although the file did not change.
    @Test func retryIssuesSendsThemAgain() async throws {
        let remote = FakeRemote()
        let h = try Harness(remote: remote)
        defer { h.cleanup() }
        try write(h.root, "a.txt", "a")
        await remote.fail("a.txt", .server(code: 0x1234, reason: "refused"))
        let r = runner(h, remote)
        await r.sync(paths: nil)
        #expect(try h.db.item("a.txt")?.state == .issue)
        #expect(try h.scanPlan().actions.isEmpty)
        await r.retryIssues()
        await r.sync(paths: nil)
        #expect(await remote.content("a.txt") == "a")
        #expect(try h.db.item("a.txt")?.state == .synced)
    }
}
