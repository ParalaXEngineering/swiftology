import Foundation
import SprotoKit
import Testing
@testable import SwiftologyEngine

@Suite struct BackupProgressTests {
    @Test func pendingRetriesClearAfterSuccessfulRetry() async throws {
        let remote = FakeRemote(), h = try Harness(remote: FakeRemote())
        defer { h.cleanup() }
        try write(h.root, "a", "abc")
        await remote.fail("a", .server(code: 0x8004, reason: "busy"))
        let r = runner(h, remote)
        await r.sync(paths: nil)
        let waiting = await r.status
        #expect(waiting.state == .idle && waiting.queued == 0 && waiting.issues.isEmpty)
        #expect(waiting.pendingRetries == 1)
        var item = try #require(try h.db.item("a"))
        #expect(item.state == .pending)
        #expect(await runner(h, remote).status.pendingRetries == 1)
        item.retryAt = 0
        try h.db.upsert(item)
        await r.retryDue()
        #expect(await r.status.pendingRetries == 0)
        #expect(try h.db.item("a")?.state == .synced)
        #expect(await remote.content("a") == "abc")
    }

    @Test(arguments: [SprotoError.otpRequired, .certificateChanged(expected: "old", got: "new")])
    func anotherScanPreservesLoginReason(_ error: SprotoError) async throws {
        let remote = FakeRemote(), h = try Harness(remote: FakeRemote())
        defer { h.cleanup() }
        try write(h.root, "a", "abc")
        await remote.fail("a", error)
        let r = runner(h, remote)
        await r.sync(paths: nil)
        let reason = try #require(await r.status.loginReason)
        try write(h.root, "b", "b")
        let task = Task { await r.sync(paths: nil) }
        defer { task.cancel() }
        #expect(await eventually(3) { await r.status.examined == 2 })
        let scanning = await r.status
        #expect(scanning.state == .needsLogin && scanning.loginReason == reason)
        task.cancel()
        await task.value
        #expect(await r.status.loginReason == reason)
        await r.resume()
        #expect(await r.status.loginReason == nil)
    }

    @Test func initialReconnectAuthenticationClearsRetryDeadline() async throws {
        let remote = FakeRemote(), h = try Harness(remote: FakeRemote())
        defer { h.cleanup() }
        await remote.fail("", .connectionClosed)
        await remote.setReconnectFailures(1, error: .otpRequired)
        let r = JobRunner(job: h.job, db: h.db, remote: remote, journal: h.journal,
                          confirm: yes, backoff: .seconds(30), monitorNetwork: false)
        let task = Task { await r.sync(paths: nil) }
        defer { task.cancel() }
        #expect(await eventually(3) { await r.status.nextRetryAt != nil })
        #expect(await r.status.retryAttempts == 1)
        await r.retryNow()
        #expect(await eventually(3) { await r.status.state == .needsLogin })
        await task.value
        let status = await r.status
        #expect(status.loginReason == .otpRequired)
        #expect(status.nextRetryAt == nil && status.retryAttempts == 0)
        #expect(try h.db.meta("initial_sync_prepared") == nil)
    }

    @Test func scanPlanRunCountersAndReset() async throws {
        let remote = FakeRemote(), h = try Harness(remote: FakeRemote())
        defer { h.cleanup() }
        try write(h.root, "d/a", "abc")
        try write(h.root, "b", "bb")
        await remote.seed("old", "old")
        let r = runner(h, remote)
        await remote.fail("b", .server(code: 0x1234, reason: "refused"))
        await r.sync(paths: nil)
        let first = await r.status
        #expect(first.examined == 3 && first.foldersRead == 1 && first.compared == 3)
        #expect(first.differences == 3 && first.actionTotals == ["mkdir": 1, "upload": 2])
        #expect(first.actionsDone == ["mkdir": 1, "upload": 1])
        #expect(first.phaseStartedAt != nil && first.lastActivityAt != nil)
        #expect(first.verified == 0 && first.verifiedBytes == 0)
        await r.retryNow()
        await r.sync(paths: nil)
        let second = await r.status
        #expect(second.actionTotals == ["upload": 1] && second.actionsDone == ["upload": 1])
        #expect(second.differences == 1 && second.examined == 3)
        #expect(second.verified == 1 && second.verifiedBytes == 2)
        await r.sync(paths: nil)
        #expect(await r.status.verified == 0)
    }

    @Test func sameSizeChangedMetadataCountsOnlySuccessfulHashes() async throws {
        let remote = FakeRemote(), h = try Harness(remote: FakeRemote())
        defer { h.cleanup() }
        try write(h.root, "a", "abc")
        let r = runner(h, remote)
        await r.sync(paths: nil)
        var item = try #require(try h.db.item("a"))
        item.mtimeNs = (item.mtimeNs ?? 0) - 1
        try h.db.upsert(item)
        let statuses = Recorder<JobStatus>()
        let consumer = Task { for await s in r.statusUpdates { statuses.append(s) } }
        defer { consumer.cancel() }
        await r.sync(paths: nil)
        let result = await r.status
        #expect(result.verified == 1 && result.verifiedBytes == 3)
        #expect(result.actionTotals == ["updateDB": 1] && result.actionsDone == ["updateDB": 1])
        #expect(await eventually(2) { statuses.all.contains { $0.phase == .verifying && $0.verified == 1 } })
        await r.sync(paths: nil)
        #expect(await r.status.verified == 0)
    }

