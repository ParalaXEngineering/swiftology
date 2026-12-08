import Foundation
import Testing
@testable import SwiftologyEngine

@Suite struct ICloudGuardTests {
    @Test func movedInProjectIsSweptRecursively() async throws {
        let root = try tempDir(), staging = try tempDir()
        defer { try? FileManager.default.removeItem(at: root); try? FileManager.default.removeItem(at: staging) }
        try dirs(staging, ["project/repo/.git/objects", "project/app/node_modules/react"])
        let g = ICloudGuard(root: root, patterns: ICloudGuard.presets)
        let watching = Task { await g.watchNewFolders() }
        defer { watching.cancel() }
        try await Task.sleep(for: .milliseconds(300))
        try FileManager.default.moveItem(at: staging.appending(path: "project"), to: root.appending(path: "project"))
        #expect(await eventually(5) { ICloudGuard.isMarked(root.appending(path: "project/repo/.git")) })
        #expect(ICloudGuard.isMarked(root.appending(path: "project/app/node_modules")))
    }

    @Test func strayMarkIsListedThenReleasedAfterASweep() throws {
        let root = try tempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        try dirs(root, ["Swift/app/.git/objects", "Swift/app/src", "Swift/kept", "Keep/inner"])
        _ = try write(root, "Swift/app/src/main.swift", "print(1)")
        _ = try write(root, "Swift/app/.git/HEAD", "ref")
        _ = try write(root, "Swift/README.md", "hello")
        _ = try write(root, "Keep/inner/x", "x")
        // Swift was kept out by a rule since removed; Keep still matches one; Swift/kept was marked by hand.
        try ICloudGuard.mark(root.appending(path: "Swift"))
        try ICloudGuard.mark(root.appending(path: "Keep"))
        try ICloudGuard.mark(root.appending(path: "Swift/kept"))
        let g = ICloudGuard(root: root, patterns: ICloudGuard.presets + ["Keep/"])
        _ = g.sweep()  // marks Swift/app/.git: the sweep enters a marked folder no rule matches
        let found = g.releasable()
        #expect(found.map(\.path) == ["Swift", "Swift/kept"])
        let swift = try #require(found.first)
        #expect(swift.files == 2 && swift.keptOut.sorted() == ["Swift/app/.git", "Swift/kept"] && swift.unmarked.isEmpty)
        #expect(swift.entries.map(\.name) == ["README.md", "app"])  // the marked "kept" stays out
        #expect(throws: EngineError.self) { try g.release(["Keep"]) }  // a rule matches it: not releasable
        #expect(try g.release(["Swift"]).map(\.path) == ["Swift"])
        #expect(!ICloudGuard.isMarked(root.appending(path: "Swift")))
        #expect(ICloudGuard.isMarked(root.appending(path: "Swift/app/.git")) && ICloudGuard.isMarked(root.appending(path: "Keep")))
        #expect(ICloudGuard.isMarked(root.appending(path: "Swift/kept")))
    }

    @Test func unreadableRootIsReported() throws {
        let root = try tempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let notAFolder = try write(root, "file", "x")
        let result = ICloudGuard(root: notAFolder, patterns: ICloudGuard.presets).sweep()
        #expect(result.failed == ["."])
    }

    private func dirs(_ root: URL, _ paths: [String]) throws {
        for p in paths { try FileManager.default.createDirectory(at: root.appending(path: p), withIntermediateDirectories: true) }
    }

    @Test func sweepMarksMatchingFoldersOnlyAndOnce() throws {
        let root = try tempDir()
        try dirs(root, ["app/.git/objects", "app/web/node_modules/react/node_modules", "app/src",
                        "old.nosync/node_modules", "py/.venv_311", "build"])
        try Data("x".utf8).write(to: root.appending(path: "app/node_modules"))  // a file of that name: not a folder
        try FileManager.default.createSymbolicLink(at: root.appending(path: "link"),
                                                   withDestinationURL: root.appending(path: "app/web"))
        let g = ICloudGuard(root: root, patterns: ICloudGuard.presets)
        let first = g.sweep()
        // Not inside a matched folder (iCloud skips all of it), a *.nosync one, a symlink or a plain file.
        #expect(first.matched.sorted() == ["app/.git", "app/web/node_modules", "py/.venv_311"])
        #expect(first.newlyMarked.sorted() == first.matched.sorted() && first.failed.isEmpty)
        #expect(ICloudGuard.isMarked(root.appending(path: "app/.git")))
        #expect(!ICloudGuard.isMarked(root.appending(path: "app/src")))
        #expect(!ICloudGuard.isMarked(root.appending(path: "app/web/node_modules/react/node_modules")))
        let again = g.sweep()
        #expect(again.newlyMarked.isEmpty && again.matched.count == 3)
    }

    @Test func markIfMatchingSkipsWhatAnAncestorCovers() throws {
        let root = try tempDir()
        try dirs(root, ["a/node_modules/x/node_modules", "b/.venv", "c"])
        let g = ICloudGuard(root: root, patterns: ICloudGuard.presets)
        #expect(try g.markIfMatching("a/node_modules"))
        #expect(try !g.markIfMatching("a/node_modules"))  // already marked
        #expect(try !g.markIfMatching("a/node_modules/x/node_modules"))
        #expect(try !g.markIfMatching("c"))
        #expect(try g.markIfMatching("b/.venv"))
        #expect(try !g.markIfMatching("missing/.venv"))
    }

    @Test func newFoldersAreMarkedAsTheyAppear() async throws {
        let root = try tempDir()
        let g = ICloudGuard(root: root, patterns: ICloudGuard.presets)
        let watching = Task { await g.watchNewFolders() }
        defer { watching.cancel() }
        try await Task.sleep(for: .milliseconds(300))
        try dirs(root, ["proj/.venv/lib"])
        let venv = root.appending(path: "proj/.venv")
        for _ in 0..<50 where !ICloudGuard.isMarked(venv) { try await Task.sleep(for: .milliseconds(100)) }
        #expect(ICloudGuard.isMarked(venv))
        #expect(!ICloudGuard.isMarked(root.appending(path: "proj")))
    }

    @Test func configDefaultsAndGitOption() throws {
        let json = #"{"id": "j", "localRoot": "/tmp/x", "viewId": 4, "remoteRoot": "/test/relais-job"}"#
        var j = try JSONDecoder().decode(JobConfig.self, from: Data(json.utf8))
        #expect(j.icloudGuard == nil && j.icloudIgnore == ICloudGuard.presets && !j.backupGit)
        #expect(Exclusions(job: j).isExcluded("p/.git/HEAD", isDir: false))
        j.backupGit = true
        j.icloudGuard = false
        #expect(try JSONDecoder().decode(JobConfig.self, from: JSONEncoder().encode(j)) == j)
        let x = Exclusions(job: j)
        #expect(!x.isExcluded("p/.git/HEAD", isDir: false) && !x.isExcluded("p/.git/objects/ab/cd", isDir: false))
        #expect(x.isExcluded("p/.git/index.lock", isDir: false) && x.isExcluded("p/.git/refs/heads/main.lock", isDir: false))
        #expect(x.isExcluded("p/.git/objects/pack/tmp_pack_x", isDir: false))
        #expect(!x.isExcluded("p/Cargo.lock", isDir: false) && !x.isExcluded("p/tmp_notes.txt", isDir: false))
        #expect(ICloudGuard(job: j) == nil)  // switched off
    }
}
