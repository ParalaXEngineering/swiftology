import Foundation
import SprotoKit
import Testing
@testable import SwiftologyEngine

extension FakeRemote {
    func clearHash(_ path: String) { nodes[path]?.md4 = "" }
}

func runner(_ h: Harness, _ remote: FakeRemote, confirm: @escaping @Sendable (Plan) async -> Bool = yes) -> JobRunner {
    JobRunner(job: h.job, db: h.db, remote: remote, journal: h.journal, confirm: confirm, backoff: .milliseconds(10),
              monitorNetwork: false)
}

func mv(_ h: Harness, _ a: String, _ b: String) throws {
    try FileManager.default.moveItem(at: h.root.appendingPathComponent(a), to: h.root.appendingPathComponent(b))
}

/// Regression tests for the second verification round.
@Suite struct Round2Tests {
    @Test func dirReplacedBySymlinkKeepsItsNASCopy() async throws {
        let remote = FakeRemote()
        let h = try Harness(remote: remote)
        let ext = try tempDir()
        defer {
            h.cleanup()
            try? FileManager.default.removeItem(at: ext)
        }
        try write(h.root, "Photos/a.jpg", "a")
        try write(h.root, "Photos/b.jpg", "b")
        #expect(await h.executor.run(try h.scanPlan(), confirm: yes) == .done)
        try FileManager.default.moveItem(at: h.root.appendingPathComponent("Photos"), to: ext.appendingPathComponent("Photos"))
        try FileManager.default.createSymbolicLink(at: h.root.appendingPathComponent("Photos"),
                                                   withDestinationURL: ext.appendingPathComponent("Photos"))
        let p = try h.scanPlan()
        #expect(p.destructive == 0 && !p.actions.contains { $0.name == "remove" }, "\(p.actions.map(\.name))")
        #expect(await h.executor.run(p, confirm: yes) == .done)
        #expect(await remote.content("Photos/a.jpg") == "a")
        // Back to a real dir: the kept NAS copy is not removed either.
        try FileManager.default.removeItem(at: h.root.appendingPathComponent("Photos"))
        try FileManager.default.moveItem(at: ext.appendingPathComponent("Photos"), to: h.root.appendingPathComponent("Photos"))
        let back = try h.scanPlan()
        #expect(back.destructive == 0 && !back.actions.contains { $0.name == "remove" }, "\(back.actions.map(\.name))")
        #expect(await h.executor.run(back, confirm: yes) == .done)
        #expect(await remote.content("Photos/b.jpg") == "b")
    }

    @Test func declinedPlanStaysDeclinedForDeltas() async throws {
        let remote = FakeRemote()
        let h = try Harness(remote: remote, threshold: 2)
        defer { h.cleanup() }
        for i in 0..<3 { try write(h.root, "P/f\(i)", "\(i)") }
        try write(h.root, "Q/g", "g")
        let asked = Recorder<Int>()
        let no = runner(h, remote) { asked.append($0.destructive); return false }
        await no.sync(paths: nil)
        for i in 0..<3 { try FileManager.default.removeItem(at: h.root.appendingPathComponent("P/f\(i)")) }
        await no.sync(paths: nil)  // 3 removes > 2: asked, declined
        #expect(asked.all == [3])
        #expect(await no.status.state == .needsConfirmation)
        await no.sync(paths: ["P/f0"])  // 1 remove, under the threshold: still asks
        #expect(asked.all == [3, 1])
        #expect(await remote.nodes["P/f0"] != nil)
        // A confirmed full scan settles it: deltas use the normal threshold again.
        await runner(h, remote).sync(paths: nil)
        #expect(await remote.nodes["P/f0"] == nil)
        try FileManager.default.removeItem(at: h.root.appendingPathComponent("Q/g"))
        await no.sync(paths: ["Q/g"])
        #expect(asked.all == [3, 1])
        #expect(await remote.nodes["Q/g"] == nil)
    }

    @Test func issueThenRenameSendsTheContent() async throws {
        let remote = FakeRemote()
        let h = try Harness(remote: remote)
        defer { h.cleanup() }
        try write(h.root, "f.txt", "old")
        #expect(await h.executor.run(try h.scanPlan(), confirm: yes) == .done)
        try write(h.root, "f.txt", "new content")
        await remote.fail("f.txt", .server(code: 0x1234, reason: "quota"))
        #expect(await h.executor.run(try h.scanPlan(), confirm: yes) == .done)
        #expect(try h.db.item("f.txt")?.state == .issue)
        try mv(h, "f.txt", "g.txt")
        #expect(await h.executor.run(try h.scanPlan(), confirm: yes) == .done)
        #expect(await remote.content("g.txt") == "new content")
        #expect(try h.db.item("g.txt")?.state == .synced && h.scanPlan().actions.isEmpty)
    }

