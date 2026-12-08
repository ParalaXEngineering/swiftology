import Foundation
import SprotoKit
import os

/// A NAS node, `path` relative to the job's remote root.
public struct RemoteNode: Sendable, Equatable {
    public var path: String
    public var isDir: Bool
    public var fileId: String
    public var syncId: UInt64
    public var maxId: UInt64
    public var size: Int64
    public var md4: String
    /// Seconds, when the server sent it.
    public var mtime: UInt64?

    public init(path: String, isDir: Bool, fileId: String, syncId: UInt64, maxId: UInt64 = 0, size: Int64 = 0,
                md4: String = "", mtime: UInt64? = nil) {
        self.path = path
        self.isDir = isDir
        self.fileId = fileId
        self.syncId = syncId
        self.maxId = maxId
        self.size = size
        self.md4 = md4
        self.mtime = mtime
    }
}

/// The NAS as the engine sees it, so the engine runs against a fake in tests. Paths are relative to the job root.
/// Upload takes no size or hash: Drive.upload stats and hashes the file it sends.
public protocol RemoteStore: Sendable {
    func mkdir(_ path: String) async throws -> RemoteNode
    /// mtime in seconds. Throws `SprotoError.server(0x6003)` when `syncId` is not the current NAS version.
    func upload(_ path: String, file: URL, syncId: UInt64, mtime: UInt64) async throws -> RemoteNode
    func rename(_ path: String, syncId: UInt64, maxId: UInt64, isDir: Bool, to: String) async throws -> RemoteNode
    /// Recursive for a dir.
    func remove(_ path: String, syncId: UInt64, maxId: UInt64, isDir: Bool) async throws
    /// nil when the path does not exist; "" is the job root.
    func node(_ path: String) async throws -> RemoteNode?
    /// Everything below `path`, recursively.
    func listRecursive(_ path: String) async throws -> [RemoteNode]
    func listRecursive(_ path: String, progress: @Sendable (Int, String) async -> Void) async throws -> [RemoteNode]
    /// Drop the connection and open a new one.
    func reconnect() async throws
}

public extension RemoteStore {
    func listRecursive(_ path: String, progress: @Sendable (Int, String) async -> Void) async throws -> [RemoteNode] {
        let nodes = try await listRecursive(path)
        await progress(1 + nodes.filter(\.isDir).count, path)
        return nodes
    }
}

