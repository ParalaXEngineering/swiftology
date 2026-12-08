import Foundation
import SprotoKit
import os

/// Progress reported to the JobRunner while a plan runs.
public enum ExecEvent: Sendable, Equatable {
    case analyzing(JobStatus.Phase)
    case progress(phase: JobStatus.Phase, count: Int, path: String, differences: Int, bytes: Int64)
    case retryScheduled(at: Date, attempts: Int)
    case started(actions: Int, bytes: Int64)
    case processing(action: String, path: String)
    /// One action done; `ok` false when it failed (retry scheduled, issue, or vanished).
    case finished(path: String, bytes: Int64, ok: Bool)
    case offline
    case online
    case confirming
}

/// Section 5.4 error classes.
enum Failure: Equatable {
    case connection
    case temporary(String)
    case permanent(kind: String, String)
    case auth
    /// The local file disappeared: the watcher will report it.
    case vanished
}

func classify(_ error: Error) -> Failure {
    let msg = String(describing: error)
    switch error {
    case SprotoError.server(let code, _):
        switch code {
        case 0x4001...0x4003: return .auth
        case 0x8004: return .temporary(msg)
        // ponytail: the codes for an invalid name, quota and too large are unverified; every other server error
        // is a permanent "server" issue until they are known.
        default: return .permanent(kind: "server", msg)
        }
    // A pinned certificate that changed is never transient (another NAS, or someone in between): ask the user.
    case SprotoError.otpRequired, SprotoError.certificateChanged: return .auth
    case SprotoError.connectionClosed, SprotoError.timeout, SprotoError.refused: return .connection
    case SprotoError.hashMismatch: return .temporary(msg)
    case SprotoError.protocolError: return .permanent(kind: "server", msg)
    case let e as ICloudError: return e == .disabled ? .permanent(kind: "icloud", msg) : .temporary(msg)
    case is EngineError: return .permanent(kind: "refused", msg)
    default: break
    }
    let ns = error as NSError
    var posix = ns.domain == NSPOSIXErrorDomain ? Int32(ns.code) : nil
    if posix == nil, let u = ns.userInfo[NSUnderlyingErrorKey] as? NSError, u.domain == NSPOSIXErrorDomain {
        posix = Int32(u.code)
    }
    if ns.domain == NSCocoaErrorDomain, posix == nil {
        switch CocoaError.Code(rawValue: ns.code) {
        case .fileNoSuchFile, .fileReadNoSuchFile: posix = ENOENT
        case .fileReadNoPermission: posix = EACCES
        default: return .permanent(kind: "read", msg)
        }
    }
    switch posix {
    case ENOENT?: return .vanished
    case EACCES?, EPERM?: return .permanent(kind: "permission", msg)
    case EBUSY?: return .temporary(msg)
    case .some: return .permanent(kind: "read", msg)
    // NIO's socket, TLS and connect errors, and anything unknown: treat as a lost connection. A wrong guess costs
    // a reconnect with backoff, never a failed item.
    case nil: return .connection
    }
}

let maxRetryBackoff = Duration.seconds(600)

/// When an item that failed `attempts` times before is retried: now + `backoff` doubling per attempt, up to 10 min.
func retryTime(_ backoff: Duration, attempts: Int) -> Int64 {
    let wait = min(backoff * (1 << min(attempts, 20)), maxRetryBackoff)
    return Int64(Date().timeIntervalSince1970) + max(wait.components.seconds, 1)
}

enum ICloudError: Error, Equatable, CustomStringConvertible {
    case disabled, timeout
    /// The download failed (retried later, section 5.5).
    case failed(String)
    var description: String {
        switch self {
        case .disabled: "iCloud file not downloaded and downloadICloudFiles is off"
        case .timeout: "iCloud download timed out"
        case .failed(let why): "iCloud download failed: \(why)"
        }
    }
}

