import Foundation
import SprotoKit
import Testing
@testable import SwiftologyEngine

let yes: @Sendable (Plan) async -> Bool = { _ in true }

@Suite struct ExecutorTests {
    @Test func happyPathUpdatesDBAndJournal() async throws {
        let remote = FakeRemote()
        let h = try Harness(remote: remote)
        defer { h.cleanup() }
        try write(h.root, "a.txt", "aaa")
        try write(h.root, "d/b.txt", "b")
        let events = Recorder<ExecEvent>()
        #expect(await h.executor.run(try h.scanPlan(), confirm: yes) { events.append($0) } == .done)
        #expect(await remote.calls == ["mkdir d", "upload d/b.txt 0", "upload a.txt 0"])
        let a = try #require(try h.db.item("a.txt"))
        let node = try #require(await remote.nodes["a.txt"])
        #expect(a.state == .synced && a.fileId == node.fileId && a.syncId == node.syncId && a.md4 == md4(Data("aaa".utf8)))
        #expect(a.size == 3 && a.inode != nil && a.mtimeNs != nil)
        #expect(try h.db.item("d")?.state == .synced)
        #expect(h.journalLines().map { $0["action"]! + " " + $0["path"]! } == ["mkdir d", "upload d/b.txt", "upload a.txt"])
        #expect(h.journalLines().allSatisfy { $0["result"] == "ok" && $0["ts"] != nil })
        #expect(events.all.first == .analyzing(.preparingNAS))
        #expect(events.all.contains(.started(actions: 3, bytes: 4)))
        #expect(events.all.contains(.processing(action: "mkdir", path: "d")))
        #expect(events.all.contains(.processing(action: "upload", path: "a.txt")))
        #expect(events.all.filter { if case .finished = $0 { true } else { false } }.count == 3)
        // Nothing left to do.
        #expect(try h.scanPlan().actions.isEmpty)

        // Rename, modify, remove.
        try FileManager.default.moveItem(at: h.root.appendingPathComponent("d"), to: h.root.appendingPathComponent("e"))
        try write(h.root, "a.txt", "aaaa")
        await remote.clearCalls()
        #expect(await h.executor.run(try h.scanPlan(), confirm: yes) == .done)
        #expect(await remote.calls == ["rename d e", "upload a.txt \(a.syncId!)"])
        #expect(await remote.content("e/b.txt") == "b")
        #expect(await remote.content("a.txt") == "aaaa")
        #expect(try h.db.item("e/b.txt")?.state == .synced && h.db.item("d/b.txt") == nil)
        try FileManager.default.removeItem(at: h.root.appendingPathComponent("e"))
        #expect(await h.executor.run(try h.scanPlan(), confirm: yes) == .done)
        #expect(await remote.nodes.keys.sorted() == ["a.txt"])
        #expect(try h.db.all().map(\.path) == ["a.txt"])
    }

    @Test func throttleSchedulesRetryAndQueueContinues() async throws {
        let remote = FakeRemote()
        let h = try Harness(remote: remote)
        defer { h.cleanup() }
        try write(h.root, "a.txt", "a")
        try write(h.root, "b.txt", "bb")
        await remote.fail("a.txt", .server(code: 0x8004, reason: "throttled"))
        #expect(await h.executor.run(try h.scanPlan(), confirm: yes) == .done)
        let a = try #require(try h.db.item("a.txt"))
        #expect(a.state == .pending && a.attempts == 1)
        #expect((a.retryAt ?? 0) > Int64(Date().timeIntervalSince1970) - 1)
        #expect(try h.db.item("b.txt")?.state == .synced)
        // Not due yet: nothing planned. Due: uploaded.
        #expect(try h.scanPlan().actions.isEmpty)
        var due = a
        due.retryAt = 0
        try h.db.upsert(due)
        #expect(await h.executor.run(try h.scanPlan(), confirm: yes) == .done)
        #expect(try h.db.item("a.txt")?.state == .synced)
    }