/// RemoteStore over SprotoKit's Drive: one session, opened on first use. Writes outside the job's remote root are
/// refused before they are sent.
public actor DriveRemote: RemoteStore {
    public private(set) var session: SessionConfig
    public nonisolated let viewId: UInt64
    public nonisolated let remoteRoot: String
    /// What paths below the root start with, before their "/": "" for a whole view ("/").
    private nonisolated var base: String { remoteRoot == "/" ? "" : remoteRoot }
    private var drive: Drive?
    private static let log = Logger(subsystem: subsystem, category: "remote")

    public init(session: SessionConfig, viewId: UInt64, remoteRoot: String) {
        self.session = session
        self.viewId = viewId
        var root = remoteRoot.precomposedStringWithCanonicalMapping
        while root.count > 1 && root.hasSuffix("/") { root.removeLast() }
        self.remoteRoot = root
    }

    /// "a/b.txt" -> "<remoteRoot>/a/b.txt", NFC; "" -> remoteRoot.
    public nonisolated func remotePath(_ relPath: String) -> String {
        let rel = normalizedPath(relPath)
        return rel.isEmpty ? remoteRoot : base + "/" + rel
    }

    /// The inverse of remotePath; nil outside the root.
    public nonisolated func relPath(_ remotePath: String) -> String? {
        let p = remotePath.precomposedStringWithCanonicalMapping
        if p == remoteRoot { return "" }
        guard p.hasPrefix(base + "/") else { return nil }
        return normalizedPath(String(p.dropFirst(base.count + 1)))
    }

    private func connected() async throws -> Drive {
        if let drive { return drive }
        let (root, base) = (remoteRoot, base)
        let d = try await Drive(cfg: session, viewId: viewId) { _, path in
            guard path == root || path.hasPrefix(base + "/"), !path.split(separator: "/").contains("..") else {
                throw EngineError("refusing to write outside \(root): \(path)")
            }
        }
        drive = d
        return d
    }

    /// After a new login (JobStatus.State.needsLogin): the next call connects with it. Then JobRunner.resume().
    public func setSession(_ session: SessionConfig) {
        self.session = session
        drive = nil
    }

    public func reconnect() async throws {
        drive = nil
        _ = try await connected()
        Self.log.notice("reconnected to \(self.session.host, privacy: .public)")
    }

    /// From an upload/mkdir/rename reply: lenient, a missing sync_id becomes 0 (the next upload then hits 0x6003,
    /// which the executor resolves).
    private func reply(_ v: PValue, _ path: String, isDir: Bool) -> RemoteNode {
        let n = Node(v)
        return RemoteNode(path: path, isDir: isDir, fileId: n.fileId, syncId: v["sync_id"]?.int ?? 0,
                          maxId: v["max_id"]?.int ?? 0, size: Int64(n.fileSize),
                          md4: v["hash"]?.string ?? n.fileHash, mtime: n.mtime)
    }

    /// From a listing: strict, sync_id and max_id are sent back in rename/remove.
    private func listed(_ n: Node) throws -> RemoteNode? {
        guard let rel = relPath(n.path) else { return nil }
        return RemoteNode(path: rel, isDir: n.isDir, fileId: n.fileId, syncId: try n.syncId, maxId: try n.maxId,
                          size: Int64(n.fileSize), md4: n.fileHash, mtime: n.mtime)
    }

    public func mkdir(_ path: String) async throws -> RemoteNode {
        reply(try await connected().mkdir(remotePath(path)), normalizedPath(path), isDir: true)
    }

    /// ponytail: Drive.upload hashes the file again (a changed file is read twice: planner, then upload); pass
    /// the planner's hash through once Drive.upload accepts one, if MD4 time shows up on the first backup.
    public func upload(_ path: String, file: URL, syncId: UInt64, mtime: UInt64) async throws -> RemoteNode {
        reply(try await connected().upload(remotePath(path), .fileRef(file), syncId: syncId, mtime: mtime),
              normalizedPath(path), isDir: false)
    }

    public func rename(_ path: String, syncId: UInt64, maxId: UInt64, isDir: Bool, to: String) async throws -> RemoteNode {
        try refuseRoot(path)
        let node = Node(["path": .string(remotePath(path)), "sync_id": .int(syncId), "max_id": .int(maxId),
                         "file_type": isDir ? "dir" : "file"])
        return reply(try await connected().rename(node, to: remotePath(to)), normalizedPath(to), isDir: isDir)
    }

    /// The job folder itself is never removed or moved, whatever a plan says.
    private func refuseRoot(_ path: String) throws {
        if normalizedPath(path).isEmpty { throw EngineError("refusing to remove or move the job root \(remoteRoot)") }
    }

    public func remove(_ path: String, syncId: UInt64, maxId: UInt64, isDir: Bool) async throws {
        try refuseRoot(path)
        _ = try await connected().remove(Node(["path": .string(remotePath(path)), "sync_id": .int(syncId),
                                               "max_id": .int(maxId), "file_type": isDir ? "dir" : "file"]))
    }

    public func node(_ path: String) async throws -> RemoteNode? {
        // A view root is in no listing; it always exists.
        if base.isEmpty && normalizedPath(path).isEmpty { return RemoteNode(path: "", isDir: true, fileId: "", syncId: 0) }
        guard let n = try await connected().node(remotePath(path)) else { return nil }
        return try listed(n)
    }

    /// All pages of every directory, including directories with more than 1000 entries.
    public func listRecursive(_ path: String) async throws -> [RemoteNode] {
        return try await listRecursive(path) { _, _ in }
    }

    public func listRecursive(_ path: String, progress: @Sendable (Int, String) async -> Void) async throws -> [RemoteNode] {
        let d = try await connected()
        var count = 0, throttle = ProgressThrottle()
        var out: [RemoteNode] = [], dirs = [remotePath(path)]
        while let dir = dirs.popLast() {
            try Task.checkCancellation()
            for n in try await d.list(path: dir) {
                guard let r = try listed(n), !r.path.isEmpty else { continue }  // never the root itself
                out.append(r)
                if r.isDir { dirs.append(n.path) }
            }
            count += 1
            if throttle.ready() { await progress(count, relPath(dir) ?? path) }
        }
        await progress(count, path)
        return out
    }
}
