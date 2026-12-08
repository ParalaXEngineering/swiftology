import Foundation
import Testing
@testable import SwiftologyEngine

@Suite struct MigrationTests {
    @Test func stoppedJobDoesNotPrepareOrWriteToNAS() async throws {
        let remote = FakeRemote()
        let h = try Harness(remote: remote)
        defer { h.cleanup() }
        var stopped = h.job
        stopped.enabled = false
        try write(h.root, "local", "not sent")
        let r = JobRunner(job: stopped, db: h.db, remote: remote, journal: h.journal, confirm: yes,
                          monitorNetwork: false)
        await r.start()
        #expect(await remote.calls.isEmpty)
        #expect(try h.db.meta("initial_sync_prepared") == nil)
        #expect(await r.status.state == .paused)
    }

    @Test func adoptedOverwritesAreConfirmedBeforeAnyNASWrite() async throws {
        let remote = FakeRemote()
        let h = try Harness(remote: remote, threshold: 1)
        defer { h.cleanup() }
        for i in 0..<3 {
            try write(h.root, "f\(i)", "Mac \(i)")
            await remote.seed("f\(i)", "NAS \(i)")
        }
        let asked = Recorder<Int>()
        await runner(h, remote) { asked.append($0.destructive); return false }.sync(paths: nil)
        #expect(asked.all == [3])
        #expect(await remote.calls.isEmpty)
        #expect(await remote.content("f0") == "NAS 0")
    }

    @Test func mirrorRemovalsSurviveDeclineAndRestart() async throws {
        let remote = FakeRemote()
        let h = try Harness(remote: remote, threshold: 0, firstSyncPolicy: .mirrorMac)
        defer { h.cleanup() }
        try write(h.root, "keep", "same")
        await remote.seed("keep", "same")
        await remote.seed("extra", nil)
        await remote.seed("extra/a", "a")
        await remote.seed("extra/b", "b")
        let asked = Recorder<Int>()
        await runner(h, remote) { asked.append($0.destructive); return false }.sync(paths: nil)
        #expect(asked.all == [3])
        #expect(await remote.calls.isEmpty)
        await runner(h, remote) { asked.append($0.destructive); return true }.sync(paths: nil)
        #expect(asked.all == [3, 3])
        #expect(await remote.calls == ["remove extra"])
        #expect(await remote.content("keep") == "same")
        #expect(try h.db.meta("initial_sync_prepared") == "mirrorMac")
        await remote.seed("added-later", "kept until explicitly adopted")
        await runner(h, remote).sync(paths: nil)
        #expect(await remote.content("added-later") != nil)
    }

    @Test func preservePolicyStillMakesMacWinConflicts() async throws {
        let remote = FakeRemote()
        let h = try Harness(remote: remote)
        defer { h.cleanup() }
        try write(h.root, "same-path", "Mac wins")
        await remote.seed("same-path", "old NAS")
        await remote.seed("NAS-only", "preserved")
        await runner(h, remote).sync(paths: nil)
        #expect(await remote.content("same-path") == "Mac wins")
        #expect(await remote.content("NAS-only") == "preserved")
        #expect(!FileManager.default.fileExists(atPath: h.root.appending(path: "NAS-only").path))
    }

    @Test func replacingNASDirectoryCountsItsChildren() async throws {
        let remote = FakeRemote()
        let h = try Harness(remote: remote, threshold: 1, firstSyncPolicy: .mirrorMac)
        defer { h.cleanup() }
        try write(h.root, "x", "Mac file")
        await remote.seed("x", nil)
        await remote.seed("x/a", "a")
        await remote.seed("x/b", "b")
        let asked = Recorder<Int>()
        await runner(h, remote) { asked.append($0.destructive); return false }.sync(paths: nil)
        #expect(asked.all == [3])
        #expect(await remote.calls.isEmpty)
        await runner(h, remote).sync(paths: nil)
        #expect(await remote.content("x") == "Mac file")
        #expect(await remote.nodes["x/a"] == nil)
    }

    @Test func journalFailurePreventsNASDeletion() async throws {
        let remote = FakeRemote()
        let h = try Harness(remote: remote)
        defer { h.cleanup() }
        try write(h.root, "keep", "recoverable")
        await runner(h, remote).sync(paths: nil)
        try FileManager.default.removeItem(at: h.journal)
        try FileManager.default.createDirectory(at: h.journal, withIntermediateDirectories: true)
        try FileManager.default.removeItem(at: h.root.appending(path: "keep"))
        await remote.clearCalls()
        await runner(h, remote).sync(paths: nil)
        #expect(await remote.calls.isEmpty)
        #expect(await remote.content("keep") == "recoverable")
        #expect(try h.db.item("keep")?.state == .issue)
        #expect(try h.db.item("keep")?.issueMsg?.contains("Journal") == true)
    }

    @Test func generatedFoldersAreExcludedButGitCanBeBackedUp() throws {
        var j = job(URL(filePath: "/tmp/test"))
        j.backupGit = true
        let x = Exclusions(job: j)
        for p in ["app/.build/a", ".SynologyWorkingDirectory/a", ".SynologyWorkingDirectory 2/a", "app/DerivedData/a"] {
            #expect(x.isExcluded(p, isDir: false))
        }
        #expect(!x.isExcluded("app/.git/HEAD", isDir: false))
        let old = try JSONDecoder().decode(JobConfig.self, from: Data(#"{"id":"j","localRoot":"/tmp/x","viewId":4,"remoteRoot":"/test/x"}"#.utf8))
        #expect(old.firstSyncPolicy == .keepNASOnly && old.enabled && !old.backupGit)
        j.enabled = false
        j.firstSyncPolicy = .mirrorMac
        #expect(try JSONDecoder().decode(JobConfig.self, from: JSONEncoder().encode(j)) == j)
    }
}
