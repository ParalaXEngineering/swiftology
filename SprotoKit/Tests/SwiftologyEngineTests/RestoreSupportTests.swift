import Foundation
import SprotoKit
import Testing
@testable import SwiftologyEngine

@Suite struct RestoreSupportTests {
    @Test func journalCarriesNodeFields() async throws {
        let remote = FakeRemote()
        let h = try Harness(remote: remote)
        defer { h.cleanup() }
        try write(h.root, "d/b.txt", "bb")
        #expect(await h.executor.run(try h.scanPlan(), confirm: yes) == .done)
        let d = try #require(await remote.nodes["d"]), b = try #require(await remote.nodes["d/b.txt"])
        let lines = h.journalLines()
        #expect(lines[0]["action"] == "mkdir" && lines[0]["fileId"] == d.fileId && lines[0]["syncId"] == "\(d.syncId)"
                && lines[0]["kind"] == "dir" && lines[0]["size"] == nil)
        #expect(lines[1]["action"] == "upload" && lines[1]["fileId"] == b.fileId && lines[1]["syncId"] == "\(b.syncId)"
                && lines[1]["kind"] == "file" && lines[1]["size"] == "2")

        try FileManager.default.moveItem(at: h.root.appendingPathComponent("d"), to: h.root.appendingPathComponent("e"))
        #expect(await h.executor.run(try h.scanPlan(), confirm: yes) == .done)
        let moved = try #require(h.journalLines().last)
        #expect(moved["action"] == "rename" && moved["to"] == "e" && moved["fileId"] == d.fileId && moved["kind"] == "dir")
    }

    @Test func dirRemoveJournalsEveryRowBelowIt() async throws {
        let remote = FakeRemote()
        let h = try Harness(remote: remote)
        defer { h.cleanup() }
        try write(h.root, "d/x.txt", "x")
        try write(h.root, "d/e/y.txt", "yyy")
        try write(h.root, "keep.txt", "k")
        #expect(await h.executor.run(try h.scanPlan(), confirm: yes) == .done)
        let before = try h.db.items(under: "d")
        try FileManager.default.removeItem(at: h.root.appendingPathComponent("d"))
        #expect(await h.executor.run(try h.scanPlan(), confirm: yes) == .done)

        let removes = h.journalLines().filter { $0["action"] == "remove" }
        #expect(removes.map { $0["path"]! + " " + $0["result"]! } == ["d prepared", "d/e prepared", "d/e/y.txt prepared",
                                                                       "d/x.txt prepared", "d ok"])
        for line in removes {
            let row = try #require(before.first { $0.path == line["path"] })
            #expect(line["fileId"] == row.fileId && line["syncId"] == row.syncId.map { "\($0)" } && line["kind"] == row.kind.rawValue)
        }
        #expect(removes.first { $0["path"] == "d/x.txt" }?["size"] == "1")

        let deleted = deletedItems(journal: h.journal)
        #expect(deleted.map(\.path) == ["d", "d/e", "d/e/y.txt", "d/x.txt"])
        #expect(deleted.map(\.fileId) == ["d", "d/e", "d/e/y.txt", "d/x.txt"].map { p in before.first { $0.path == p }!.fileId! })
        #expect(deleted.first { $0.path == "d/e/y.txt" }?.size == 3)
        #expect(deleted.first?.kind == .dir)
    }

    @Test func deletedItemsReplayTheJournal() throws {
        let lines = [
            #"{"ts":"2026-10-01T10:00:00Z","action":"remove","path":"a.txt","result":"ok","fileId":"1","syncId":11,"kind":"file","size":5}"#,
            #"{"ts":"2026-10-01T10:00:00Z","action":"remove","path":"old.txt","result":"ok"}"#,  // before ids: left out
            #"{"ts":"2026-10-01T10:01:00Z","action":"remove","path":"back.txt","result":"skipped: back locally","fileId":"2","syncId":12}"#,
            #"{"ts":"2026-10-02T10:00:00Z","action":"remove","path":"b.txt","result":"ok","fileId":"3","syncId":13,"kind":"file"}"#,
            #"{"ts":"2026-10-02T11:00:00Z","action":"upload","path":"b.txt","result":"ok","fileId":"9","syncId":20}"#,
            #"{"ts":"2026-10-03T10:00:00Z","action":"remove","path":"D/x.txt","result":"ok","fileId":"4","syncId":14,"kind":"file"}"#,
            #"{"ts":"2026-10-03T10:00:00Z","action":"remove","path":"c.txt","result":"ok","fileId":"5","syncId":15,"kind":"file"}"#,
            #"{"ts":"2026-10-04T10:00:00Z","action":"rename","path":"D","to":"E","result":"ok","fileId":"6","syncId":21,"kind":"dir"}"#,
            #"{"ts":"2026-10-04T10:00:00Z","action":"rename","path":"z.txt","to":"c.txt","result":"ok","fileId":"7","syncId":22}"#,
            // A moved removal moves again with its new folder; a folder that never held one moves nothing.
            #"{"ts":"2026-10-04T11:00:00Z","action":"rename","path":"E","to":"G","result":"ok","fileId":"6","syncId":24,"kind":"dir"}"#,
            #"{"ts":"2026-10-04T11:00:00Z","action":"rename","path":"H","to":"a.txt.d","result":"ok","fileId":"11","syncId":25,"kind":"dir"}"#,
            #"{"ts":"2026-10-05T10:00:00Z","action":"remove","path":"F","result":"already gone","fileId":"8","syncId":16,"kind":"dir"}"#,
            #"{"ts":"2026-10-05T10:00:00Z","action":"mkdir","path":"F","result":"ok","fileId":"10","syncId":23,"kind":"dir"}"#,
            "garbage",
        ]
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let journal = dir.appendingPathComponent("journal.jsonl")
        try (lines.joined(separator: "\n") + "\n").write(to: journal, atomically: true, encoding: .utf8)
        let items = deletedItems(journal: journal)
        #expect(items.map(\.path) == ["G/x.txt", "a.txt"])
        let a = try #require(items.last)
        #expect(a == DeletedItem(path: "a.txt", fileId: "1", syncId: 11, kind: .file, size: 5,
                                 removedAt: try Date("2026-10-01T10:00:00Z", strategy: .iso8601)))
        #expect(items.first?.fileId == "4" && items.first?.syncId == 14)
        #expect(deletedItems(journal: dir.appendingPathComponent("missing.jsonl")).isEmpty)
    }
}
