import Foundation
import SprotoKit
import Testing
@testable import SwiftologyEngine

/// Regression tests for the fifth verification round.
@Suite struct Round5Tests {
    func rm(_ h: Harness, _ p: String) throws { try FileManager.default.removeItem(at: h.root.appendingPathComponent(p)) }

    // Planner cost: a 10k-file folder emptied and 1000 dirs removed must not cost a pass over the base per remove.
    @Test func plannerCostIsLinearInRemovals() {
        var base: [Item] = [synced("keep", .dir, inode: 1)]
        var ino: UInt64 = 10
        for i in 0..<10_000 {
            ino += 1
            base.append(synced("keep/f\(i)", inode: ino))
        }
        for d in 0..<1000 {
            ino += 1
            base.append(synced("d\(d)", .dir, inode: ino))
            for j in 0..<10 {
                ino += 1
                base.append(synced("d\(d)/f\(j)", inode: ino))
            }
        }
        let t0 = ContinuousClock.now
        let p = plan(local: [e("keep", .dir, inode: 1)], base: base, threshold: 0, hash: noHash)
        #expect(ContinuousClock.now - t0 < .seconds(5))
        #expect(p.destructive == 10_000 + 1000 * 11 && p.counts["remove"] == 11_000)
    }

    // Saving one file again and again is not a mass deletion: the 10-minute window counts removals only.
    @Test func repeatedSavesOfOneFileNeverAsk() async throws {
        let remote = FakeRemote()
        let h = try Harness(remote: remote, threshold: 5)
        defer { h.cleanup() }
        try write(h.root, "a.txt", "v0")
        let asked = Recorder<Int>()
        let r = runner(h, remote) { asked.append($0.destructive); return false }
        await r.sync(paths: nil)
        for i in 1...10 {
            try write(h.root, "a.txt", "v\(i) " + String(repeating: "x", count: i))
            await r.sync(paths: ["a.txt"])
        }
        #expect(asked.all.isEmpty)
        #expect(await remote.content("a.txt")?.hasPrefix("v10 ") == true)
        #expect(recentDestructive(h.db) == 0)
    }

    // A lost DB with the backup on the NAS: adopted, only what differs is sent (once, on top of the NAS version),
    // and what is only on the NAS stays.
    @Test func lostDBIsAdoptedNotReuploaded() async throws {
        let remote = FakeRemote()
        let h = try Harness(remote: remote)
        let state = try tempDir()
        defer {
            h.cleanup()
            try? FileManager.default.removeItem(at: state)
        }
        for i in 0..<20 { try write(h.root, "d/f\(i).txt", "content \(i)") }
        await runner(h, remote).sync(paths: nil)
        await remote.seed("nas-only.txt", "kept")
        try write(h.root, "d/f0.txt", "changed while the DB was lost")
        let sid = try #require(await remote.nodes["d/f0.txt"]).syncId
        let db = try StateDB(url: state.appendingPathComponent("state.sqlite"))
        let fresh = JobRunner(job: h.job, db: db, remote: remote, journal: state.appendingPathComponent("journal.jsonl"),
                              confirm: yes, backoff: .milliseconds(10), monitorNetwork: false)
        await remote.clearCalls()
        await fresh.sync(paths: nil)
        #expect(await remote.calls == ["upload d/f0.txt \(sid)"])
        #expect(await remote.content("d/f0.txt") == "changed while the DB was lost")
        #expect(await remote.content("nas-only.txt") == "kept")
        #expect(try db.items(state: .synced).count == 21)
        await remote.clearCalls()
        await fresh.sync(paths: nil)
        #expect(await remote.calls.isEmpty)
    }

    // needsLogin says which login to ask for; resume clears it. DriveRemote takes a new session in place.
    @Test func needsLoginSaysWhichLogin() async throws {
        let remote = FakeRemote()
        let h = try Harness(remote: remote)
        defer { h.cleanup() }
        try write(h.root, "a.txt", "a")
        await remote.fail("a.txt", .otpRequired)
        let r = runner(h, remote)
        await r.sync(paths: nil)
        let st = await r.status
        #expect(st.state == .needsLogin && st.loginReason == .otpRequired)
        await r.resume()
        #expect(await r.status.loginReason == nil)
    }

    @Test func setSessionReplacesTheSession() async {
        let s = SessionConfig(host: "nas.invalid", user: "u", session: "old", serverId: "", certSha256: "",
                              deviceUuid: "d", restoreId: "r")
        let r = DriveRemote(session: s, viewId: 4, remoteRoot: "/test/x")
        var s2 = s
        s2.session = "new"
        await r.setSession(s2)
        #expect(await r.session.session == "new")
    }