    @Test func permanentErrorBecomesIssue() async throws {
        let remote = FakeRemote()
        let h = try Harness(remote: remote)
        defer { h.cleanup() }
        try write(h.root, "a.txt", "a")
        try write(h.root, "b.txt", "bb")
        await remote.fail("a.txt", .server(code: 0x1234, reason: "name not allowed"))
        #expect(await h.executor.run(try h.scanPlan(), confirm: yes) == .done)
        let a = try #require(try h.db.item("a.txt"))
        #expect(a.state == .issue && a.issueKind == "server" && a.issueMsg?.contains("name not allowed") == true)
        #expect(try h.db.item("b.txt")?.state == .synced)
        // No retry until the file changes.
        #expect(try h.scanPlan().actions.isEmpty)
        try write(h.root, "a.txt", "changed")
        #expect(await h.executor.run(try h.scanPlan(), confirm: yes) == .done)
        #expect(try h.db.item("a.txt")?.state == .synced)
    }

    @Test func unreadableFileIsPermissionIssue() async throws {
        let remote = FakeRemote()
        let h = try Harness(remote: remote)
        defer { h.cleanup() }
        let url = try write(h.root, "secret.txt", "s")
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: url.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: url.path) }
        #expect(await h.executor.run(try h.scanPlan(), confirm: yes) == .done)
        #expect(try h.db.item("secret.txt")?.issueKind == "permission")
    }

    @Test func connectionLossPausesAndResumes() async throws {
        let remote = FakeRemote()
        let h = try Harness(remote: remote)
        defer { h.cleanup() }
        try write(h.root, "a.txt", "a")
        try write(h.root, "b.txt", "bb")
        await remote.fail("a.txt", .connectionClosed)
        await remote.setReconnectFailures(2)
        let events = Recorder<ExecEvent>()
        #expect(await h.executor.run(try h.scanPlan(), confirm: yes) { events.append($0) } == .done)
        #expect(await remote.reconnects == 3)
        #expect(events.all.contains(.offline) && events.all.contains(.online))
        let a = try #require(try h.db.item("a.txt"))
        #expect(a.state == .synced && a.attempts == 0)
        #expect(await remote.calls == ["upload a.txt 0", "upload a.txt 0", "upload b.txt 0"])
    }

    @Test func staleSyncIdReuploadsOnTop() async throws {
        let remote = FakeRemote()
        let h = try Harness(remote: remote)
        defer { h.cleanup() }
        try write(h.root, "a.txt", "v1")
        #expect(await h.executor.run(try h.scanPlan(), confirm: yes) == .done)
        await remote.seed("a.txt", "changed on the NAS")
        let nasSync = try #require(await remote.nodes["a.txt"]?.syncId)
        let base = try #require(try h.db.item("a.txt")?.syncId)
        try write(h.root, "a.txt", "v2 from the Mac")
        await remote.clearCalls()
        #expect(await h.executor.run(try h.scanPlan(), confirm: yes) == .done)
        #expect(await remote.calls == ["upload a.txt \(base)", "upload a.txt \(nasSync)"])
        #expect(await remote.content("a.txt") == "v2 from the Mac")
        let nasNow = await remote.nodes["a.txt"]?.syncId
        #expect(try h.db.item("a.txt")?.syncId == nasNow)
        #expect(h.journalLines().last?["result"] == "ok, overwrote a NAS change")
    }

    @Test func thresholdWaitsForConfirm() async throws {
        let remote = FakeRemote()
        let h = try Harness(remote: remote, threshold: 1)
        defer { h.cleanup() }
        for n in ["a", "b", "c"] { try write(h.root, n, n) }
        #expect(await h.executor.run(try h.scanPlan(), confirm: yes) == .done)
        for n in ["a", "b", "c"] { try FileManager.default.removeItem(at: h.root.appendingPathComponent(n)) }
        await remote.clearCalls()
        let plan = try h.scanPlan()
        #expect(plan.needsConfirmation && plan.counts == ["remove": 3])
        let asked = Recorder<Plan>()
        #expect(await h.executor.run(plan, confirm: { asked.append($0); return false }) == .declined)
        #expect(asked.all == [plan])
        #expect(await remote.calls.isEmpty)
        #expect(await remote.nodes.count == 3)
        #expect(await h.executor.run(plan, confirm: yes) == .done)
        #expect(await remote.nodes.isEmpty)
    }

    @Test func authErrorStopsTheQueue() async throws {
        let remote = FakeRemote()
        let h = try Harness(remote: remote)
        defer { h.cleanup() }
        try write(h.root, "a.txt", "a")
        try write(h.root, "b.txt", "bb")
        await remote.fail("a.txt", .server(code: 0x4002, reason: "session expired"))
        #expect(await h.executor.run(try h.scanPlan(), confirm: yes) == .needsLogin)
        #expect(await remote.calls == ["upload a.txt 0"])
        #expect(try h.db.item("a.txt") == nil)
    }

    @Test func failedMkdirHoldsItsChildren() async throws {
        let remote = FakeRemote()
        let h = try Harness(remote: remote)
        defer { h.cleanup() }
        try write(h.root, "d/x.txt", "x")
        await remote.fail("d", .server(code: 0x8004, reason: "busy"))
        #expect(await h.executor.run(try h.scanPlan(), confirm: yes) == .done)
        #expect(await remote.calls == ["mkdir d"])
        let d = try #require(try h.db.item("d")), x = try #require(try h.db.item("d/x.txt"))
        #expect(d.state == .pending && x.state == .pending && x.retryAt == d.retryAt)
    }

    @Test func evictedFileWithICloudDownloadsOffIsIssue() async throws {
        let remote = FakeRemote()
        let h = try Harness(remote: remote, downloadICloud: false)
        defer { h.cleanup() }
        var entry = LocalEntry(relPath: "cloud.txt", kind: .file, inode: 1, size: 10, mtimeNs: 1)
        entry.isEvicted = true
        let plan = Plan(actions: [.upload(entry, syncId: 0)], destructive: 0, threshold: 500)
        #expect(await h.executor.run(plan, confirm: yes) == .done)
        #expect(try h.db.item("cloud.txt")?.issueKind == "icloud")
        #expect(await remote.calls.isEmpty)
    }
}

