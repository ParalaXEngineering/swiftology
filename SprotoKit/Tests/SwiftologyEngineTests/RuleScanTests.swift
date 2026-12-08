import Foundation
import Testing
@testable import SwiftologyEngine

@Suite struct RuleScanTests {
    @Test func patternCountsIncludeDescendantsAndMarkState() throws {
        let root = try tempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        try write(root, "a/cache/sub/one", "123")
        try write(root, "b/cache/two", "12")
        try write(root, "normal/file.tmp", "x")
        try ICloudGuard.mark(root.appendingPathComponent("a/cache"))
        var config = job(root)
        config.exclusions = ["cache/", "normal/*.tmp"]
        config.icloudIgnore = ["cache/"]
        var counts: [Int] = []
        let result = try ruleScan(job: config, inICloud: false) { counts.append($0) }
        let cache = try #require(result.nasRules.first { $0.pattern == "cache/" })
        #expect(cache.folders == 2 && cache.files == 2 && cache.bytes == 5)
        #expect(result.nasRules.last?.files == 1 && result.nasRules.last?.bytes == 1)
        let cloud = try #require(result.icloudRules.first)
        #expect(cloud.folders == 2 && cloud.marked == 1 && cloud.unmarked == 1)
        #expect(cloud.files == 2 && cloud.bytes == 5)
        #expect(result.icloudSuggestions.isEmpty && result.unreadable.isEmpty)
        #expect(counts.last == result.examined)
    }

    @Test func suggestionsGroupKnownNamesSkipActiveAndNested() throws {
        let root = try tempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        for path in ["a/build/dist/one", "b/build/two", "ignored/build/three", "DerivedData/four", "History/notes", "personal/History/notes"] {
            try write(root, path, "xx")
        }
        var config = job(root)
        config.exclusions = ["ignored/"]
        config.icloudIgnore = []
        let result = try ruleScan(job: config, inICloud: true)
        let build = try #require(result.nasSuggestions.first { $0.pattern == "build/" })
        // Once selected, the basename rule also matches folders already covered by another exclusion.
        #expect(build.folders == 3 && build.files == 3 && build.bytes == 6)
        #expect(!result.nasSuggestions.contains { $0.pattern == "dist/" || $0.pattern == "DerivedData/" })
        #expect(!result.nasSuggestions.contains { $0.pattern == "History/" })
        #expect(Set(result.icloudSuggestions.map(\.pattern)) == ["a/build/", "b/build/", "ignored/build/", "DerivedData/"])
    }

    @Test func manySmallFilesSuggestOutermostFolder() throws {
        let root = try tempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        for i in 0..<2_000 { try write(root, "generated/sub/\(i)", "x") }
        let result = try ruleScan(job: job(root), inICloud: false)
        #expect(result.nasSuggestions.count == 1)
        #expect(result.nasSuggestions.first?.pattern == "generated/")
        #expect(result.nasSuggestions.first?.files == 2_000 && result.nasSuggestions.first?.bytes == 2_000)
    }

    @Test func largeICloudFoldersAreOutermostAndNotAlreadyListed() throws {
        let root = try tempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let url = try write(root, "large/sub/blob", "")
        let file = try FileHandle(forWritingTo: url)
        try file.truncate(atOffset: 5_000_000_000)
        try file.close()
        var config = job(root)
        config.icloudIgnore = []
        let result = try ruleScan(job: config, inICloud: true)
        #expect(result.icloudSuggestions.map(\.pattern) == ["large/"])
        #expect(result.icloudSuggestions.first?.bytes == 5_000_000_000)
        config.icloudIgnore = ["large/"]
        #expect(try ruleScan(job: config, inICloud: true).icloudSuggestions.isEmpty)
        #expect(try ruleScan(job: config, inICloud: false).icloudSuggestions.isEmpty)
    }

    @Test func suggestionsEscapeBracketsAndBackslashes() throws {
        let root = try tempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let name = #"[2026]\generated"#
        for i in 0..<2_000 { try write(root, "\(name)/\(i)", "x") }
        try write(root, #"project[1]\data/build/file"#, "xx")
        var config = job(root)
        config.icloudIgnore = []
        let result = try ruleScan(job: config, inICloud: true)
        let nas = try #require(result.nasSuggestions.first)
        #expect(nas.pattern == #"\[2026\]\\generated/"#)
        #expect(Exclusions([nas.pattern]).matches(name, isDir: true))
        #expect(!Exclusions([nas.pattern]).matches(#"2\generated"#, isDir: true))
        let cloud = try #require(result.icloudSuggestions.first)
        #expect(cloud.pattern == #"project\[1\]\\data/build/"#)
        #expect(Exclusions([cloud.pattern]).matches(#"project[1]\data/build"#, isDir: true))
        #expect(!Exclusions([cloud.pattern]).matches(#"project1data/build"#, isDir: true))
    }

    @Test func groupedSuggestionMeasuresNonqualifyingAndNestedMatches() throws {
        let root = try tempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        for i in 0..<2_000 { try write(root, "generated/\(i)", "x") }
        let large = try write(root, "project/generated/blob", "")
        let file = try FileHandle(forWritingTo: large)
        try file.truncate(atOffset: 200_000_000)
        try file.close()
        try write(root, "project/generated/sub/generated/one", "xx")
        let result = try ruleScan(job: job(root), inICloud: false)
        let row = try #require(result.nasSuggestions.first { $0.pattern == "generated/" })
        #expect(row.folders == 2 && row.files == 2_002 && row.bytes == 200_002_002)
    }

    @Test func symlinksAreNeverFollowed() throws {
        let root = try tempDir(), outside = try tempDir()
        defer {
            try? FileManager.default.removeItem(at: root)
            try? FileManager.default.removeItem(at: outside)
        }
        try write(outside, "build/secret", "secret")
        try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("link"), withDestinationURL: outside)
        var config = job(root)
        config.exclusions = ["link/"]
        let result = try ruleScan(job: config, inICloud: true)
        #expect(result.examined == 0 && result.nasSuggestions.isEmpty && result.icloudSuggestions.isEmpty)
        #expect(result.nasRules.last?.files == 0 && result.nasRules.last?.folders == 0)
    }

    @Test func cancellationStopsWalkPromptly() async throws {
        let root = try tempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        for i in 0..<100 { try write(root, "build/\(i)", "x") }
        let started = Recorder<Int>()
        let task = Task.detached {
            return try ruleScan(job: job(root), inICloud: false) {
                started.append($0)
                withUnsafeCurrentTask { $0?.cancel() }
            }
        }
        do { _ = try await task.value; Issue.record("Cancelled walk returned a result") }
        catch is CancellationError {}
        #expect(started.all == [1])
    }

    @Test func unreadableRootIsReportedAsPartial() throws {
        let root = try tempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let result = try ruleScan(job: job(root.appendingPathComponent("missing")), inICloud: false)
        #expect(result.unreadable == [""] && result.examined == 0)
    }
}
