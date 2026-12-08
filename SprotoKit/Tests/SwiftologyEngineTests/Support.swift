import Foundation
import Synchronization
import SprotoKit
@testable import SwiftologyEngine

func tempDir() throws -> URL {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("relais-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

/// Writes `content` at `rel` under `root`, creating parent dirs.
@discardableResult
func write(_ root: URL, _ rel: String, _ content: String) throws -> URL {
    let url = root.appendingPathComponent(rel)
    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data(content.utf8).write(to: url)
    return url
}

func job(_ root: URL, threshold: Int = 500, downloadICloud: Bool = true,
         firstSyncPolicy: JobConfig.FirstSyncPolicy = .keepNASOnly) -> JobConfig {
    JobConfig(id: "t", localRoot: root, viewId: 4, remoteRoot: "/test/relais-job", downloadICloudFiles: downloadICloud,
              deletionThreshold: threshold, firstSyncPolicy: firstSyncPolicy)
}

/// A job dir with its DB, journal and an executor over `remote`.
struct Harness {
    let root: URL, state: URL, db: StateDB, job: JobConfig, executor: Executor
    var journal: URL { state.appendingPathComponent("journal.jsonl") }

    init(remote: FakeRemote, threshold: Int = 500, downloadICloud: Bool = true,
         firstSyncPolicy: JobConfig.FirstSyncPolicy = .keepNASOnly) throws {
        root = try tempDir()
        state = try tempDir()
        db = try StateDB(url: state.appendingPathComponent("state.sqlite"))
        job = SwiftologyEngineTests.job(root, threshold: threshold, downloadICloud: downloadICloud, firstSyncPolicy: firstSyncPolicy)
        executor = Executor(job: job, db: db, remote: remote, journal: state.appendingPathComponent("journal.jsonl"),
                            backoff: .milliseconds(10))
    }

    func scanPlan() throws -> Plan {
        let scanner = Scanner(root: root, exclusions: Exclusions(job: job))
        return plan(local: try scanner.scan(), base: try db.all(), threshold: job.deletionThreshold) {
            try? md4(fileURL: root.appendingPathComponent($0))
        }
    }

    func journalLines() -> [[String: String]] {
        guard let text = try? String(contentsOf: journal, encoding: .utf8) else { return [] }
        return text.split(separator: "\n").compactMap {
            // Numbers (syncId, size) as text, so every field compares as a string.
            (try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any])?.mapValues { "\($0)" }
        }
    }

    func cleanup() {
        try? FileManager.default.removeItem(at: root)
        try? FileManager.default.removeItem(at: state)
    }
}

/// In-memory NAS. Behaves like the server where the engine depends on it: 0x6003 on a stale sync_id, recursive
/// remove, rename keeps file_id, upload needs the parent dir. `fail` queues errors for the next calls on a path.
actor FakeRemote: RemoteStore {
    var nodes: [String: RemoteNode] = [:]
    var contents: [String: Data] = [:]
    /// "op path [syncId]" for every write call, including failed ones.
    var calls: [String] = []
    var failures: [String: [SprotoError]] = [:]
    var reconnectFailures = 0
    var reconnectError = SprotoError.connectionClosed
    var reconnects = 0
    private var beforeList: (@Sendable () async -> Void)?
    private var next: UInt64 = 100

    func fail(_ path: String, _ errors: SprotoError...) { failures[path, default: []] += errors }
    func setReconnectFailures(_ n: Int, error: SprotoError = .connectionClosed) {
        reconnectFailures = n
        reconnectError = error
    }
    func setBeforeList(_ callback: (@Sendable () async -> Void)?) { beforeList = callback }

    func seed(_ path: String, _ content: String?, mtime: UInt64? = nil) {
        next += 1
        let data = content.map { Data($0.utf8) }
        nodes[path] = RemoteNode(path: path, isDir: data == nil, fileId: "f\(next)", syncId: next, maxId: next,
                                 size: Int64(data?.count ?? 0), md4: data.map(md4) ?? "", mtime: mtime)
        contents[path] = data
    }

    private func check(_ call: String, _ path: String) throws {
        calls.append(call)
        if let e = failures[path]?.first {
            failures[path]?.removeFirst()
            throw e
        }
        let parent = parentPath(path)
        if !parent.isEmpty && nodes[parent]?.isDir != true {
            throw SprotoError.server(code: 0x1404, reason: "parent missing: \(parent)")
        }
    }

    func mkdir(_ path: String) async throws -> RemoteNode {
        try check("mkdir \(path)", path)
        next += 1
        let n = RemoteNode(path: path, isDir: true, fileId: "f\(next)", syncId: next, maxId: next)
        nodes[path] = n
        return n
    }

    func upload(_ path: String, file: URL, syncId: UInt64, mtime: UInt64) async throws -> RemoteNode {
        try check("upload \(path) \(syncId)", path)
        if (nodes[path]?.syncId ?? 0) != syncId { throw SprotoError.server(code: 0x6003, reason: "stale sync_id") }
        let data = try Data(contentsOf: file)
        next += 1
        let n = RemoteNode(path: path, isDir: false, fileId: nodes[path]?.fileId ?? "f\(next)", syncId: next, maxId: next,
                           size: Int64(data.count), md4: md4(data), mtime: mtime)
        nodes[path] = n
        contents[path] = data
        return n
    }

    func rename(_ path: String, syncId: UInt64, maxId: UInt64, isDir: Bool, to: String) async throws -> RemoteNode {
        try check("rename \(path) \(to)", to)
        guard let n = nodes[path], n.syncId == syncId else { throw SprotoError.server(code: 0x6003, reason: "stale") }
        for (p, var child) in nodes where p == path || isUnder(p, path) {
            let dst = to + p.dropFirst(path.count)
            nodes[p] = nil
            child.path = dst
            nodes[dst] = child
            contents[dst] = contents.removeValue(forKey: p)
        }
        next += 1
        nodes[to]?.syncId = next
        return nodes[to]!
    }

    func remove(_ path: String, syncId: UInt64, maxId: UInt64, isDir: Bool) async throws {
        try check("remove \(path)", path)
        for p in nodes.keys where p == path || isUnder(p, path) {
            nodes[p] = nil
            contents[p] = nil
        }
    }

    func node(_ path: String) async throws -> RemoteNode? {
        if path.isEmpty, let e = failures[path]?.first {
            failures[path]?.removeFirst()
            throw e
        }
        return path.isEmpty ? RemoteNode(path: "", isDir: true, fileId: "root", syncId: 1) : nodes[path]
    }

    func listRecursive(_ path: String) async throws -> [RemoteNode] {
        await beforeList?()
        return nodes.values.filter { isUnder($0.path, path) }.sorted { $0.path < $1.path }
    }

    func reconnect() async throws {
        reconnects += 1
        if reconnectFailures > 0 {
            reconnectFailures -= 1
            throw reconnectError
        }
    }

    func content(_ path: String) -> String? { contents[path].map { String(decoding: $0, as: UTF8.self) } }
    func clearCalls() { calls = [] }
}

/// Polls `condition` every 50 ms for up to `seconds`.
func eventually(_ seconds: Double, _ condition: () async throws -> Bool) async rethrows -> Bool {
    let deadline = ContinuousClock.now + .seconds(seconds)
    while ContinuousClock.now < deadline {
        if try await condition() { return true }
        try? await Task.sleep(for: .milliseconds(50))
    }
    return try await condition()
}

/// Collects values from @Sendable callbacks.
final class Recorder<T: Sendable>: Sendable {
    private let values = Mutex<[T]>([])
    func append(_ v: T) { values.withLock { $0.append(v) } }
    var all: [T] { values.withLock { $0 } }
}