@Suite struct WatcherTests {
    @Test func reportsRelativePaths() async throws {
        let root = try tempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let seen = Recorder<String>()
        let rescans = Recorder<Bool>()
        let consumer = Task {
            for await event in watch(root, exclusions: Exclusions(JobConfig.presets)) {
                switch event {
                case .paths(let p): p.forEach(seen.append)
                case .rescan: rescans.append(true)
                }
            }
        }
        defer { consumer.cancel() }
        try await Task.sleep(for: .milliseconds(300))
        try write(root, "new.txt", "1")
        try write(root, "sub/x.txt", "x")
        try write(root, "node_modules/z.js", "z")
        try await Task.sleep(for: .milliseconds(200))
        try write(root, "new.txt", "22")
        try FileManager.default.removeItem(at: root.appendingPathComponent("sub/x.txt"))
        // The new dir "sub" may or may not get its own event (FSEvents coalesces); delta() covers both.
        let got = await eventually(10) { Set(seen.all).isSuperset(of: ["new.txt", "sub/x.txt"]) }
        if seen.all.isEmpty && rescans.all.isEmpty {
            Issue.record("FSEvents delivered nothing in 10 s; cannot run in this environment?")
            return
        }
        #expect(got, "seen: \(seen.all)")
        #expect(!seen.all.contains { $0.hasPrefix("node_modules") })
        #expect(!seen.all.contains { $0.hasPrefix("/") || $0.isEmpty })
    }
}

@Suite struct JobRunnerTests {
    @Test func initialNASListingStaysScanningAcrossPauseAndResume() async throws {
        let remote = FakeRemote()
        let h = try Harness(remote: remote)
        defer { h.cleanup() }
        let r = JobRunner(job: h.job, db: h.db, remote: remote, journal: h.journal, confirm: yes,
                          monitorNetwork: false)
        let observed = Recorder<JobStatus>()
        await remote.setBeforeList {
            observed.append(await r.status)
            await r.pause()
            #expect(await r.status.state == .paused)
            await r.resume()
            observed.append(await r.status)
        }
        await r.sync(paths: nil)
        await remote.setBeforeList(nil)
        #expect(observed.all.count == 2)
        #expect(observed.all.allSatisfy { $0.state == .scanning && $0.phase == .listingNAS && $0.queued == 0 })
        #expect(await r.status.state == .idle)
    }