/// Runs a plan's actions one at a time over one remote, updating the DB and the journal after each success.
/// ponytail: sequential, one Drive connection; parallel uploads later.
public actor Executor {
    public enum Outcome: Sendable, Equatable { case done, declined, needsLogin, cancelled }

    public let job: JobConfig
    let db: StateDB
    let remote: any RemoteStore
    let journal: URL
    /// First wait of both backoffs (connection and per-item retry); doubles up to 10 min. Tests shorten it.
    let backoff: Duration
    private let maxBackoff = maxRetryBackoff
    private var connectionBackoff: Duration
    private var connectionAttempts = 0
    private var paused = false
    /// Set by setPaused(false) (network back, resume): cuts the connection backoff short.
    private var kicked = false
    private var rootChecked = false
    /// Renames of this run that did not happen: destination -> source. What goes below the destination waits with
    /// it, and a remove never takes the source (the only NAS copy of what moved) with it.
    private var failedRenames: [String: String] = [:]
    /// An iCloud download timed out this run: later evicted files of the run start theirs and wait for a retry
    /// instead of holding the queue 30 s each (section 5.4).
    private var iCloudStalled = false
    /// Why the last run returned needsLogin.
    private(set) var loginReason: JobStatus.LoginReason?
    private static let log = Logger(subsystem: subsystem, category: "executor")

    public init(job: JobConfig, db: StateDB, remote: any RemoteStore, journal: URL, backoff: Duration = .seconds(5)) {
        self.job = job
        self.db = db
        self.remote = remote
        self.journal = journal
        self.backoff = backoff
        connectionBackoff = backoff
    }

    public func setPaused(_ value: Bool) {
        paused = value
        if !value {
            kicked = true
            connectionBackoff = backoff
        }
    }

    /// Waits the connection backoff (then doubles it), or less when setPaused(false) kicks it.
    private func backoffSleep(_ report: @Sendable (ExecEvent) async -> Void) async throws {
        let wait = connectionBackoff
        let until = ContinuousClock.now + wait
        connectionBackoff = min(connectionBackoff * 2, maxBackoff)
        connectionAttempts += 1
        kicked = false
        await report(.retryScheduled(at: Date().addingTimeInterval(Double(wait.components.seconds)
            + Double(wait.components.attoseconds) / 1e18), attempts: connectionAttempts))
        while !kicked && ContinuousClock.now < until {
            try await Task.sleep(for: min(until - ContinuousClock.now, .seconds(1)))
        }
        kicked = false
    }

    /// Asks `confirm` first when the plan crosses the deletion threshold, and runs nothing if it says no.
    public func run(_ plan: Plan, confirm: @Sendable (Plan) async -> Bool,
                    report: @Sendable (ExecEvent) async -> Void = { _ in }) async -> Outcome {
        guard !plan.actions.isEmpty else { return .done }
        if plan.needsConfirmation {
            Self.log.notice("plan needs confirmation: \(plan.summary, privacy: .public)")
            await report(.confirming)
            guard await confirm(plan) else { return .declined }
        }
        // Paused (by the user, no network, needsLogin): nothing touches the NAS, the job folder check included.
        try? await waitWhilePaused()
        if Task.isCancelled { return .cancelled }
        await report(.analyzing(.preparingNAS))
        // The job folder, once per executor and before any action: a failure here is about the folder (its NAS
        // parent missing, a refused path), never about the items, so it waits like a lost connection and touches
        // no row. ponytail: shown as offline; a state of its own when the UI needs to tell them apart.
        if !rootChecked && plan.actions.contains(where: { ["mkdir", "upload", "rename", "remove"].contains($0.name) }) {
            var waited = false
            while !rootChecked {
                do {
                    try await withConnection(report) {
                        if try await self.remote.node("") == nil { _ = try await self.remote.mkdir("") }
                    }
                    rootChecked = true
                } catch {
                    if Task.isCancelled { return .cancelled }
                    if classify(error) == .auth { return needsLogin(error) }
                    Self.log.error("job folder \(self.job.remoteRoot, privacy: .private) unavailable: \(error, privacy: .public)")
                    waited = true
                    await report(.offline)
                    try? await backoffSleep(report)
                }
            }
            if waited { await report(.online) }
        }
        let bytes = plan.actions.reduce(Int64(0)) { if case .upload(let e, _) = $1 { $0 + e.size } else { $0 } }
        await report(.started(actions: plan.actions.count, bytes: bytes))
        Self.log.info("running \(plan.summary, privacy: .public)")
        failedRenames = [:]
        iCloudStalled = false
        for action in plan.actions {
            try? await waitWhilePaused()
            if Task.isCancelled { return .cancelled }
            await report(.processing(action: action.name, path: action.path))
            let size: Int64 = if case .upload(let e, _) = action { e.size } else { 0 }
            // A parent dir not on the NAS yet (its mkdir is waiting for a retry, or failed): what goes below it
            // waits with it (temporary) or shares its issue (permanent), this run or a later one.
            if let parent = missingParent(action) {
                if parent.state == .issue {
                    // No stats kept: the next plan looks at it again, so it is sent once the folder is fixed.
                    markIssue(action, kind: parent.issueKind ?? "server", message: "parent folder \(parent.path) has an issue",
                              keepStats: false)
                } else {
                    markPending(action, retryAt: parent.retryAt, message: "waiting for parent folder \(parent.path)")
                }
                if case .rename(let from, let e) = action { failedRenames[e.relPath] = from.path }
                await report(.finished(path: action.path, bytes: size, ok: false))
                continue
            }
            var ok = true
            do {
                try await withConnection(report) { try await self.execute(action, report: report) }
            } catch {
                ok = false
                if case .rename(let from, let e) = action { failedRenames[e.relPath] = from.path }
                if Task.isCancelled { return .cancelled }
                switch classify(error) {
                case .auth:
                    return needsLogin(error)
                case .temporary(let msg) where error is ICloudError && row(for: action).attempts >= 4:
                    // Section 5.5: a download that keeps failing is an icloud issue, not a retry forever.
                    markIssue(action, kind: "icloud", message: msg)
                case .temporary(let msg):
                    scheduleRetry(action, message: msg)
                    Self.log.notice("retry later \(action.path, privacy: .private): \(msg, privacy: .public)")
                case .permanent(let kind, let msg):
                    markIssue(action, kind: kind, message: msg)
                    Self.log.error("issue \(kind, privacy: .public) on \(action.path, privacy: .private): \(msg, privacy: .public)")
                case .vanished, .connection:
                    break
                }
            }
            await report(.finished(path: action.path, bytes: size, ok: ok))
        }
        return .done
    }

    private func needsLogin(_ error: Error) -> Outcome {
        Self.log.error("authentication failed: \(error, privacy: .public)")
        loginReason = switch error {
        case SprotoError.otpRequired: .otpRequired
        case SprotoError.certificateChanged: .certificateChanged
        default: .rejected
        }
        return .needsLogin
    }

    /// ponytail: polls once a second while paused; a continuation resumed by setPaused if it ever matters.
    private func waitWhilePaused() async throws {
        while paused { try await Task.sleep(for: .seconds(1)) }
    }

    /// Read-only on the NAS, before planning: count adopted overwrites and optional NAS-only removals normally.
    /// The marker and seeded rows commit together, so a restart resumes the selected policy rather than adopting again.
    func prepareInitialSync(report: @Sendable @escaping (ExecEvent) async -> Void) async throws {
        guard try db.meta("initial_sync_prepared") == nil else { return }
        try await waitWhilePaused()
        try Task.checkCancellation()
        await report(.analyzing(.preparingNAS))
        var rootExists = false
        if db.isEmpty {
            while true {
                do {
                    rootExists = try await withConnection(report) { try await self.remote.node("") } != nil
                    break
                } catch SprotoError.server(let code, _) where !(0x4001...0x4003).contains(code) {
                    await report(.offline)
                    try await backoffSleep(report)
                    try await waitWhilePaused()
                }
            }
            await report(.online)
        }
        if db.isEmpty, rootExists {
            let c = try await withConnection(report) {
                try await compare(job: self.job, remote: self.remote, progress: { await report(.analyzing($0)) }, report: report)
            }
            await report(.analyzing(.planning))
            try db.transaction {
                try seed(db, c, mirror: job.firstSyncPolicy == .mirrorMac)
                try db.setMeta("initial_sync_prepared", job.firstSyncPolicy.rawValue)
            }
            Self.log.notice("adopted NAS: \(c.matched.count) same, \(c.different.count) different, \(c.onlyOnNAS.count) NAS-only; policy \(self.job.firstSyncPolicy.rawValue, privacy: .public)")
        } else {
            try db.setMeta("initial_sync_prepared", job.firstSyncPolicy.rawValue)
        }
    }

    /// Runs `op`; on a lost connection waits (5 s doubling to 10 min), reconnects and runs it again. Items are
    /// never failed for a lost connection. An auth error while reconnecting is thrown.
    private func withConnection<T>(_ report: @Sendable (ExecEvent) async -> Void,
                                   _ op: () async throws -> T) async throws -> T {
        while true {
            do {
                let result = try await op()
                connectionBackoff = backoff
                connectionAttempts = 0
                return result
            } catch where classify(error) == .connection && !Task.isCancelled {
                Self.log.notice("connection lost: \(error, privacy: .public)")
                await report(.offline)
                while true {
                    try await backoffSleep(report)
                    try await waitWhilePaused()
                    do {
                        try await remote.reconnect()
                        break
                    } catch where classify(error) == .auth {
                        throw error
                    } catch {
                        Self.log.notice("reconnect failed: \(error, privacy: .public)")
                    }
                }
                await report(.online)
            }
        }
    }

    /// The nearest ancestor of a NAS write's destination that is not on the NAS (pending or issue, never created), or
    /// that is still another kind there (the remove or rename that was to free it failed), or the destination of a
    /// rename that failed this run (its source row is returned).
    private func missingParent(_ action: Action) -> Item? {
        switch action {
        case .mkdir, .upload, .rename: break
        default: return nil
        }
        var d = parentPath(action.path)
        while !d.isEmpty {
            if let src = failedRenames[d], let i = try? db.item(src) { return i }
            if let i = try? db.item(d),
               (i.state == .pending || i.state == .issue) && i.fileId == nil || i.kind != .dir && i.state != .excluded {
                return i
            }
            d = parentPath(d)
        }
        return nil
    }

    /// Each NAS change is journaled as soon as the NAS accepts it, before the DB write that could still fail.
    private func execute(_ action: Action, report: @Sendable (ExecEvent) async -> Void) async throws {
        switch action {
        case .mkdir(let e):
            if try blocked(e) { return }
            if let r = try db.item(e.relPath), r.kind == .dir, r.state == .synced { return }  // adopted
            let n = try await remote.mkdir(e.relPath)
            try journalLine("mkdir", e.relPath, fileId: n.fileId, syncId: n.syncId, kind: .dir)
            try db.upsert(Item(path: e.relPath, kind: .dir, inode: e.inode, size: 0, mtimeNs: e.mtimeNs,
                               fileId: n.fileId, syncId: n.syncId, state: .synced))

        case .upload(let e, let plannedSyncId):
            // Adopted from the NAS with these very stats: already there.
            if let r = try db.item(e.relPath), r.kind == .file, r.state == .synced, r.inode == e.inode, r.size == e.size,
               r.mtimeNs == e.mtimeNs { return }
            let url = job.localRoot.appendingPathComponent(e.relPath)
            if e.isEvicted { await report(.processing(action: "download", path: e.relPath)) }
            let wasEvicted = try await materialize(e, url)
            if e.isEvicted { await report(.processing(action: "upload", path: e.relPath)) }
            defer { if wasEvicted { evictIfUnchanged(e, url) } }  // also after a failure: a retry downloads again
            if try blocked(e) { return }
            // A rename earlier in this plan may have moved the row and its sync_id here (a file's only).
            let syncId = try db.item(e.relPath).flatMap { $0.kind == .file ? $0.syncId : nil } ?? plannedSyncId
            let mtime = UInt64(max(e.mtimeNs / 1_000_000_000, 0))
            var result = "ok"
            let n: RemoteNode
            do {
                n = try await remote.upload(e.relPath, file: url, syncId: syncId, mtime: mtime)
            } catch SprotoError.server(let code, _) where code == 0x6003 {
                // Someone changed the NAS copy. The Mac wins; the replaced version stays in the NAS history.
                let current = try await remote.node(e.relPath)
                if current?.isDir == true { throw EngineError("the NAS has a folder at this path") }
                // ponytail: a sync_id 0 upload landing here overwrites a NAS file the DB did not know, uncounted by
                // the threshold (the plan cannot see it); the NAS history keeps it. A lost DB is adopted first.
                Self.log.warning("NAS copy of \(e.relPath, privacy: .private) changed elsewhere; overwriting it")
                n = try await remote.upload(e.relPath, file: url, syncId: current?.syncId ?? 0, mtime: mtime)
                result = "ok, overwrote a NAS change"
            }
            try journalLine("upload", e.relPath, result: result, fileId: n.fileId, syncId: n.syncId, kind: .file, size: e.size)
            try db.upsert(Item(path: e.relPath, kind: .file, inode: e.inode, size: e.size, mtimeNs: e.mtimeNs,
                               md4: n.md4.isEmpty ? nil : n.md4, fileId: n.fileId, syncId: n.syncId, state: .synced))

        case .updateDB(let e, let md4):
            // No row, or a pending one: the rename that was to bring the NAS copy here did not happen (failed, or
            // the source was missing there). The next plan finds the rename or the upload again.
            guard var item = try db.item(e.relPath), item.state != .pending else { return }
            (item.inode, item.size, item.mtimeNs, item.state) = (e.inode, e.size, e.mtimeNs, .synced)
            if let md4 { item.md4 = md4 }
            (item.issueKind, item.issueMsg, item.attempts, item.retryAt) = (nil, nil, 0, nil)
            try db.upsert(item)

        case .rename(let from, let e):
            let moved: RemoteNode
            if let n = try await remote.node(from.path) {
                moved = try await remote.rename(from.path, syncId: n.syncId, maxId: n.maxId, isDir: n.isDir, to: e.relPath)
                try journalLine("rename", from.path, to: e.relPath, fileId: moved.fileId.isEmpty ? from.fileId : moved.fileId,
                            syncId: moved.syncId, kind: e.kind, size: e.kind == .file ? e.size : nil)
            } else if let id = from.fileId, !id.isEmpty, let done = try await remote.node(e.relPath), done.fileId == id {
                // Already moved on the NAS (a lost reply, a crash before the DB write): the NAS keeps the file_id
                // across a rename, so the same id at the destination is that move. ponytail: a server that changes
                // the id on rename falls through to the re-upload below.
                moved = done
                try journalLine("rename", from.path, to: e.relPath, result: "already done on the NAS", fileId: done.fileId,
                            syncId: done.syncId, kind: e.kind, size: e.kind == .file ? e.size : nil)
            } else {
                // Not on the NAS (never uploaded, or removed there): send the new path as new.
                try db.transaction {
                    try db.deleteTree(from.path)
                    try db.upsert(Item(path: e.relPath, kind: e.kind, inode: e.inode, size: e.size, mtimeNs: e.mtimeNs,
                                       state: .pending, issueMsg: "rename source missing on the NAS",
                                       retryAt: Int64(Date().timeIntervalSince1970)))
                }
                return
            }
            try db.transaction {
                try db.move(from.path, to: e.relPath)
                var item = try db.item(e.relPath) ?? from
                (item.path, item.inode, item.syncId) = (e.relPath, e.inode, moved.syncId == 0 ? item.syncId : moved.syncId)
                if !moved.fileId.isEmpty { item.fileId = moved.fileId }
                // An issue row holds the stats of a version the NAS never got: it stays an issue (the plan sends
                // the content after the rename when it differs).
                if item.state != .issue {
                    (item.state, item.issueKind, item.issueMsg, item.attempts, item.retryAt) = (.synced, nil, nil, 0, nil)
                }
                try db.upsert(item)
            }

        case .remove(let item):
            // 5.1: look again before acting; removes run last, maybe hours after the plan. Back with the same kind,
            // unreadable, or the job folder gone: skipped, the row stays for the next plan.
            let back: Bool
            do { back = try localScanner.refresh(item.path).map { $0.kind == item.kind } ?? (rootIdentity(job.localRoot) == nil) }
            catch { back = true }
            if back {
                try journalLine("remove", item.path, result: "skipped: back locally")
                return
            }
            // A move out of it that did not happen: its source on the NAS is the only copy. The row stays; the next
            // plan schedules the rename and this remove again.
            if failedRenames.values.contains(where: { $0 == item.path || isUnder($0, item.path) }) {
                try journalLine("remove", item.path, result: "skipped: a move out of it is waiting")
                return
            }
            var result = "already gone"
            let n = try await remote.node(item.path)
            let children = item.kind == .dir
                ? try db.items(under: item.path).filter { $0.path != item.path && $0.fileId?.isEmpty == false } : []
            // Persist recovery IDs before the NAS can delete anything, including every child of a removed folder.
            try journalLine("remove", item.path, result: "prepared", fileId: n?.fileId ?? item.fileId,
                            syncId: n?.syncId ?? item.syncId, kind: item.kind, size: item.size, durable: children.isEmpty)
            for (index, c) in children.enumerated() {
                try journalLine("remove", c.path, result: "prepared", fileId: c.fileId, syncId: c.syncId,
                                kind: c.kind, size: c.size, durable: index == children.count - 1)
            }
            if let n {
                try await remote.remove(item.path, syncId: n.syncId, maxId: n.maxId, isDir: n.isDir)
                result = "ok"
            }
            // fileId and syncId (the NAS version removed) let the restore window recover it (deletedItems).
            try journalLine("remove", item.path, result: result, fileId: n?.fileId ?? item.fileId, syncId: n?.syncId ?? item.syncId,
                        kind: item.kind, size: item.size)
            // The NAS removes a folder with everything in it and reports the folder only: one line per row that was
            // on the NAS below it, so its files can be recovered one by one. ponytail: a NAS-side recycle-bin listing
            // (list_trash / list_removed, architecture section 13, unverified) should replace this once verified.
            try db.deleteTree(item.path)

        case .exclude(let e, let reason):
            var item = try db.item(e.relPath) ?? Item(path: e.relPath, kind: e.kind, state: .excluded)
            (item.kind, item.inode, item.size, item.mtimeNs) = (e.kind, e.inode, e.size, e.mtimeNs)
            (item.state, item.issueKind, item.issueMsg, item.attempts, item.retryAt) = (.excluded, nil, reason, 0, nil)
            try db.upsert(item)

        case .forget(let path):
            try db.delete(path)

        case .issue(let e, let kind):
            // mtime left empty: the row is looked at again as soon as the dir can be read.
            var item = try db.item(e.relPath) ?? Item(path: e.relPath, kind: .dir, state: .issue)
            (item.inode, item.size, item.mtimeNs) = (e.inode, 0, nil)
            (item.state, item.issueKind, item.issueMsg, item.retryAt) = (.issue, kind, "cannot list this folder; its NAS copy is kept", nil)
            try db.upsert(item)
        }
    }

    /// A row of another kind at the path: the remove or rename that was to free it failed this run (its row waits
    /// for a retry or is an issue). Nothing is sent and that row is left as is; the plan of its retry comes back here.
    private func blocked(_ e: LocalEntry) throws -> Bool {
        guard let r = try db.item(e.relPath), r.kind != e.kind, r.state != .excluded else { return false }
        Self.log.notice("\(e.relPath, privacy: .private) waits: the NAS still has a \(r.kind.rawValue, privacy: .public) there")
        return true
    }

    private var localScanner: Scanner { Scanner(root: job.localRoot, exclusions: Exclusions([])) }

    /// Gives the space back after the upload (section 5.5), only if the file is as it was when planned.
    /// ponytail: lstat check only; a user opening the file without changing it can still race the eviction
    /// (risk 12). Add NSFileCoordinator around it if iCloud complains.
    private func evictIfUnchanged(_ e: LocalEntry, _ url: URL) {
        let now = try? localScanner.refresh(e.relPath)
        guard let now, now.inode == e.inode, now.size == e.size, now.mtimeNs == e.mtimeNs else {
            Self.log.notice("not evicting \(e.relPath, privacy: .private): it changed since the upload")
            return
        }
        do { try FileManager.default.evictUbiquitousItem(at: url) }
        catch { Self.log.notice("evict failed for \(e.relPath, privacy: .private): \(error, privacy: .public)") }
    }

    /// Section 5.5: download an evicted iCloud file before reading it. Returns whether it was evicted.
    private func materialize(_ e: LocalEntry, _ url: URL) async throws -> Bool {
        guard e.isEvicted else { return false }
        guard job.downloadICloudFiles else { throw ICloudError.disabled }
        do {
            try FileManager.default.startDownloadingUbiquitousItem(at: url)
            if iCloudStalled { throw ICloudError.timeout }  // downloads in the background; the retry finds it
            // Short: the queue is sequential. A slow download goes on in the background and its retry (backoff up
            // to 10 min) finds it done. ponytail: start every evicted file's download up front if this drags.
            let deadline = ContinuousClock.now + .seconds(30)
            while true {
                var u = url
                u.removeAllCachedResourceValues()
                if try u.resourceValues(forKeys: [.ubiquitousItemDownloadingStatusKey]).ubiquitousItemDownloadingStatus
                    == .current { return true }
                if ContinuousClock.now > deadline {
                    iCloudStalled = true
                    throw ICloudError.timeout
                }
                try await Task.sleep(for: .seconds(1))
            }
        } catch let error where !(error is ICloudError || error is CancellationError) && classify(error) != .vanished {
            throw ICloudError.failed(String(describing: error))
        }
    }

    /// Temporary failure: attempts + 1, retry at now + 5 s doubling to 10 min.
    private func scheduleRetry(_ action: Action, message: String) {
        let attempts = row(for: action).attempts
        markPending(action, retryAt: retryTime(backoff, attempts: attempts), message: message, attempts: attempts + 1)
    }

    /// The row stays (or becomes) pending; the JobRunner re-plans it at retry_at.
    private func markPending(_ action: Action, retryAt: Int64?, message: String, attempts: Int? = nil) {
        var item = row(for: action)
        (item.state, item.retryAt, item.issueMsg) = (.pending, retryAt, message)
        if let attempts { item.attempts = attempts }
        try? db.upsert(item)
    }

    /// Permanent failure: state issue, no retry until the file changes (its current stats are recorded, unless
    /// `keepStats` is false: then the next plan retries it).
    private func markIssue(_ action: Action, kind: String, message: String, keepStats: Bool = true) {
        var item = row(for: action)
        if case .upload(let e, _) = action { (item.inode, item.size, item.mtimeNs) = (e.inode, e.size, e.mtimeNs) }
        if case .mkdir(let e) = action { (item.inode, item.mtimeNs) = (e.inode, e.mtimeNs) }
        if !keepStats { item.mtimeNs = nil }
        (item.state, item.issueKind, item.issueMsg, item.retryAt) = (.issue, kind, message, nil)
        try? db.upsert(item)
    }

    /// The DB row a failed action is recorded on (the existing one, or a new one from the local entry). A rename
    /// is recorded on its source, so the next plan finds it as a rename again (not a new upload plus a remove).
    private func row(for action: Action) -> Item {
        let path = if case .rename(let from, _) = action { from.path } else { action.path }
        if let existing = try? db.item(path) { return existing }
        switch action {
        case .mkdir(let e), .upload(let e, _), .updateDB(let e, _), .exclude(let e, _), .issue(let e, _):
            return Item(path: e.relPath, kind: e.kind, inode: e.inode, size: e.size, mtimeNs: e.mtimeNs, state: .pending)
        case .rename(let from, _): return from
        case .remove(let i): return i
        case .forget(let p): return Item(path: p, kind: .file, state: .pending)
        }
    }

    /// One JSON line per NAS-side change (section 3), for undo and audit. The node fields are those of the NAS item
    /// after the change (for a remove: the version removed).
    private func journalLine(_ action: String, _ path: String, to: String? = nil, result: String = "ok",
                             fileId: String? = nil, syncId: UInt64? = nil, kind: Kind? = nil, size: Int64? = nil,
                             durable: Bool = false) throws {
        let line = JournalLine(ts: Date().ISO8601Format(), action: action, path: path, to: to, result: result,
                               fileId: fileId.flatMap { $0.isEmpty ? nil : $0 }, syncId: syncId == 0 ? nil : syncId,
                               kind: kind?.rawValue, size: size)
        do {
            var data = try JSONEncoder().encode(line)
            data.append(0x0A)
            if !FileManager.default.fileExists(atPath: journal.path) {
                try FileManager.default.createDirectory(at: journal.deletingLastPathComponent(), withIntermediateDirectories: true)
                try Data().write(to: journal, options: .atomic)
            }
            let h = try FileHandle(forWritingTo: journal)
            defer { try? h.close() }
            try h.seekToEnd()
            try h.write(contentsOf: data)
            if durable { try h.synchronize() }
        } catch {
            Self.log.error("journal write failed (\(action, privacy: .public) \(path, privacy: .private)): \(error, privacy: .public)")
            throw EngineError("Journal de récupération inaccessible : \(error)")
        }
    }
}

