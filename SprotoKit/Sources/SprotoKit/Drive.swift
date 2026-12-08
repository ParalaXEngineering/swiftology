import Foundation
import NIOCore
import NIOSSL

/// A logged-in session. JSON-compatible with the spike's Keychain item.
public struct SessionConfig: Codable, Sendable, Equatable {
    public var host: String
    public var user: String
    public var session: String?  // nil only during login
    public var serverId: String
    public var certSha256: String
    public var deviceUuid: String
    public var restoreId: String

    enum CodingKeys: String, CodingKey {
        case host, user, session
        case serverId = "server_id", certSha256 = "cert_sha256", deviceUuid = "device_uuid", restoreId = "restore_id"
    }

    public init(host: String, user: String, session: String?, serverId: String, certSha256: String,
                deviceUuid: String, restoreId: String) {
        self.host = host
        self.user = user
        self.session = session
        self.serverId = serverId
        self.certSha256 = certSha256
        self.deviceUuid = deviceUuid
        self.restoreId = restoreId
    }
}

/// Request body: @proto header, action, the client agent (with a config) and the session, then `fields`.
public func envelope(_ action: String, _ cfg: SessionConfig? = nil, _ fields: PValue = [:]) -> PValue {
    var msg: PValue = [
        "@proto": ["type": "header", "date": .int(now()), "version": ["major": 7, "minor": 0], "body-continue": false],
        "_action": .string(action),
    ]
    if let cfg {
        msg["_agent"] = ["platform": "mac", "type": "drive", "device_uuid": .string(cfg.deviceUuid),
                         "restore_id": .string(cfg.restoreId), "version": clientVersion]
        if let session = cfg.session { msg["session"] = .string(session) }
    }
    if case .dict(let extra) = fields {
        for f in extra { msg[f.key] = f.value }
    }
    return msg
}

/// A server node dict. Only the fields we use are modelled; `raw` keeps the rest.
public struct Node: Sendable, Equatable {
    public var raw: PValue
    public init(_ raw: PValue) { self.raw = raw }

    public var name: String { raw["name"]?.string ?? "" }
    public var path: String { raw["path"]?.string ?? "" }
    /// As Python's str(): ints in decimal.
    public var fileId: String {
        switch raw["file_id"] {
        case .int(let v)?: String(v)
        case .string(let s)?: s
        default: ""
        }
    }
    /// Throw when missing, like sproto.py's node["sync_id"], so nothing is sent with a made-up 0.
    public var syncId: UInt64 { get throws { try required("sync_id") } }
    public var maxId: UInt64 { get throws { try required("max_id") } }
    public var fileType: String { raw["file_type"]?.string ?? "" }
    public var isDir: Bool { fileType == "dir" }
    public var fileSize: UInt64 { raw["file_size"]?.int ?? 0 }
    public var fileHash: String { raw["file_hash"]?.string ?? "" }
    /// Seconds; the server sends `{mtime: N}` (section 9 of the architecture), a bare int is accepted too.
    public var mtime: UInt64? { raw["mtime"]?.int ?? raw["mtime"]?["mtime"]?.int }

    private func required(_ key: String) throws -> UInt64 {
        guard let v = raw[key]?.int else { throw SprotoError.protocolError("node has no \(key)") }
        return v
    }
}

/// TCP 6690 -> encrypt_channel -> TLS (pinned) -> connect.
public func openSession(_ cfg: SessionConfig, port: Int = drivePort) async throws -> Channel {
    let ch = try await Channel(host: cfg.host, port: port)
    _ = try await ch.startTLS(expectedFingerprint: cfg.certSha256)
    let res = try await ch.call(SCMD.requestConnect, envelope("connect", cfg, [
        "restore_id": .string(cfg.restoreId), "client_version": .string(clientVersionString), "client_type": "drive",
    ]))
    if res["alive"] == .int(0) { throw SprotoError.refused }
    return ch
}

func now() -> UInt64 { UInt64(Date().timeIntervalSince1970) }

func isConnectionLoss(_ error: Error) -> Bool {
    if case SprotoError.connectionClosed = error { return true }
    if case NIOSSLError.uncleanShutdown = error { return true }
    return error is ChannelError || error is IOError
}