    @Test func planProgressResetsAndDoesNotCountFailedBytesAsSent() async throws {
        let remote = FakeRemote()
        let h = try Harness(remote: remote)
        defer { h.cleanup() }
        try write(h.root, "a", "a")
        try write(h.root, "b", "bb")
        await remote.fail("b", .server(code: 0x1234, reason: "refused"))
        let r = JobRunner(job: h.job, db: h.db, remote: remote, journal: h.journal, confirm: yes,
                          monitorNetwork: false)
        await r.sync(paths: nil)
        let first = await r.status
        #expect(first.actionsTotal == 2 && first.queued == 0)
        #expect(first.bytesTotal == 3 && first.bytesSent == 1 && first.bytesDone == 1)
        #expect(first.currentAction == nil && first.currentPath == nil)
        await r.retryIssues()
        await r.sync(paths: nil)
        let second = await r.status
        #expect(second.actionsTotal == 1 && second.bytesTotal == 2 && second.bytesSent == 2)
        #expect(second.bytesDone == 3 && second.issues.isEmpty)
    }

    @Test func deltaAddsUnknownAncestorsAndSubtrees() throws {
        let root = try tempDir(), state = try tempDir()
        defer {
            try? FileManager.default.removeItem(at: root)
            try? FileManager.default.removeItem(at: state)
        }
        try write(root, "a/b/x.txt", "x")
        try write(root, "d/y.txt", "y")
        try write(root, "other.txt", "o")
        let db = try StateDB(url: state.appendingPathComponent("state.sqlite"))
        try db.upsert(Item(path: "a", kind: .dir, state: .synced))
        try db.upsert(Item(path: "gone", kind: .dir, state: .synced))
        try db.upsert(Item(path: "gone/z.txt", kind: .file, state: .synced))
        let scanner = Scanner(root: root, exclusions: Exclusions(JobConfig.presets))
        // Only the file was reported: its unknown parent "a/b" is added, the known "a" is not.
        let (local, base) = try delta(scanner, db, ["a/b/x.txt", "d", "gone"])
        #expect(Set(local.map(\.relPath)) == ["a/b", "a/b/x.txt", "d", "d/y.txt"])
        #expect(Set(base.map(\.path)) == ["gone", "gone/z.txt"])
        let p = plan(local: local, base: base, hash: noHash)
        #expect(p.actions.map { "\($0.name) \($0.path)" } == ["mkdir d", "mkdir a/b", "upload a/b/x.txt", "upload d/y.txt", "remove gone"])
    }

    @Test func initialSyncThenWatcherUpload() async throws {
        let remote = FakeRemote()
        let root = try tempDir(), state = try tempDir()
        defer {
            try? FileManager.default.removeItem(at: root)
            try? FileManager.default.removeItem(at: state)
        }
        try write(root, "a.txt", "one")
        try write(root, "sub/b.txt", "b")
        let db = try StateDB(url: state.appendingPathComponent("state.sqlite"))
        let runner = JobRunner(job: job(root), db: db, remote: remote, journal: state.appendingPathComponent("journal.jsonl"),
                               confirm: yes, backoff: .milliseconds(10), monitorNetwork: false)
        let states = Recorder<JobStatus.State>()
        let watcher = Task { for await s in runner.statusUpdates { states.append(s.state) } }
        let run = Task { await runner.start() }
        defer {
            run.cancel()
            watcher.cancel()
        }
        #expect(await eventually(10) {
            let b = await remote.content("sub/b.txt"), state = await runner.status.state
            return b == "b" && state == .idle && states.all.last == .idle  // the stream consumer can lag behind
        })
        #expect(await remote.content("a.txt") == "one")
        let initial = states.all
        #expect(initial.contains(.scanning) && initial.contains(.syncing) && initial.last == .idle, "\(initial)")
        let status = await runner.status
        #expect(status.bytesDone == 4 && status.lastSuccess != nil)

        try await Task.sleep(for: .milliseconds(500))  // let FSEvents settle past the initial writes
        try write(root, "a.txt", "two!")
        let uploaded = await eventually(15) { await remote.content("a.txt") == "two!" }
        #expect(uploaded, "the watcher did not trigger an upload")
        #expect(await eventually(5) { await runner.status.state == .idle })
        let after = Array(states.all.dropFirst(initial.count))
        #expect(after.firstIndex(of: .syncing).map { i in after[i...].contains(.idle) } == true, "\(after)")

        await runner.pause()
        #expect(await runner.status.state == .paused)
        await runner.resume()
        #expect(await runner.status.state == .idle)
    }
}