/// One line of journal.jsonl. Lines written before the node fields existed decode with them nil.
public struct JournalLine: Codable, Sendable, Equatable {
    public var ts: String, action: String, path: String, to: String?, result: String
    public var fileId: String?, syncId: UInt64?, kind: String?, size: Int64?
}

/// A NAS item the engine removed, as the journal recorded it.
public struct DeletedItem: Sendable, Equatable {
    public var path: String
    public var fileId: String
    /// The NAS version that was current when it was removed.
    public var syncId: UInt64
    public var kind: Kind
    public var size: Int64?
    public var removedAt: Date

    public init(path: String, fileId: String, syncId: UInt64, kind: Kind, size: Int64?, removedAt: Date) {
        (self.path, self.fileId, self.syncId, self.kind, self.size, self.removedAt) = (path, fileId, syncId, kind, size, removedAt)
    }
}

/// What is removed on the NAS now, replayed from the journal: a remove adds the item, a later upload or mkdir of the
/// same path (or a rename to it) drops it, a rename of a folder moves what was removed below it. Remove lines
/// without a file id (written before ids were journaled) are left out. Sorted by path.
/// ponytail: reads the whole journal (no rotation yet); replace with the NAS recycle-bin listing once verified.
public func deletedItems(journal: URL) -> [DeletedItem] {
    // Bytes, not a String: splitting a large journal as text costs more than decoding it.
    guard let data = try? Data(contentsOf: journal, options: .mappedIfSafe) else { return [] }
    var out: [String: DeletedItem] = [:]
    // Every folder that ever held a removed item (grow-only): a folder rename outside these moves nothing, no scan.
    var holders: Set<String> = []
    func add(_ item: DeletedItem) {
        out[item.path] = item
        var p = item.path
        while let slash = p.lastIndex(of: "/") {
            p = String(p[..<slash])
            guard holders.insert(p).inserted else { break }
        }
    }
    let decoder = JSONDecoder()
    for raw in data.split(separator: UInt8(ascii: "\n")) {
        guard let line = try? decoder.decode(JournalLine.self, from: raw), !line.result.hasPrefix("skipped")
        else { continue }
        let path = normalizedPath(line.path)
        switch line.action {
        case "remove":
            guard let id = line.fileId, let syncId = line.syncId, let at = try? Date(line.ts, strategy: .iso8601) else { continue }
            add(DeletedItem(path: path, fileId: id, syncId: syncId, kind: line.kind.flatMap(Kind.init) ?? .file,
                            size: line.size, removedAt: at))
        case "upload", "mkdir":
            out[path] = nil
        case "rename":
            guard let to = line.to.map(normalizedPath) else { continue }
            out[to] = nil
            // Keys first: mutating `out` while iterating it would copy the whole dictionary on every rename.
            let below = path + "/"
            let moved = line.kind == Kind.file.rawValue || !holders.contains(path)
                ? [path] : out.keys.filter { $0 == path || $0.hasPrefix(below) }
            for p in moved {
                guard var item = out.removeValue(forKey: p) else { continue }
                item.path = to + p.dropFirst(path.count)
                add(item)
            }
        default:
            break
        }
    }
    return out.values.sorted { $0.path < $1.path }
}