    @Test func renameWithNewMtimeLandsOnTheRenamedRow() async throws {
        let remote = FakeRemote()
        let h = try Harness(remote: remote)
        defer { h.cleanup() }
        let f = try write(h.root, "f.txt", "same")
        #expect(await h.executor.run(try h.scanPlan(), confirm: yes) == .done)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_000_000)], ofItemAtPath: f.path)
        try mv(h, "f.txt", "g.txt")
        let p = try h.scanPlan()
        #expect(p.actions.map(\.name) == ["rename", "updateDB"])
        #expect(await h.executor.run(p, confirm: yes) == .done)
        #expect(try h.scanPlan().actions.isEmpty)
    }

    @Test func removeIsSkippedWhenTheFileIsBack() async throws {
        let remote = FakeRemote()
        let h = try Harness(remote: remote)
        let tmp = try tempDir()
        defer {
            h.cleanup()
            try? FileManager.default.removeItem(at: tmp)
        }
        try write(h.root, "f.txt", "keep")
        #expect(await h.executor.run(try h.scanPlan(), confirm: yes) == .done)
        try FileManager.default.moveItem(at: h.root.appendingPathComponent("f.txt"), to: tmp.appendingPathComponent("f.txt"))
        let p = try h.scanPlan()
        #expect(p.counts == ["remove": 1])
        try FileManager.default.moveItem(at: tmp.appendingPathComponent("f.txt"), to: h.root.appendingPathComponent("f.txt"))
        #expect(await h.executor.run(p, confirm: yes) == .done)
        #expect(await remote.content("f.txt") == "keep")
        #expect(try h.db.item("f.txt")?.state == .synced)
        #expect(h.journalLines().last?["result"] == "skipped: back locally")
    }

    @Test func deltaWithTheRootGoneRemovesNothing() async throws {
        let remote = FakeRemote()
        let h = try Harness(remote: remote)
        defer { h.cleanup() }
        try write(h.root, "dir/a.txt", "a")
        let r = runner(h, remote)
        await r.sync(paths: nil)
        await remote.clearCalls()
        let moved = h.root.deletingLastPathComponent().appendingPathComponent(UUID().uuidString)
        try FileManager.default.moveItem(at: h.root, to: moved)
        defer { try? FileManager.default.moveItem(at: moved, to: h.root) }
        let scanner = Scanner(root: h.root, exclusions: Exclusions(job: h.job))
        #expect(throws: (any Error).self) { try delta(scanner, h.db, ["dir"]) }
        await r.sync(paths: ["dir"])
        #expect(await r.status.state == .rootMissing)
        #expect(await remote.calls.isEmpty)
        // A remove planned before the root went away is skipped too.
        let item = try #require(try h.db.item("dir"))
        #expect(await h.executor.run(Plan(actions: [.remove(item)], destructive: 2, threshold: 500), confirm: yes) == .done)
        #expect(await remote.calls.isEmpty)
    }

    @Test func resumeAfterLoginReplans() async throws {
        let remote = FakeRemote()
        let h = try Harness(remote: remote)
        defer { h.cleanup() }
        try write(h.root, "a.txt", "a")
        try write(h.root, "bb.txt", "bb")
        try write(h.root, "ccc.txt", "ccc")
        await remote.fail("bb.txt", .server(code: 0x4001, reason: "login"))
        let r = runner(h, remote)
        let run = Task { await r.start() }
        defer { run.cancel() }
        #expect(await eventually(10) { await r.status.state == .needsLogin })
        #expect(await remote.content("ccc.txt") == nil)
        await r.resume()
        #expect(await eventually(10) { await remote.content("ccc.txt") == "ccc" })
        #expect(await remote.content("bb.txt") == "bb")
    }

    @Test func dueRetryUnderUnreadableFolderBacksOff() async throws {
        let remote = FakeRemote()
        let h = try Harness(remote: remote)
        let d = h.root.appendingPathComponent("d")
        defer {
            chmod(d.path, 0o755)
            h.cleanup()
        }
        try write(h.root, "d/x.txt", "x")
        await remote.fail("d/x.txt", .server(code: 0x8004, reason: "busy"))
        let r = runner(h, remote)
        await r.sync(paths: nil)
        var x = try #require(try h.db.item("d/x.txt"))
        #expect(x.state == .pending && x.attempts == 1)
        x.retryAt = 0
        try h.db.upsert(x)
        #expect(chmod(d.path, 0) == 0)
        await r.retryDue()
        let after = try #require(try h.db.item("d/x.txt"))
        #expect(after.state == .pending && after.attempts == 2)
        #expect((after.retryAt ?? 0) >= Int64(Date().timeIntervalSince1970))
    }