@Suite struct CompareTests {
    func setUp(_ remote: FakeRemote, _ root: URL) async throws {
        let same = try write(root, "same.txt", "same")
        try write(root, "diff.txt", "mac!")
        try write(root, "mac.txt", "m")
        try write(root, "macdir/x.txt", "x")
        let mtime = try FileManager.default.attributesOfItem(atPath: same.path)[.modificationDate] as! Date
        await remote.seed("same.txt", "same", mtime: UInt64(mtime.timeIntervalSince1970))
        await remote.seed("diff.txt", "nas!", mtime: 1)
        await remote.seed("nas.txt", "n")
        await remote.seed("nasdir", nil)
        await remote.seed("nasdir/y.txt", "y")
        await remote.seed("node_modules", nil)  // excluded: ignored, never removed
    }

    @Test func compareAndRebuild() async throws {
        let remote = FakeRemote()
        let h = try Harness(remote: remote)
        defer { h.cleanup() }
        try await setUp(remote, h.root)
        let phases = Recorder<JobStatus.Phase>()
        let c = try await compare(job: h.job, remote: remote) { phases.append($0) }
        #expect(phases.all == [.scanningMac, .listingNAS, .comparingNAS])
        #expect(c.onlyOnMac == ["mac.txt", "macdir"])
        #expect(c.onlyOnNAS == ["nas.txt", "nasdir"])
        #expect(c.different == ["diff.txt"])
        #expect(c.matched == ["same.txt"])

        let (_, outcome) = try await rebuild(job: h.job, db: h.db, executor: h.executor, remote: remote, confirm: yes)
        #expect(outcome == .done)
        let same = try #require(try h.db.item("same.txt"))
        let sameId = await remote.nodes["same.txt"]?.fileId
        #expect(same.state == .synced && same.fileId == sameId && same.md4 == md4(Data("same".utf8)))
        #expect(try h.db.item("diff.txt")?.state == .pending)
        #expect(await remote.nodes.keys.sorted() == ["diff.txt", "node_modules", "same.txt"])
        // The next run uploads what is only on the Mac and overwrites what differs.
        #expect(await h.executor.run(try h.scanPlan(), confirm: yes) == .done)
        #expect(await remote.content("diff.txt") == "mac!")
        #expect(await remote.content("macdir/x.txt") == "x")
        #expect(try h.scanPlan().actions.isEmpty)
    }

    @Test func rebuildRemovesGoThroughThreshold() async throws {
        let remote = FakeRemote()
        let h = try Harness(remote: remote, threshold: 2)
        defer { h.cleanup() }
        try await setUp(remote, h.root)
        let (_, outcome) = try await rebuild(job: h.job, db: h.db, executor: h.executor, remote: remote,
                                             confirm: { _ in false })
        #expect(outcome == .declined)
        #expect(await remote.nodes["nasdir/y.txt"] != nil)
        #expect(await remote.nodes["nas.txt"] != nil)
    }
}