/// Sync-client operations on one view, as verified against Drive Server 4.0.3-17892 (port of sproto.py `Drive`).
public actor Drive {
    public nonisolated let cfg: SessionConfig
    public nonisolated let viewId: UInt64
    public nonisolated let port: Int
    /// Called with (view_id, path) before every write; throw to refuse it.
    private let writeGuard: (@Sendable (UInt64, String) throws -> Void)?
    private var ch: Channel

    public init(cfg: SessionConfig, viewId: UInt64, port: Int = drivePort,
                writeGuard: (@Sendable (UInt64, String) throws -> Void)? = nil) async throws {
        self.cfg = cfg
        self.viewId = viewId
        self.port = port
        self.writeGuard = writeGuard
        ch = try await openSession(cfg, port: port)
    }

    // MARK: login

    /// Two-step login. Without `otp`, an account with 2FA throws `.otpRequired`: call again with the code.
    /// With `fingerprint`, every connection is pinned to it (read it first with `fingerprint(host:)`), so no
    /// credential is sent to a server whose certificate the user has not accepted.
    public static func login(host: String, user: String, password: String, otp: String? = nil,
                             fingerprint: String? = nil) async throws -> SessionConfig
    {
        var ch = try await Channel(host: host)
        let fp = try await ch.startTLS(expectedFingerprint: fingerprint)
        var cfg = SessionConfig(host: host, user: user, session: nil, serverId: "", certSha256: fp,
                                deviceUuid: UUID().uuidString.lowercased(), restoreId: "")
        var req = envelope("auth", cfg, [
            "client": "SynologyDriveClient", "client_type": "drive", "client_version": .string(clientVersionString),
            "dry_run": false, "renew_session": "", "username": .string(user), "password": .string(password), "otp": "",
        ])
        let res: PValue
        do {
            res = try await ch.call(SCMD.auth, req)
        } catch SprotoError.server(let code, _) where code == 0x1008 || code == 0x100d {
            // The gist says 0x100d; DSM 7.4 answers 0x1008 "Requires OTP".
            guard let otp else { throw SprotoError.otpRequired }
            ch = try await Channel(host: host)
            _ = try await ch.startTLS(expectedFingerprint: fp)
            req["otp"] = .string(otp)
            res = try await ch.call(SCMD.auth, req)
        }
        guard let session = res["session"]?.string else { throw SprotoError.protocolError("auth returned no session") }
        cfg.session = session
        cfg.serverId = res["server_id"]?.string ?? ""
        cfg.restoreId = try await queryServerInfo(host: host, fingerprint: fp)["database_restore_id"]?.string ?? ""
        return cfg
    }

    /// SHA-256 of the server certificate, read without sending anything else (trust on first use).
    public static func fingerprint(host: String) async throws -> String {
        let ch = try await Channel(host: host)
        defer { Task { await ch.close() } }
        return try await ch.startTLS()
    }

    /// package_version, dsm, database_restore_id, ...
    public static func queryServerInfo(host: String, fingerprint: String) async throws -> PValue {
        let ch = try await Channel(host: host)
        _ = try await ch.startTLS(expectedFingerprint: fingerprint)
        return try await ch.call(SCMD.serverInfo, envelope("query_server_info", nil, ["get_all": true]))
    }

    // MARK: requests

    /// One request with the retry policy: up to 4 attempts; on 0x8004 (repeated download request, the server
    /// throttles identical downloads) or a lost connection, reopen the session and wait 5 s, 10 s, 15 s.
    public func call(_ action: String, cmd: UInt8 = SCMD.request, sink: URL? = nil, _ fields: PValue = [:])
        async throws -> PValue
    {
        for attempt in 0..<4 {
            do {
                return try await ch.call(cmd, envelope(action, cfg, fields), sink: sink)
            } catch SprotoError.server(let code, _) where code == 0x8004 && attempt < 3 {
            } catch where isConnectionLoss(error) && attempt < 3 {
            }
            ch = try await openSession(cfg, port: port)
            try await Task.sleep(for: .seconds(5 * (attempt + 1)))
        }
        fatalError("unreachable: the last attempt returns or throws")
    }

    /// Team folders (home, view 1, is not one). The limit must be > 0 or the list is empty.
    public func listTeamFolders() async throws -> [PValue] {
        let res = try await ch.call(SCMD.request, envelope("list_team_folder", cfg, [
            "offset": 0, "limit": 1000, "sort_by": "name", "sort_direction": "asc",
        ]))
        return res["view_list"]?.list ?? []
    }

    /// Read every page; lookup and recursive backup listings must never mistake a later page for a missing node.
    public func list(viewId: UInt64? = nil, path: String, dirsOnly: Bool = false) async throws -> [Node] {
        var nodes: [Node] = [], seen = Set<String>()
        while true {
            let res = try await call("list", cmd: SCMD.list, [
                "view_id": .int(viewId ?? self.viewId), "path": .string(path), "list_dir_only": .bool(dirsOnly),
                "merge_local": false,
                "search_criteria": ["limit": 1000, "offset": .int(UInt64(nodes.count)), "sort_by": "name", "sort_direction": "asc"],
            ])
            guard let values = res["node_list"]?.list else { throw SprotoError.protocolError("list has no node_list") }
            let page = values.map(Node.init)
            for node in page {
                guard !node.path.isEmpty, seen.insert(node.path).inserted else {
                    throw SprotoError.protocolError("NAS listing repeated an entry; retry the comparison")
                }
                nodes.append(node)
            }
            if page.count < 1000 { return nodes }
        }
    }

    public func getMaxSyncId() async throws -> UInt64 {
        guard let id = try await call("get_max_sync_id", ["view_id": .int(viewId)])["max_sync_id"]?.int else {
            throw SprotoError.protocolError("get_max_sync_id returned no max_sync_id")
        }
        return id
    }

    /// The node at `path`, found by listing its parent. The server stores names NFC.
    public func node(_ path: String) async throws -> Node? {
        guard let slash = path.lastIndex(of: "/") else { throw SprotoError.protocolError("not an absolute path: \(path)") }
        let parent = String(path[..<slash])
        let name = String(path[path.index(after: slash)...]).precomposedStringWithCanonicalMapping
        // Compare scalars: Swift's == would treat NFC and NFD as equal, the server does not.
        return try await list(path: parent.isEmpty ? "/" : parent).first {
            $0.name.unicodeScalars.elementsEqual(name.unicodeScalars)
        }
    }

    /// `data` is `.bytes` or `.fileRef` (streamed from disk). overwrite_client: a stale sync_id is refused with
    /// 0x6003 instead of silently overwriting (compare_mtime lets a newer mtime win).
    /// Resumable upload is NOT used: it stores a cut upload as the whole, truncated file. Re-send instead.
    public func upload(_ path: String, _ data: PValue, syncId: UInt64 = 0, mtime: UInt64? = nil,
                       policy: String = "overwrite_client") async throws -> PValue {
        try writeGuard?(viewId, path)
        let size: UInt64, digest: String
        var data = data
        var snapshot: URL?
        defer { if let snapshot { try? FileManager.default.removeItem(at: snapshot.deletingLastPathComponent()) } }
        switch data {
        case .bytes(let d):
            (size, digest) = (UInt64(d.count), md4(d))
        case .fileRef(let url):
            // Size, hash and bytes from one version: a file saved again while it is sent (write and rename) would
            // otherwise send new bytes under the old size and hash.
            snapshot = cloneForUpload(url)
            let src = snapshot ?? url
            data = .fileRef(src)
            let attrs = try FileManager.default.attributesOfItem(atPath: src.path)
            (size, digest) = ((attrs[.size] as? NSNumber)?.uint64Value ?? 0, try md4(fileURL: src))
        default:
            throw SprotoError.protocolError("upload data must be bytes or a file")
        }
        return try await call("upload", [
            "view_id": .int(viewId), "path": .string(path), "sync_id": .int(syncId), "conflict_policy": .string(policy),
            "is_dir": false, "file_type": "file", "mtime": ["mtime": .int(mtime.flatMap { $0 == 0 ? nil : $0 } ?? now())],
            "file": ["size": .int(size), "hash": .string(digest), "data": data, "refer": false, "is_delta": false,
                     "base_size": 0, "real_size": .int(size)],
        ])
    }

    public func mkdir(_ path: String) async throws -> PValue {
        try writeGuard?(viewId, path)
        return try await call("upload", [
            "view_id": .int(viewId), "path": .string(path), "is_dir": true, "file_type": "dir",
            "conflict_policy": "overwrite_client", "mtime": ["mtime": .int(now())],
        ])
    }

    /// Also moves across folders. file_id is kept.
    public func rename(_ node: Node, to dstPath: String) async throws -> PValue {
        try writeGuard?(viewId, node.path)
        try writeGuard?(viewId, dstPath)
        return try await call("rename", [
            "view_id": .int(viewId), "src_path": .string(node.path), "dst_path": .string(dstPath),
            "sync_id": .int(try node.syncId), "max_id": .int(try node.maxId), "is_dir": .bool(node.isDir),
        ])
    }

    /// Recursive for folders; emits a single "remove" event for the folder only.
    public func remove(_ node: Node) async throws -> PValue {
        try writeGuard?(viewId, node.path)
        return try await call("remove", [
            "view_id": .int(viewId), "path": .string(node.path), "sync_id": .int(try node.syncId),
            "max_id": .int(try node.maxId), "is_dir": .bool(node.isDir),
        ])
    }

    /// Without `dest`: returns `.bytes`. With `dest`: streams to a temp file next to it, checks the MD4 against
    /// the server hash, atomically renames it onto `dest` and returns `.fileRef(dest)`. nil when the server sent
    /// no data. sync_id 0 means "I hold nothing" (omitted, the server answers refer=1 without data);
    /// file.offset is ignored, the whole file always comes back.
    public func download(fileId: String, maxId: UInt64, targetSyncId: UInt64? = nil, dest: URL? = nil)
        async throws -> PValue?
    {
        var fields: PValue = [
            "path": .string("id:" + fileId), "file": ["offset": 0], "sync_id": 0, "max_id": .int(maxId),
            "c2_offload": false, "force_current_version": false,
        ]
        if let targetSyncId, targetSyncId != 0 { fields["target_sync_id"] = .int(targetSyncId) }
        let res = try await call("download", sink: dest?.standardizedFileURL.deletingLastPathComponent(), fields)
        let f = res["file"] ?? [:]
        guard let data = f["data"], data != .null else { return nil }
        guard let dest, case .fileRef(let tmp) = data else { return data }
        guard (try? md4(fileURL: tmp)) == f["hash"]?.string else {
            try? FileManager.default.removeItem(at: tmp)
            throw SprotoError.hashMismatch
        }
        guard Foundation.rename(tmp.path, dest.path) == 0 else {
            let err = POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            try? FileManager.default.removeItem(at: tmp)
            throw err
        }
        return .fileRef(dest)
    }

    /// Newest first.
    public func listVersions(_ path: String) async throws -> [PValue] {
        try await call("list_version", cmd: SCMD.listVersion, ["view_id": .int(viewId), "path": .string(path)])["items"]?
            .list ?? []
    }

    /// Compacted to the latest event per file. type: modify | move | remove.
    public func pullEvent(since: UInt64, path: String) async throws -> (events: [PValue], nextSyncId: UInt64?) {
        let res = try await call("pull_event", [
            "view_id": .int(viewId), "sync_id": .int(since), "path": .string(path), "recursive": true,
            "file": ["offset": 0], "mtime": ["offset": 0], "mac_attribute": ["offset": 0], "exec_bit": ["offset": 0],
        ])
        return (res["event_list"]?.list ?? [], res["next_sync_id"]?.int)
    }

    /// Wakes on any change in the view, not just under `path`. The server needs timeout >= 30.
    public func longPoll(since: UInt64, path: String, digest: String, timeout: UInt64 = 30) async throws -> PValue {
        precondition(timeout >= 30, "long_poll timeout must be >= 30")
        return try await call("long_poll", [
            "timeout": .int(timeout), "profile_digest": .string(digest),
            "subscribe": [["sync_id": .int(since), "path": .string(path), "view_id": .int(viewId), "recursive": true]],
        ])
    }
}

/// An APFS clone of `url` (clonefile(2): O(1), no extra space) in a temporary dir of its volume, outside any watched
/// folder; nil when the volume cannot clone (then the file itself is sent, as before). The caller removes the dir.
/// ponytail: a non-APFS volume keeps the stat/hash/send race; copy the file there if it ever shows up.
func cloneForUpload(_ url: URL) -> URL? {
    guard let dir = try? FileManager.default.url(for: .itemReplacementDirectory, in: .userDomainMask,
                                                 appropriateFor: url, create: true) else { return nil }
    let dst = dir.appendingPathComponent(url.lastPathComponent)
    guard clonefile(url.path, dst.path, 0) == 0 else {
        try? FileManager.default.removeItem(at: dir)
        return nil
    }
    return dst
}