    // A second start() returns at once and does not end the first one's status stream or trigger.
    @Test func secondStartIsIgnored() async throws {
        let remote = FakeRemote()
        let h = try Harness(remote: remote)
        defer { h.cleanup() }
        try write(h.root, "a.txt", "a")
        await remote.fail("a.txt", .server(code: 0x1234, reason: "refused"))
        let r = runner(h, remote)
        let ended = Recorder<Bool>()
        let consumer = Task {
            for await _ in r.statusUpdates {}
            ended.append(true)
        }
        defer { consumer.cancel() }
        let run1 = Task { await r.start() }
        #expect(await eventually(10) {
            guard (try? h.db.item("a.txt"))?.state == .issue else { return false }
            return await r.status.state == .idle
        })
        let run2 = Task { await r.start() }
        run2.cancel()
        await run2.value
        await r.retryIssues()
        #expect(await eventually(10) { await remote.content("a.txt") == "a" })
        #expect(ended.all.isEmpty)
        run1.cancel()
        await run1.value
    }

    // A declined "job folder replaced" plan is answered: later edits are sent without asking, removals still ask.
    @Test func declinedReplacedFolderDoesNotAskAtEveryEdit() async throws {
        let remote = FakeRemote()
        let h = try Harness(remote: remote)
        defer { h.cleanup() }
        try write(h.root, "a.txt", "a")
        try write(h.root, "b.txt", "b")
        let asked = Recorder<String>()
        let r = runner(h, remote) { asked.append($0.reason ?? "-"); return false }
        await r.sync(paths: nil)
        try h.db.setMeta("root_id", "other:1")
        try rm(h, "a.txt")
        await r.sync(paths: nil)
        #expect(asked.all == ["job folder replaced"])
        try write(h.root, "c.txt", "c")
        await r.sync(paths: ["c.txt"])
        #expect(asked.all.count == 1)
        #expect(await remote.content("c.txt") == "c")
        #expect(await remote.nodes["a.txt"] != nil)
        try rm(h, "b.txt")
        await r.sync(paths: ["b.txt"])
        #expect(asked.all == ["job folder replaced", "declined earlier"])
        #expect(await remote.nodes["b.txt"] != nil)
    }

    // While a plan stays declined, a due retry whose file is gone does not turn into a full scan that asks again.
    @Test func dueRetryWhileDeclinedDoesNotAskAgain() async throws {
        let remote = FakeRemote()
        let h = try Harness(remote: remote, threshold: 2)
        defer { h.cleanup() }
        for i in 0..<3 { try write(h.root, "f\(i)", "\(i)") }
        let asked = Recorder<Int>()
        let r = runner(h, remote) { asked.append($0.destructive); return false }
        await r.sync(paths: nil)
        try write(h.root, "f0", "edited")
        await remote.fail("f0", .server(code: 0x8004, reason: "busy"))
        await r.sync(paths: ["f0"])
        #expect(try h.db.item("f0")?.state == .pending)
        for i in 0..<3 { try rm(h, "f\(i)") }
        await r.sync(paths: nil)
        #expect(asked.all == [3])
        for _ in 0..<3 {
            var x = try #require(try h.db.item("f0"))
            x.retryAt = 0
            try h.db.upsert(x)
            await r.retryDue()
        }
        #expect(asked.all == [3])
        #expect(await remote.nodes.count == 3)
    }

    @Test func nestedJobsOverlap() {
        func j(_ local: String, _ remote: String, view: UInt64 = 4) -> JobConfig {
            JobConfig(id: "x", localRoot: URL(fileURLWithPath: local), viewId: view, remoteRoot: remote)
        }
        let a = j("/tmp/a", "/test/a")
        #expect(a.overlaps(j("/tmp/a/b", "/test/z")))
        #expect(a.overlaps(j("/tmp/c", "/test/a/Projects/")))
        #expect(a.overlaps(j("/tmp/c", "/", view: 4)))
        #expect(!a.overlaps(j("/tmp/ab", "/test/ab")))
        #expect(!a.overlaps(j("/tmp/c", "/test/a", view: 3)))
    }

    // A first backup cut short (auth error) has recorded the folder: a restart is not a "replaced folder".
    @Test func interruptedFirstBackupIsNotAReplacedFolder() async throws {
        let remote = FakeRemote()
        let h = try Harness(remote: remote)
        defer { h.cleanup() }
        for n in ["a.txt", "b.txt", "c.txt"] { try write(h.root, n, n) }
        await remote.fail("c.txt", .server(code: 0x4001, reason: "expired"))
        await runner(h, remote).sync(paths: nil)
        #expect(try h.db.meta("root_id") != nil)
        try rm(h, "a.txt")
        let asked = Recorder<Int>()
        await runner(h, remote) { asked.append($0.destructive); return false }.sync(paths: nil)
        #expect(asked.all.isEmpty)
        #expect(await remote.nodes["a.txt"] == nil)
    }

    // A confirmed plan while the user paused shows paused, not syncing.
    @Test func confirmingWhilePausedStaysPaused() async throws {
        let remote = FakeRemote()
        let h = try Harness(remote: remote, threshold: 0)
        defer { h.cleanup() }
        try write(h.root, "a.txt", "a")
        let asked = Recorder<Bool>()
        let r = runner(h, remote) { _ in asked.append(true); return true }
        await r.sync(paths: nil)
        try rm(h, "a.txt")
        await r.pause()
        let s = Task { await r.sync(paths: nil) }
        #expect(await eventually(5) { !asked.all.isEmpty })
        #expect(await eventually(2) { await r.status.state == .paused })
        try await Task.sleep(for: .milliseconds(200))
        #expect(await r.status.state == .paused)
        #expect(await remote.nodes["a.txt"] != nil)
        await r.resume()
        await s.value
        #expect(await remote.nodes["a.txt"] == nil)
    }

    // Pause then resume while the executor keeps failing to reconnect: offline, not syncing.
    @Test func pauseResumeWhileReconnectingStaysOffline() async throws {
        let remote = FakeRemote()
        let h = try Harness(remote: remote)
        defer { h.cleanup() }
        try write(h.root, "a.txt", "a")
        let r = runner(h, remote)
        await r.sync(paths: nil)
        try write(h.root, "b.txt", "b")
        await remote.fail("b.txt", .connectionClosed)
        await remote.setReconnectFailures(1_000_000)
        let s = Task { await r.sync(paths: ["b.txt"]) }
        #expect(await eventually(5) { await r.status.state == .offline })
        await r.pause()
        #expect(await r.status.state == .paused)
        await r.resume()
        #expect(await r.status.state == .offline)
        s.cancel()
        await s.value
    }

    @Test func samplesListRemovalsFirst() {
        var base = (0..<20).map { synced("r\($0)", inode: UInt64(100 + $0)) }
        base += (0..<12).map { synced("m\($0)", inode: UInt64(200 + $0)) }
        let local = (0..<12).map { e("m\($0)", inode: UInt64(200 + $0), size: 2) }
        let p = plan(local: local, base: base, threshold: 5, hash: noHash)
        #expect(p.needsConfirmation && p.threshold == 5)
        #expect(p.samples.count == 10 && p.samples.allSatisfy { $0.hasPrefix("r") })
        #expect(p.destructiveRows.first?.removed == true && p.destructiveRows.last?.removed == false)
    }

    @Test func lastSuccessSurvivesARestart() async throws {
        let remote = FakeRemote()
        let h = try Harness(remote: remote)
        defer { h.cleanup() }
        try write(h.root, "a.txt", "a")
        await runner(h, remote).sync(paths: nil)
        #expect(await runner(h, remote).status.lastSuccess != nil)
    }

    // Paused: not even the job folder check touches the NAS.
    @Test func pausedExecutorDoesNotCheckTheJobFolder() async throws {
        let fake = FakeRemote()
        let h = try Harness(remote: fake)
        defer { h.cleanup() }
        let remote = HookRemote(fake, rootFailures: 100)
        let ex = Executor(job: h.job, db: h.db, remote: remote, journal: h.journal, backoff: .milliseconds(10))
        try write(h.root, "a.txt", "a")
        await ex.setPaused(true)
        let p = try h.scanPlan()
        let run = Task { await ex.run(p, confirm: yes) }
        try await Task.sleep(for: .milliseconds(300))
        #expect(await remote.rootFailures == 100)
        run.cancel()
        #expect(await run.value == .cancelled)
    }

    // An iCloud download that keeps failing becomes an icloud issue (section 5.5) instead of a retry forever.
    @Test func iCloudFailuresEndAsAnIssue() async throws {
        let remote = FakeRemote()
        let h = try Harness(remote: remote)
        defer { h.cleanup() }
        let url = try write(h.root, "a.txt", "a")
        let st = try #require(try Scanner(root: h.root, exclusions: Exclusions([])).refresh("a.txt"))
        var evicted = st
        evicted.isEvicted = true
        let p = Plan(actions: [.upload(evicted, syncId: 0)], destructive: 0, threshold: 500)
        #expect(await h.executor.run(p, confirm: yes) == .done)
        #expect(try h.db.item("a.txt")?.state == .pending)
        var row = try #require(try h.db.item("a.txt"))
        row.attempts = 4
        try h.db.upsert(row)
        #expect(await h.executor.run(p, confirm: yes) == .done)
        #expect(try h.db.item("a.txt")?.issueKind == "icloud")
        #expect(await remote.nodes["a.txt"] == nil)
        _ = url
    }
}