/// Regression tests for the verifier findings: scan errors, threshold bypasses, blocked parents, compare.
@Suite struct SafetyTests {
    func runner(_ h: Harness, _ remote: FakeRemote, confirm: @escaping @Sendable (Plan) async -> Bool = yes) -> JobRunner {
        JobRunner(job: h.job, db: h.db, remote: remote, journal: h.journal, confirm: confirm, backoff: .milliseconds(10),
                  monitorNetwork: false)
    }

    @Test func unreadableFolderIsNeverRemoved() async throws {
        let remote = FakeRemote()
        let h = try Harness(remote: remote)
        let locked = h.root.appendingPathComponent("locked")
        defer {
            chmod(locked.path, 0o755)
            h.cleanup()
        }
        try write(h.root, "locked/b.txt", "b")
        try write(h.root, "locked/sub/c.txt", "c")
        try write(h.root, "a.txt", "a")
        #expect(await h.executor.run(try h.scanPlan(), confirm: yes) == .done)
        let before = await remote.nodes.keys.sorted()
        #expect(chmod(locked.path, 0) == 0)
        // Full scan, FSEvents delta on the folder, and compare: no removes, an issue on the folder.
        let p = try h.scanPlan()
        #expect(p.destructive == 0 && p.counts == ["issue": 1])
        let scanner = Scanner(root: h.root, exclusions: Exclusions(job: h.job))
        let (local, base) = try delta(scanner, h.db, ["locked", "locked/b.txt"])
        #expect(plan(local: local, base: base, hash: noHash).destructive == 0)
        #expect(try await compare(job: h.job, remote: remote).onlyOnNAS.isEmpty)
        await remote.clearCalls()
        #expect(await h.executor.run(p, confirm: yes) == .done)
        #expect(await remote.calls.isEmpty)
        #expect(await remote.nodes.keys.sorted() == before)
        #expect(try h.db.item("locked")?.issueKind == "permission" && h.db.item("locked/sub/c.txt")?.state == .synced)
        #expect(try h.scanPlan().actions.isEmpty)
        // Readable again: back to synced, nothing sent.
        chmod(locked.path, 0o755)
        #expect(await h.executor.run(try h.scanPlan(), confirm: yes) == .done)
        #expect(await remote.calls.isEmpty)
        #expect(try h.db.item("locked")?.state == .synced && h.db.issueCounts().isEmpty)
    }

    @Test func missingOrReplacedRootRemovesNothing() async throws {
        let remote = FakeRemote()
        let h = try Harness(remote: remote)
        defer { h.cleanup() }
        try write(h.root, "a.txt", "a")
        try write(h.root, "d/b.txt", "b")
        let asked = Recorder<Plan>()
        let r = runner(h, remote) { asked.append($0); return false }
        await r.sync(paths: nil)
        #expect(await remote.nodes.count == 3)
        await remote.clearCalls()

        try FileManager.default.removeItem(at: h.root)
        await r.sync(paths: nil)
        #expect(await remote.calls.isEmpty)
        #expect(await r.status.state == .rootMissing)
        #expect(try h.db.all().count == 3)
        await #expect(throws: (any Error).self) { try await compare(job: h.job, remote: remote) }

        // Recreated empty (another inode): 3 removes, under the threshold of 500, still need a confirmation.
        try FileManager.default.createDirectory(at: h.root, withIntermediateDirectories: true)
        await r.sync(paths: nil)
        #expect(asked.all.count == 1 && asked.all.first?.counts == ["remove": 2])
        #expect(await remote.calls.isEmpty)
        #expect(await remote.nodes.count == 3)
    }

    @Test func thresholdAddsUpAcrossDeltaPlans() async throws {
        let remote = FakeRemote()
        let h = try Harness(remote: remote, threshold: 5)
        defer { h.cleanup() }
        let names = (0..<6).map { "f\($0)" }
        for n in names { try write(h.root, n, n) }
        let asked = Recorder<Plan>()
        let r = runner(h, remote) { asked.append($0); return false }
        await r.sync(paths: nil)
        for n in names { try FileManager.default.removeItem(at: h.root.appendingPathComponent(n)) }
        await r.sync(paths: Set(names.prefix(3)))
        #expect(asked.all.isEmpty)
        #expect(await remote.nodes.count == 3)
        await r.sync(paths: Set(names.suffix(3)))  // 3 + 3 > 5 within 10 minutes
        #expect(asked.all.count == 1)
        #expect(await remote.nodes.count == 3)
    }

