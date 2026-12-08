import Foundation
import SprotoKit
import SwiftologyEngine
import Testing
@testable import Swiftology

/// The screenshot demo: the real engine backs the made-up folder up offline, and the restore window gets versions.
@Test func demoBacksUpOfflineAndServesVersions() async throws {
    let dir = tempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let model = Demo.model(root: dir)
    #expect(model.error == nil)
    #expect(model.jobs.map(\.id) == ["documents"])
    // Folders carry their newest file's date, not the build time.
    let notes = try FileManager.default.attributesOfItem(atPath: dir.appending(path: "Documents/Notes").path)
    #expect((notes[.modificationDate] as? Date ?? .now) < Date.now.addingTimeInterval(-3600))
    for _ in 0..<400 where (model.syncedFiles ?? 0) == 0 || model.status?.state != .idle {
        try await Task.sleep(for: .milliseconds(50))
    }
    #expect(model.status?.state == .idle)
    #expect((model.syncedFiles ?? 0) >= 15)

    let remote = model.restoreRemote(Demo.session, model.jobs[0])
    let path = "/Documents/Notes/Meeting notes.md"
    let versions = versionRows(try await remote.listVersions(path))
    #expect(versions.count == 4 && versions[0].isCurrent)
    let node = try #require(try await remote.node(path))
    let dest = dir.appending(path: "old.md")
    try await remote.download(node.fileId, try node.maxId, versions[2].syncId, dest)
    let old = try String(contentsOf: dest, encoding: .utf8)
    #expect(old.contains("7 November") && Int64(old.utf8.count) == versions[2].size)
}
