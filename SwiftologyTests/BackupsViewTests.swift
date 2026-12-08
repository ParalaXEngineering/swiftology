import Foundation
import SwiftologyEngine
import Testing
@testable import Swiftology

@Test func draftKeepsChangesMadeElsewhereSinceTheEdit() {
    let base = JobConfig(id: "d", localRoot: URL(filePath: "/source"), viewId: 4, remoteRoot: "/test/d", enabled: false)
    var edit = base
    edit.exclusions = ["*.log"]
    var current = base
    current.enabled = true  // Démarrer, while the rules were being edited
    let merged = mergeDraft(base: base, edit: edit, current: current)
    #expect(merged.enabled)
    #expect(merged.exclusions == ["*.log"])
}

@Test func pickedFolderBecomesARelativeEscapedPattern() {
    let root = URL(filePath: "/tmp/source", directoryHint: .isDirectory)
    #expect(icloudFolderRule(root.appending(path: "Docs/Clients"), root: root) == "Docs/Clients/")
    #expect(icloudFolderRule(root.appending(path: "a[1]*"), root: root) == "a\\[1\\]\\*/")
    #expect(icloudFolderRule(root, root: root) == nil)
    #expect(icloudFolderRule(URL(filePath: "/tmp/sourceX/a"), root: root) == nil)
}

@Test func startSavesUnsavedEditsEnabledAndStartsACleanJobAsIs() {
    let saved = JobConfig(id: "s", localRoot: URL(filePath: "/source"), viewId: 4, remoteRoot: "/test/s", enabled: false)
    #expect(startConfig(saved: saved, draft: saved) == nil)
    var draft = saved
    draft.firstSyncPolicy = .mirrorMac
    draft.exclusions = ["*.tmp"]
    let start = startConfig(saved: saved, draft: draft)
    #expect(start?.enabled == true)
    #expect(start?.firstSyncPolicy == .mirrorMac)
    #expect(start?.exclusions == ["*.tmp"])
}

@Test func headerShowsOneLifecycleActionOrDemarrerAtRest() {
    var card = BackupCard()
    card.actions = [.review, .pause]
    #expect(headerAction(card, enabled: true) == .pause)
    card.actions = [.start]
    #expect(headerAction(card, enabled: false) == .start)
    card = BackupCard()
    card.tone = .green
    #expect(headerAction(card, enabled: true) == .start)
    card.tone = .grey  // Démarrage…
    #expect(headerAction(card, enabled: true) == nil)
}