    @Test func newFileUnderWaitingFolderWaitsWithIt() async throws {
        let remote = FakeRemote()
        let h = try Harness(remote: remote)
        defer { h.cleanup() }
        try write(h.root, "d/x.txt", "x")
        await remote.fail("d", .server(code: 0x8004, reason: "busy"))
        #expect(await h.executor.run(try h.scanPlan(), confirm: yes) == .done)
        try write(h.root, "d/new.txt", "n")
        let p = try h.scanPlan()
        #expect(p.actions.map(\.path) == ["d/new.txt"])
        #expect(await h.executor.run(p, confirm: yes) == .done)
        let d = try #require(try h.db.item("d")), n = try #require(try h.db.item("d/new.txt"))
        #expect(n.state == .pending && n.retryAt == d.retryAt && n.issueKind == nil)
        #expect(await remote.calls == ["mkdir d"])
        // Due: everything goes.
        for var i in try h.db.items(state: .pending) {
            i.retryAt = 0
            try h.db.upsert(i)
        }
        #expect(await h.executor.run(try h.scanPlan(), confirm: yes) == .done)
        #expect(await remote.content("d/new.txt") == "n")
        #expect(await remote.content("d/x.txt") == "x")
    }

    @Test func blockedRenameStaysARename() async throws {
        let remote = FakeRemote()
        let h = try Harness(remote: remote)
        defer { h.cleanup() }
        try write(h.root, "a.txt", "a")
        #expect(await h.executor.run(try h.scanPlan(), confirm: yes) == .done)
        let fileId = try #require(await remote.nodes["a.txt"]?.fileId)
        try FileManager.default.createDirectory(at: h.root.appendingPathComponent("n"), withIntermediateDirectories: true)
        try FileManager.default.moveItem(at: h.root.appendingPathComponent("a.txt"), to: h.root.appendingPathComponent("n/a.txt"))
        await remote.fail("n", .server(code: 0x8004, reason: "busy"))
        #expect(await h.executor.run(try h.scanPlan(), confirm: yes) == .done)
        #expect(try h.db.item("a.txt")?.state == .pending && h.db.item("n/a.txt") == nil)
        for var i in try h.db.items(state: .pending) {
            i.retryAt = 0
            try h.db.upsert(i)
        }
        await remote.clearCalls()
        #expect(await h.executor.run(try h.scanPlan(), confirm: yes) == .done)
        let calls = await remote.calls
        #expect(calls == ["mkdir n", "rename a.txt n/a.txt"])
        #expect(await remote.nodes["n/a.txt"]?.fileId == fileId)
        #expect(try h.db.item("n/a.txt")?.state == .synced)
    }

    @Test func compareHashesWhenTheNASHasNoMtime() async throws {
        let remote = FakeRemote()
        let h = try Harness(remote: remote)
        defer { h.cleanup() }
        try write(h.root, "f.txt", "mac1")
        await remote.seed("f.txt", "nas2")  // same size, no mtime
        let c = try await compare(job: h.job, remote: remote)
        #expect(c.different == ["f.txt"] && c.matched.isEmpty)
    }

    @Test func rebuildLeavesNASItemsAtLocalSymlinks() async throws {
        let remote = FakeRemote()
        let h = try Harness(remote: remote)
        defer { h.cleanup() }
        try FileManager.default.createSymbolicLink(atPath: h.root.appendingPathComponent("link").path, withDestinationPath: "/etc")
        await remote.seed("link", nil)
        await remote.seed("link/y.txt", "y")
        let (c, outcome) = try await rebuild(job: h.job, db: h.db, executor: h.executor, remote: remote, confirm: yes)
        #expect(outcome == .done && c.onlyOnNAS.isEmpty)
        #expect(await remote.nodes["link/y.txt"] != nil)
    }
}