    @Test func treeQueriesUseTheIndex() throws {
        let state = try tempDir()
        defer { try? FileManager.default.removeItem(at: state) }
        let db = try StateDB(url: state.appendingPathComponent("state.sqlite"))
        try db.transaction {
            for i in 0..<50_000 { try db.upsert(Item(path: "d\(i / 50)/f\(i)", kind: .file, state: .synced)) }
            for p in ["a", "a/x", "a b", "a0", "ab", "a/y/z"] { try db.upsert(Item(path: p, kind: .file, state: .synced)) }
        }
        #expect(try db.items(under: "a").map(\.path) == ["a", "a/x", "a/y/z"])
        let start = ContinuousClock.now
        for k in 0..<1000 { #expect(try db.items(under: "d\(k)").count == 50) }
        let took = ContinuousClock.now - start
        #expect(took < .seconds(2), "1000 tree queries over 50k rows took \(took)")  // a table scan each: ~5 s
        try db.deleteTree("a")
        #expect(try db.item("a b") != nil && db.item("a0") != nil && db.item("a/x") == nil)
    }

    // Minor findings.

    @Test func hardLinkUnderUnreadableDirIsNotARename() {
        let base = [Item(path: "U", kind: .dir, inode: 10, size: 0, mtimeNs: 1, fileId: "d", syncId: 1, state: .synced),
                    Item(path: "U/f", kind: .file, inode: 11, size: 1, mtimeNs: 1, md4: "x", fileId: "f", syncId: 2, state: .synced)]
        var u = LocalEntry(relPath: "U", kind: .dir, inode: 10, size: 0, mtimeNs: 1)
        u.readError = "permission"
        let link = LocalEntry(relPath: "h", kind: .file, inode: 11, size: 1, mtimeNs: 1)
        #expect(plan(local: [u, link], base: base) { _ in "x" }.actions.map(\.name) == ["issue", "upload"])
    }

    @Test func staleUploadOntoANASFolderIsAnIssue() async throws {
        let remote = FakeRemote()
        let h = try Harness(remote: remote)
        defer { h.cleanup() }
        await remote.seed("f.txt", nil)
        try write(h.root, "f.txt", "mac")
        #expect(await h.executor.run(try h.scanPlan(), confirm: yes) == .done)
        #expect(try h.db.item("f.txt")?.issueKind == "refused")
        #expect(await remote.nodes["f.txt"]?.isDir == true)
    }

    @Test func thresholdSumSurvivesARestart() async throws {
        let remote = FakeRemote()
        let h = try Harness(remote: remote, threshold: 5)
        defer { h.cleanup() }
        let names = (0..<6).map { "f\($0)" }
        for n in names { try write(h.root, n, n) }
        let asked = Recorder<Int>()
        await runner(h, remote).sync(paths: nil)
        for n in names { try FileManager.default.removeItem(at: h.root.appendingPathComponent(n)) }
        await runner(h, remote) { asked.append($0.destructive); return false }.sync(paths: Set(names.prefix(3)))
        #expect(asked.all.isEmpty)
        await runner(h, remote) { asked.append($0.destructive); return false }.sync(paths: Set(names.suffix(3)))
        #expect(asked.all == [3])
        #expect(await remote.nodes.count == 3)
    }

    @Test func dbWithoutRootIdAsksOnce() async throws {
        let remote = FakeRemote()
        let h = try Harness(remote: remote)
        defer { h.cleanup() }
        try write(h.root, "a.txt", "a")
        try write(h.root, "b.txt", "b")
        #expect(await h.executor.run(try h.scanPlan(), confirm: yes) == .done)  // no root_id recorded
        try FileManager.default.removeItem(at: h.root.appendingPathComponent("a.txt"))
        let asked = Recorder<Int>()
        await runner(h, remote) { asked.append($0.destructive); return false }.sync(paths: nil)
        #expect(asked.all == [1])
        #expect(await remote.nodes["a.txt"] != nil)
        #expect(rootIdentity(h.root)?.contains(":") == true)
    }

    @Test func unhashableLocalFileIsDifferent() async throws {
        let remote = FakeRemote()
        let h = try Harness(remote: remote)
        let f = try write(h.root, "f.txt", "mac1")
        defer {
            chmod(f.path, 0o644)
            h.cleanup()
        }
        await remote.seed("f.txt", "nas2")
        await remote.clearHash("f.txt")
        #expect(chmod(f.path, 0) == 0)
        let c = try await compare(job: h.job, remote: remote)
        #expect(c.different == ["f.txt"] && c.matched.isEmpty)
    }

    @Test func watcherDedupsPathsInOrder() async {
        let (stream, continuation) = AsyncStream.makeStream(of: WatchEvent.self)
        let box = WatchBox(root: "/r", exclusions: Exclusions([]), continuation: continuation)
        box.handle(["/r/a", "/r/b", "/r/a"], [0, 0, 0])
        var it = stream.makeAsyncIterator()
        #expect(await it.next() == .paths(["a", "b"]))
    }

    @Test func certificateChangeAsksTheUser() {
        #expect(classify(SprotoError.certificateChanged(expected: "a", got: "b")) == .auth)
    }

    @Test func statusUpdatesEndWithTheRunner() async throws {
        let remote = FakeRemote()
        let h = try Harness(remote: remote)
        defer { h.cleanup() }
        let r = runner(h, remote)
        let ended = Recorder<Bool>()
        let consumer = Task {
            for await _ in r.statusUpdates {}
            ended.append(true)
        }
        defer { consumer.cancel() }
        let run = Task { await r.start() }
        #expect(await eventually(10) { await r.status.state == .idle })
        run.cancel()
        await run.value
        #expect(await eventually(5) { !ended.all.isEmpty })
    }
}