    @Test func retryNowReasksDeclinedPlanWithoutRemovingAnything() async throws {
        let remote = FakeRemote(), h = try Harness(remote: FakeRemote(), threshold: 0)
        defer { h.cleanup() }
        try write(h.root, "a", "abc")
        let questions = Recorder<Plan>()
        let r = runner(h, remote, confirm: { questions.append($0); return false })
        await r.sync(paths: nil)
        try FileManager.default.removeItem(at: h.root.appendingPathComponent("a"))
        let task = Task { await r.start() }
        defer { task.cancel() }
        #expect(await eventually(3) { await r.status.state == .needsConfirmation })
        #expect(questions.all.count == 1)
        await r.retryNow()
        #expect(await eventually(3) { questions.all.count == 2 })
        #expect(await remote.content("a") == "abc")
        #expect(questions.all.allSatisfy { $0.needsConfirmation && $0.counts == ["remove": 1] })
        task.cancel()
        await task.value
    }

    @Test func overwriteCountersStaySeparateFromUploads() async throws {
        let remote = FakeRemote(), h = try Harness(remote: FakeRemote())
        defer { h.cleanup() }
        try write(h.root, "a", "a")
        let r = runner(h, remote)
        await r.sync(paths: nil)
        #expect(await r.status.overwritesTotal == 0)
        try write(h.root, "a", "longer")
        try write(h.root, "new", "new")
        await r.sync(paths: nil)
        let status = await r.status
        #expect(status.overwritesTotal == 1 && status.overwritesDone == 1)
        #expect(status.actionTotals["upload"] == 2 && status.actionsDone["upload"] == 2)
    }

    @Test func retryNowCutsBackoffAndClearsDeadlineWhenOnline() async throws {
        let remote = FakeRemote(), h = try Harness(remote: FakeRemote())
        defer { h.cleanup() }
        try write(h.root, "a", "abc")
        let r = JobRunner(job: h.job, db: h.db, remote: remote, journal: h.journal,
                          confirm: yes, backoff: .seconds(30), monitorNetwork: false)
        await remote.fail("a", .connectionClosed)
        let task = Task { await r.sync(paths: nil) }
        defer { task.cancel() }
        #expect(await eventually(3) { await r.status.nextRetryAt != nil })
        let offline = await r.status
        #expect(offline.state == .offline && offline.retryAttempts == 1)
        #expect((offline.nextRetryAt?.timeIntervalSinceNow ?? 0) > 20)
        await r.retryNow()
        #expect(await eventually(3) { await r.status.state == .idle })
        await task.value
        let online = await r.status
        #expect(online.nextRetryAt == nil && online.retryAttempts == 0)
        #expect(online.actionsDone == ["upload": 1])
    }

    @Test func retryCallbackCanKickBeforeSleep() async throws {
        let remote = FakeRemote(), h = try Harness(remote: FakeRemote())
        defer { h.cleanup() }
        try write(h.root, "a", "abc")
        let executor = Executor(job: h.job, db: h.db, remote: remote, journal: h.journal, backoff: .seconds(30))
        await remote.fail("a", .connectionClosed)
        let finished = Recorder<Bool>()
        let plan = try h.scanPlan()
        let task = Task {
            let result = await executor.run(plan, confirm: yes) { event in
                if case .retryScheduled = event { await executor.setPaused(false) }
            }
            finished.append(result == .done)
        }
        defer { task.cancel() }
        #expect(await eventually(2) { finished.all == [true] })
        task.cancel()
        await task.value
    }

    @Test func scanThrottleKeepsExactFinalCount() throws {
        let root = try tempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        for i in 0..<500 { try write(root, "\(i)", "x") }
        var counts: [Int] = []
        let start = Date()
        let entries = try Scanner(root: root, exclusions: Exclusions([])).scan { count, path in
            counts.append(count)
            #expect(!path.isEmpty)
        }
        #expect(entries.count == 500 && counts.last == 500)
        #expect(counts.count <= Int(Date().timeIntervalSince(start) / 0.25) + 3)
    }

    @Test func comparisonReportsExactFinalCounts() async throws {
        let remote = FakeRemote(), root = try tempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        try write(root, "d/a", "a")
        await remote.seed("d", nil)
        await remote.seed("d/a", "a")
        await remote.seed("other", "b")
        let events = Recorder<ExecEvent>()
        _ = try await compare(job: job(root), remote: remote, report: { events.append($0) })
        #expect(events.all.contains(.progress(phase: .scanningMac, count: 2, path: "d/a", differences: 0, bytes: 0)))
        #expect(events.all.contains(.progress(phase: .listingNAS, count: 2, path: "", differences: 0, bytes: 0)))
        #expect(events.all.last == .progress(phase: .comparingNAS, count: 3, path: "", differences: 1, bytes: 0))
    }
}
