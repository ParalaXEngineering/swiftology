import AppKit
import Foundation
import Network
import SprotoKit
import os

public struct JobStatus: Sendable, Equatable {
    /// rootMissing: the job folder cannot be listed; nothing is planned until it is back.
    public enum State: String, Sendable { case idle, scanning, syncing, paused, offline, needsLogin, needsConfirmation, rootMissing, blocked }
    public enum Phase: String, Sendable {
        case protectingICloud, scanningMac, listingNAS, comparingNAS, planning, verifying, preparingNAS
    }
    public var state = State.idle
    public var phase = Phase.scanningMac
    public var phaseStartedAt: Date?
    public var lastActivityAt: Date?
    public var examined = 0
    public var foldersRead = 0
    public var compared = 0
    public var differences = 0
    // ponytail: hashes are discovered during planning; show counts only until the planner can pre-count them.
    public var verified = 0
    public var verifiedBytes: Int64 = 0
    public var actionTotals: [String: Int] = [:]
    public var actionsDone: [String: Int] = [:]
    public var overwritesTotal = 0
    public var overwritesDone = 0
    public var nextRetryAt: Date?
    public var retryAttempts = 0
    public var currentAction: String?
    public var currentPath: String?
    public var actionsTotal = 0
    public var queued = 0
    /// Pending state DB rows waiting for another attempt, independent of the current plan's queue.
    public var pendingRetries = 0
    public var bytesTotal: Int64 = 0
    public var bytesSent: Int64 = 0
    public var bytesPending: Int64 = 0
    public var bytesDone: Int64 = 0
    /// Bytes per second over the last 10 s.
    public var rate: Double = 0
    public var eta: TimeInterval?
    public var issues: [String: Int] = [:]
    /// The last transfer, or the last full scan that ran to the end (that one is kept across restarts).
    public var lastSuccess: Date?
    /// Set with state needsLogin: which login the app asks for.
    public var loginReason: LoginReason?
    public var problem: String?
    public var guardFailures: [String] = []

    public init() {}

    public enum LoginReason: String, Sendable {
        /// Session expired or refused: log in again (password).
        case rejected
        case otpRequired
        /// The NAS certificate is not the pinned one: ask the user to accept it, then log in.
        case certificateChanged
    }
}

/// One job, headless (sections 5, 6, 8): full scan + plan + execute, then FSEvents deltas (batched 2 s after the
/// first hint), full rescans when FSEvents asks, every 24 h and after wake, and per-item retries when they are due.
public actor JobRunner {
    public let job: JobConfig
    public let db: StateDB
    let remote: any RemoteStore
    let scanner: Scanner
    let executor: Executor
    let confirm: @Sendable (Plan) async -> Bool
    let monitorNetwork: Bool
    let backoff: Duration

    public private(set) var status = JobStatus() {
        didSet {
            if status.phase != oldValue.phase || status.state != oldValue.state || status.currentAction != oldValue.currentAction {
                status.phaseStartedAt = Date()
            }
            if status != oldValue { statusContinuation.yield(status) }
        }
    }
    /// Every status change. One consumer. Finished when start() returns (a runner is started once).
    public nonisolated let statusUpdates: AsyncStream<JobStatus>
    private let statusContinuation: AsyncStream<JobStatus>.Continuation
    private var userPaused = false, offline = false, needsLogin = false
    /// Keep the work state while pause/network/login temporarily override its presentation.
    private var workState = JobStatus.State.idle
    /// The executor lost the NAS and is reconnecting (offline is the Mac's network).
    private var linkDown = false
    private var started = false
    private var overwrites = Set<String>()
    private var activeAction: String?
    private var transfers: [(at: ContinuousClock.Instant, bytes: Int64)] = []
    private var lastFullScan: ContinuousClock.Instant?
    private var trigger: AsyncStream<Trigger>.Continuation?
    private static let log = Logger(subsystem: subsystem, category: "runner")

    /// A rescan carries when it was asked, so the ones queued during a scan are dropped once it ran.
    private enum Trigger: Sendable { case paths([String]), flush, rescan(ContinuousClock.Instant), retry }

    /// `confirm` is asked before a plan that crosses the deletion threshold runs (Plan.threshold and Plan.reason say
    /// why); it is the only place the Plan is delivered. Nothing else syncs while it waits (section 5.3), and it must
    /// return (false) when its task is cancelled, or start() cannot return: wrap a continuation in
    /// withTaskCancellationHandler. After a "no", retryIssues() asks again. `monitorNetwork`: pause while
    /// NWPathMonitor reports no network (tests turn it off).
    public init(job: JobConfig, db: StateDB, remote: any RemoteStore, journal: URL,
                confirm: @escaping @Sendable (Plan) async -> Bool, backoff: Duration = .seconds(5),
                monitorNetwork: Bool = true) {
        self.job = job
        self.db = db
        self.remote = remote
        self.confirm = confirm
        self.monitorNetwork = monitorNetwork
        self.backoff = backoff
        scanner = Scanner(root: job.localRoot, exclusions: Exclusions(job: job))
        executor = Executor(job: job, db: db, remote: remote, journal: journal, backoff: backoff)
        (statusUpdates, statusContinuation) = AsyncStream.makeStream(bufferingPolicy: .bufferingNewest(100))
        status.lastSuccess = (try? db.meta("last_success")).flatMap { try? Date($0, strategy: .iso8601) }
        status.pendingRetries = (try? db.items(state: .pending).count) ?? 0
    }

    public func pause() async {
        userPaused = true
        await applyPause()
    }

    /// Also clears needsLogin and retries the issues (section 5.4), then re-plans: the actions left by the plan that
    /// stopped on the auth error were never recorded anywhere. After a new login, give the DriveRemote the new
    /// session first (DriveRemote.setSession), then call this.
    public func resume() async {
        userPaused = false
        needsLogin = false
        status.loginReason = nil
        await applyPause()
        retryIssues()
    }

    /// The user retries: every issue row is looked at again by the next full scan (its stats no longer match). Also
    /// the way to be asked again after a declined confirmation (the full scan asks again).
    public func retryIssues() {
        for var i in (try? db.items(state: .issue)) ?? [] {
            i.mtimeNs = nil
            try? db.upsert(i)
        }
        trigger?.yield(.rescan(.now))
    }

    private func setOffline(_ value: Bool) async {
        guard value != offline else { return }
        offline = value
        Self.log.notice("network \(value ? "lost" : "back", privacy: .public)")
        await applyPause()
    }

    public func retryNow() async {
        await executor.setPaused(userPaused || offline || needsLogin)
        retryIssues()
    }

    private func applyPause() async {
        await executor.setPaused(userPaused || offline || needsLogin)
        status.state = runningState
    }

    /// Runs until the calling task is cancelled. Once per runner: a second call returns at once (build a new
    /// JobRunner to restart).
    public func start() async {
        guard !started else {
            Self.log.fault("start() called twice; ignored")
            return
        }
        started = true
        guard job.enabled else {
            status.state = .paused
            statusContinuation.finish()
            return
        }
        let (triggers, trigger) = AsyncStream.makeStream(of: Trigger.self)
        self.trigger = trigger
        defer {
            self.trigger = nil
            statusContinuation.finish()
        }
        let (root, exclusions) = (job.localRoot, scanner.exclusions)
        let icloud = ICloudGuard(job: job)
        await withTaskGroup(of: Void.self) { group in
            if let icloud {
                group.addTask { await icloud.watchNewFolders { await self.recordGuard($0) } }
            }
            group.addTask {
                for await event in watch(root, exclusions: exclusions) {
                    switch event {
                    case .paths(let p): trigger.yield(.paths(p))
                    case .rescan: trigger.yield(.rescan(.now))
                    }
                }
            }
            group.addTask {
                while (try? await Task.sleep(for: .seconds(24 * 3600))) != nil { trigger.yield(.rescan(.now)) }
            }
            group.addTask {
                // ponytail: delivered in the app; a headless CLI without an NSApplication run loop may never see it
                // (the 24 h timer and FSEvents rescans still cover it).
                for await _ in NSWorkspace.shared.notificationCenter.notifications(named: NSWorkspace.didWakeNotification) {
                    trigger.yield(.rescan(.now))
                }
            }
            if monitorNetwork {
                group.addTask { [weak self] in
                    // ponytail: pause/resume only; binding the socket to the interface (IP_BOUND_IF, section 6) is
                    // not needed while the NAS is reached over one network; add it with the ConnectionManager.
                    for await path in NWPathMonitor() { await self?.setOffline(path.status != .satisfied) }
                }
            }

            trigger.yield(.rescan(.now))
            var hinted = Set<String>()
            var flush: Task<Void, Never>?, retry: Task<Void, Never>?
            for await t in triggers {
                switch t {
                case .paths(let p):
                    hinted.formUnion(p)
                    // 2 s after the first hint, not the last: a file rewritten every second does not hold back
                    // the others.
                    if flush == nil {
                        flush = Task {
                            if (try? await Task.sleep(for: .seconds(2))) != nil { trigger.yield(.flush) }
                        }
                    }
                    continue
                case .flush:
                    flush = nil
                    let paths = hinted
                    hinted = []
                    await sync(paths: paths)
                case .rescan(let asked):
                    if let lastFullScan, asked < lastFullScan { continue }
                    hinted = []
                    // Before the scan: the backup does not wait on iCloud, but a folder copied in is marked first.
                    if let icloud {
                        analyze(.protectingICloud)
                        recordGuard(await Task.detached(priority: .utility) { icloud.sweep() }.value)
                    }
                    await sync(paths: nil)
                case .retry:
                    await retryDue()
                }
                retry?.cancel()
                retry = scheduleRetry(trigger)
            }
            flush?.cancel()
            retry?.cancel()
            group.cancelAll()
        }
    }

    private func recordGuard(_ sweep: ICloudGuard.Sweep) {
        status.lastActivityAt = Date()
        status.guardFailures.removeAll { sweep.scope.isEmpty || $0 == sweep.scope || isUnder($0, sweep.scope) }
        status.guardFailures = Array(Set(status.guardFailures + sweep.failed)).sorted()
    }

    /// Re-plans the pending items whose retry_at is due.
    func retryDue() async {
        let now = Int64(Date().timeIntervalSince1970)
        // A row below an issue folder (one that cannot be listed, or never created) waits for that folder: the scan
        // that fixes the folder takes it. Left out here, it only backs off below.
        let db = self.db
        func belowIssue(_ p: String) -> Bool {
            var d = parentPath(p)
            while !d.isEmpty {
                if (try? db.item(d))?.state == .issue { return true }
                d = parentPath(d)
            }
            return false
        }
        let due = ((try? db.items(state: .pending)) ?? []).filter { ($0.retryAt ?? 0) <= now && !belowIssue($0.path) }
            .map(\.path)
        // A due row whose path is gone is a waiting rename source (or a deleted file): only a full scan finds
        // where it went. Not while a plan stays declined: that scan would ask the same question again at every
        // retry; the gone rows just back off (ponytail: a waiting rename source is then found by the next full scan).
        let scanner = self.scanner
        let present = due.filter { (try? scanner.refresh($0)) != nil }
        let declined = (try? db.meta("declined")) != nil
        await sync(paths: present.count < due.count && !declined ? nil : Set(present))
        // A due row the plan did not take (below a folder that cannot be listed, a missing job folder) would fire
        // again a second later, each time a full scan: it backs off like a failed attempt.
        for var i in (try? db.items(state: .pending)) ?? [] where (i.retryAt ?? 0) <= now {
            (i.retryAt, i.attempts) = (retryTime(backoff, attempts: i.attempts), i.attempts + 1)
            try? db.upsert(i)
        }
    }

    /// A task that fires `.retry` at the earliest retry_at of the pending items.
    private func scheduleRetry(_ trigger: AsyncStream<Trigger>.Continuation) -> Task<Void, Never>? {
        guard let next = ((try? db.items(state: .pending)) ?? []).compactMap(\.retryAt).min() else { return nil }
        let wait = max(Double(next) - Date().timeIntervalSince1970, 1)  // never a busy loop
        return Task {
            if (try? await Task.sleep(for: .seconds(wait))) != nil { trigger.yield(.retry) }
        }
    }

    /// Scan (everything when `paths` is nil, else the hinted paths with their subtrees), plan, execute.
    func sync(paths hinted: Set<String>?) async {
        guard !(hinted?.isEmpty ?? false) else { return }
        var next = JobStatus()
        next.lastSuccess = status.lastSuccess
        next.bytesDone = status.bytesDone
        next.issues = status.issues
        next.pendingRetries = (try? db.items(state: .pending).count) ?? 0
        next.loginReason = status.loginReason
        next.guardFailures = status.guardFailures
        next.state = runningState
        status = next
        analyze(.scanningMac)
        status.phaseStartedAt = Date()
        var threshold = max(job.deletionThreshold - recentDestructive(db), 0)
        // A job folder replaced by another one (iCloud sign-out recreating Documents, a restore, another disk at the
        // same mount point) looks like a mass deletion: a full scan only, and every removal needs a confirmation.
        // So does a DB with items but no root_id yet, once.
        let rootId = rootIdentity(job.localRoot), known = try? db.meta("root_id")
        let replaced = rootId != nil && rootId != known && (known != nil || !db.isEmpty)
        // A first backup records the folder before it starts: cut short, it is not "replaced" on restart.
        if hinted == nil, known == nil, db.isEmpty, let rootId { try? db.setMeta("root_id", rootId) }
        if replaced {
            Self.log.warning("job folder replaced (\(known ?? "unknown", privacy: .public) -> \(rootId ?? "", privacy: .public)): removals need a confirmation")
            threshold = 0
        }
        let paths = replaced ? nil : hinted
        // A declined plan stays declined: until a full scan runs to the end, any removal asks again, deltas included
        // (overwrites keep the normal threshold).
        let declined = (try? db.meta("declined")) != nil
        do {
            try await executor.prepareInitialSync { event in await self.handle(event) }
            status.problem = nil
        } catch {
            status.nextRetryAt = nil
            status.retryAttempts = 0
            linkDown = false
            guard !Task.isCancelled else { return }
            if classify(error) == .auth {
                needsLogin = true
                status.loginReason = switch error {
                case SprotoError.otpRequired: .otpRequired
                case SprotoError.certificateChanged: .certificateChanged
                default: .rejected
                }
                await applyPause()
            } else {
                setWorkState(.blocked)
                status.problem = String(describing: error)
            }
            return
        }
        if paths == nil { lastFullScan = .now }
        analyze(.scanningMac)
        let (scanner, db, job) = (self.scanner, self.db, self.job)
        let task = Task.detached(priority: .utility) { () async throws -> Plan in
            let (events, sink) = AsyncStream.makeStream(of: ExecEvent.self)
            let consumer = Task { for await event in events { await self.handle(event) } }
            do {
                let scanProgress: (Int, String) -> Void = { count, path in
                    sink.yield(.progress(phase: .scanningMac, count: count, path: path, differences: 0, bytes: 0))
                }
                let (local, base) = try paths.map { try delta(scanner, db, $0, progress: scanProgress) }
                    ?? (try scanner.scan(progress: scanProgress), (try? db.all()) ?? [])
                if paths == nil { try? db.setMeta("last_full_scan", Date().ISO8601Format()) }
                sink.yield(.analyzing(.planning))
                var verified = 0, verifiedBytes: Int64 = 0, throttle = ProgressThrottle()
                let result = SwiftologyEngine.plan(local: local, base: base, threshold: threshold, progress: { count, path, differences in
                    sink.yield(.progress(phase: .planning, count: count, path: path, differences: differences, bytes: 0))
                }) { path in
                    if throttle.ready() {
                        sink.yield(.progress(phase: .verifying, count: verified, path: path, differences: 0, bytes: verifiedBytes))
                    }
                    let url = job.localRoot.appendingPathComponent(path)
                    let size = (try? scanner.entry(path, fullPath: url.path))?.size ?? 0
                    let hash = Task.isCancelled ? nil : try? md4(fileURL: url)
                    if hash != nil { verified += 1; verifiedBytes += size }
                    if throttle.ready() {
                        sink.yield(.progress(phase: .verifying, count: verified, path: path, differences: 0, bytes: verifiedBytes))
                    }
                    return hash
                }
                if verified > 0 {
                    sink.yield(.progress(phase: .verifying, count: verified, path: "", differences: 0, bytes: verifiedBytes))
                }
                sink.finish()
                await consumer.value
                return result
            } catch {
                sink.finish()
                await consumer.value
                throw error
            }
        }
        var plan: Plan
        do {
            plan = try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
        } catch {
            guard !Task.isCancelled else { return }
            // Never plan from a scan that failed: an empty result would read as "everything deleted".
            Self.log.error("cannot scan \(job.localRoot.path, privacy: .private): \(error, privacy: .public); nothing planned")
            setWorkState(.rootMissing)
            return
        }
        guard !Task.isCancelled else { return }
        status.differences = plan.actions.count
        overwrites = Set(plan.actions.filter(\.isOverwrite).map(\.path))
        status.overwritesTotal = overwrites.count
        status.actionTotals = plan.counts
        status.actionsTotal = plan.actions.count
        if replaced { plan.reason = "job folder replaced" }
        if declined && plan.actions.contains(where: { $0.name == "remove" }) {
            if !plan.needsConfirmation { plan.reason = "declined earlier" }
            plan.needsConfirmation = true
        }
        if !plan.actions.isEmpty { Self.log.info("\(paths == nil ? "full scan" : "delta", privacy: .public): \(plan.summary, privacy: .public)") }
        // Counted before it runs, so a plan cut by a crash or a kill still counts in the 10-minute window. A plan
        // that asks is declined until answered (a kill while asking, or the CLI's exit, asks again on restart) and
        // counted once confirmed.
        if !plan.needsConfirmation { logDestructive(db, plan) }
        let confirm = self.confirm
        let outcome = await executor.run(plan, confirm: { p in
            try? db.setMeta("declined", "1")
            guard await confirm(p) else { return false }
            await self.answered()
            logDestructive(db, p)
            if !declined { try? db.setMeta("declined", nil) }
            return true
        }) { event in await self.handle(event) }
        status.nextRetryAt = nil
        status.retryAttempts = 0
        linkDown = false  // the executor is not reconnecting any more
        if paths == nil, outcome == .done, let rootId {
            try? db.setMeta("root_id", rootId)
            try? db.setMeta("declined", nil)
            status.lastSuccess = Date()
            try? db.setMeta("last_success", status.lastSuccess?.ISO8601Format())
        } else if replaced, outcome == .declined, let rootId {
            // Answered: the new folder is the job folder. The decline keeps every removal asking (above) until a
            // full scan runs to the end, while deltas and uploads go on.
            try? db.setMeta("root_id", rootId)
        } else if declined, outcome == .done, plan.needsConfirmation {
            trigger?.yield(.rescan(.now))  // confirmed a delta: a full scan settles what was declined, asking once
        }
        status.issues = (try? db.issueCounts()) ?? [:]
        status.pendingRetries = (try? db.items(state: .pending).count) ?? 0
        status.queued = 0
        status.bytesPending = 0
        status.rate = 0
        status.eta = nil
        status.currentAction = nil
        status.currentPath = nil
        switch outcome {
        case .needsLogin:
            needsLogin = true
            status.loginReason = await executor.loginReason
            await applyPause()
        case .declined:
            setWorkState(.needsConfirmation)
        case .done, .cancelled:
            // A declined plan still waits (its uploads too, until a full scan runs to the end): it stays visible.
            setWorkState((try? db.meta("declined")) != nil ? .needsConfirmation : .idle)
        }
    }

    private func handle(_ event: ExecEvent) {
        switch event {
        case .progress(let phase, let count, let path, let differences, let bytes):
            var next = status
            next.lastActivityAt = Date()
            // Once hashing starts, keep that subphase visible until the plan is ready.
            if phase != .planning || next.phase != .verifying {
                next.phase = phase
                next.currentPath = path.isEmpty ? nil : path
            }
            switch phase {
            case .scanningMac: next.examined = count
            case .listingNAS: next.foldersRead = count
            case .comparingNAS, .planning: next.compared = count; next.differences = differences
            case .verifying: next.verified = count; next.verifiedBytes = bytes
            default: break
            }
            status = next
        case .retryScheduled(let at, let attempts):
            status.nextRetryAt = at
            status.retryAttempts = attempts
        case .analyzing(let phase):
            analyze(phase)
        case .confirming:
            setWorkState(.needsConfirmation)
        case .started(let actions, let bytes):
            status.actionsTotal = actions
            status.queued = actions
            status.bytesTotal = bytes
            status.bytesSent = 0
            status.bytesPending = bytes
            setWorkState(.syncing)
        case .processing(let action, let path):
            status.lastActivityAt = Date()
            if action != "download" { activeAction = action }
            var next = status
            next.currentAction = action
            next.currentPath = path
            status = next
        case .finished(let path, let bytes, let ok):
            status.lastActivityAt = Date()
            status.queued = max(status.queued - 1, 0)
            status.bytesPending = max(status.bytesPending - bytes, 0)
            guard ok else { return }
            if let action = activeAction { status.actionsDone[action, default: 0] += 1 }
            if activeAction == "upload", overwrites.contains(path) { status.overwritesDone += 1 }
            status.bytesDone += bytes
            status.bytesSent += bytes
            status.lastSuccess = Date()
            let now = ContinuousClock.now
            transfers.append((now, bytes))
            transfers.removeAll { now - $0.at > .seconds(10) }
            status.rate = Double(transfers.reduce(0) { $0 + $1.bytes }) / 10
            status.eta = status.rate > 0 ? Double(status.bytesPending) / status.rate : nil
        case .offline:
            linkDown = true
            status.state = runningState
        case .online:
            status.nextRetryAt = nil
            status.retryAttempts = 0
            linkDown = false
            status.state = runningState
        }
    }

    /// Confirmed: the plan runs now (or waits for a resume).
    private func answered() { analyze(.preparingNAS) }

    private func analyze(_ phase: JobStatus.Phase) {
        status.lastActivityAt = Date()
        status.phase = phase
        status.currentAction = nil
        status.currentPath = nil
        setWorkState(.scanning)
    }

    private func setWorkState(_ state: JobStatus.State) {
        if workState != state { status.phaseStartedAt = Date() }
        workState = state
        status.state = runningState
    }

    /// The state while the executor runs a plan.
    private var runningState: JobStatus.State {
        needsLogin ? .needsLogin : userPaused ? .paused : offline || linkDown ? .offline : workState
    }
}

/// NAS items removed by the plans of the last 10 minutes, kept in meta (a restart does not reset it): the threshold
/// applies to their sum, so a deletion spread over many FSEvents batches still asks. Overwrites count per plan only
/// (they keep the replaced version in the NAS history): saving the same files all day must not end up asking.
/// ponytail: an overwrite storm spread over many batches never asks; section 5.3 only asks for the per-plan check.
func recentDestructive(_ db: StateDB) -> Int { destructiveLog(db).reduce(0) { $0 + Int($1[1]) } }

private func destructiveLog(_ db: StateDB) -> [[Int64]] {
    let since = Int64(Date().timeIntervalSince1970) - 600
    let log = (try? db.meta("recent_destructive")).flatMap { try? JSONDecoder().decode([[Int64]].self, from: Data($0.utf8)) }
    return (log ?? []).filter { $0.count == 2 && $0[0] > since }
}

/// Adds a plan that ran to the log; a confirmed plan clears it.
func logDestructive(_ db: StateDB, _ plan: Plan) {
    guard plan.needsConfirmation || plan.removed > 0 else { return }
    let log = plan.needsConfirmation ? [] : destructiveLog(db) + [[Int64(Date().timeIntervalSince1970), Int64(plan.removed)]]
    try? db.setMeta("recent_destructive", String(decoding: (try? JSONEncoder().encode(log)) ?? Data("[]".utf8), as: UTF8.self))
}

/// The job folder's volume and inode, nil when it is missing (follows a symlinked root, as the scan does). The
/// volume matters: every APFS volume root has inode 2.
func rootIdentity(_ root: URL) -> String? {
    var st = stat()
    guard stat(root.path, &st) == 0 else { return nil }
    let volume = try? URL(fileURLWithPath: root.path).resourceValues(forKeys: [.volumeUUIDStringKey]).volumeUUIDString
    return (volume ?? "?") + ":" + String(st.st_ino)
}

/// The hinted paths with everything below them, locally and in the DB, plus any ancestor the DB does not know yet
/// (so its mkdir is planned). A hinted path that cannot be read is left out on both sides (kept as it is); a dir
/// that cannot be listed comes back with `readError`, so nothing below it is removed. Throws when the job folder is
/// gone by the end (an ejected volume makes every hinted path look deleted).
func delta(_ scanner: Scanner, _ db: StateDB, _ paths: Set<String>,
           progress: (Int, String) -> Void = { _, _ in }) throws -> ([LocalEntry], [Item]) {
    var local: [String: LocalEntry] = [:], base: [String: Item] = [:]
    var throttle = ProgressThrottle()
    for p in paths.map(normalizedPath) where !p.isEmpty {
        let found: LocalEntry?
        do { found = try scanner.refresh(p) } catch { continue }
        if var e = found {
            if e.kind == .dir && !e.excluded {
                let offset = local.count
                do {
                    for c in try scanner.scan(p, progress: { count, path in
                        if throttle.ready() { progress(offset + count, path) }
                    }) { local[c.relPath] = c }
                }
                catch { e.readError = Scanner.issueKind(error) }
            }
            local[p] = e
        }
        if throttle.ready() { progress(local.count, p) }
        for i in (try? db.items(under: p)) ?? [] { base[i.path] = i }
        var a = parentPath(p)
        while !a.isEmpty && local[a] == nil && (try? db.item(a)) == nil {
            if let e = try? scanner.refresh(a) { local[a] = e }
            a = parentPath(a)
        }
    }
    guard rootIdentity(scanner.root) != nil else { throw EngineError("job folder \(scanner.root.path) is missing") }
    progress(local.count, local.keys.first ?? "")
    return (Array(local.values), Array(base.values))
}

// MARK: - Compare and rebuild (sections 5.7, 5.8)

public struct Comparison: Sendable, Equatable {
    /// Top-most paths only: a dir only on one side stands for its content.
    public var onlyOnMac: [String] = []
    public var onlyOnNAS: [String] = []
    public var different: [String] = []
    /// Same path, same content.
    public var matched: [String] = []
    var matchedPairs: [(LocalEntry, RemoteNode, md4: String)] = []
    var differentNodes: [RemoteNode] = []
    var onlyOnNASNodes: [RemoteNode] = []
    /// NAS items below `onlyOnNAS`, those included.
    var onlyOnNASCount = 0
    var nasNodes: [RemoteNode] = []
    var hiddenNASNodes: [RemoteNode] = []

    public static func == (a: Comparison, b: Comparison) -> Bool {
        (a.onlyOnMac, a.onlyOnNAS, a.different, a.matched) == (b.onlyOnMac, b.onlyOnNAS, b.different, b.matched)
    }
}

/// Scans the disk and lists the NAS job folder once each, matches by path + size + mtime and hashes only what
/// still differs (or has no NAS mtime). Excluded paths are ignored on both sides; NAS items at a local symlink or
/// excluded path, or below a local dir that cannot be listed, are left out (never "only on NAS"). Throws when the
/// job folder cannot be listed.
public func compare(job: JobConfig, remote: any RemoteStore,
                    progress: @Sendable (JobStatus.Phase) async -> Void = { _ in },
                    report: @Sendable @escaping (ExecEvent) async -> Void = { _ in }) async throws -> Comparison {
    let exclusions = Exclusions(job: job)
    await progress(.scanningMac)
    let (events, sink) = AsyncStream.makeStream(of: ExecEvent.self)
    let consumer = Task { for await event in events { await report(event) } }
    let scan: [LocalEntry]
    do {
        let task = Task.detached(priority: .utility) {
            try Scanner(root: job.localRoot, exclusions: exclusions).scan { count, path in
                sink.yield(.progress(phase: .scanningMac, count: count, path: path, differences: 0, bytes: 0))
            }
        }
        scan = try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
        sink.finish()
        await consumer.value
    } catch {
        sink.finish()
        await consumer.value
        throw error
    }
    let skipped = Set(scan.filter { $0.excluded || $0.kind == .symlink }.map(\.relPath))
    let hidden = skipped.union(scan.filter { $0.readError != nil }.map(\.relPath))
    await progress(.listingNAS)
    let allNAS = try await remote.listRecursive("") { count, path in
        await report(.progress(phase: .listingNAS, count: count, path: path, differences: 0, bytes: 0))
    }
    await progress(.comparingNAS)
    let nas = allNAS.filter {
        !$0.path.isEmpty && !exclusions.isExcluded($0.path, isDir: $0.isDir) && !skipped.contains($0.path)
            && !hasAncestor($0.path, in: hidden)
    }
    let local = scan.filter { !$0.excluded && $0.kind != .symlink }
    let nasBy = Dictionary(nas.map { ($0.path, $0) }, uniquingKeysWith: { a, _ in a })
    let localBy = Dictionary(local.map { ($0.relPath, $0) }, uniquingKeysWith: { a, _ in a })
    var c = Comparison()
    c.nasNodes = nas
    let visible = Set(nas.map(\.path))
    c.hiddenNASNodes = allNAS.filter { !$0.path.isEmpty && !visible.contains($0.path) }
    let macOnly = Set(localBy.keys).subtracting(nasBy.keys), nasOnly = Set(nasBy.keys).subtracting(localBy.keys)
    c.onlyOnMac = macOnly.filter { !hasAncestor($0, in: macOnly) }.sorted()
    c.onlyOnNAS = nasOnly.filter { !hasAncestor($0, in: nasOnly) }.sorted()
    c.onlyOnNASNodes = c.onlyOnNAS.compactMap { nasBy[$0] }
    c.onlyOnNASCount = nasOnly.count
    var compared = 0, throttle = ProgressThrottle()
    for e in local.sorted(by: { $0.relPath < $1.relPath }) {
        try Task.checkCancellation()
        compared += 1
        if throttle.ready() {
            await report(.progress(phase: .comparingNAS, count: compared, path: e.relPath,
                                   differences: c.different.count + macOnly.count + nasOnly.count, bytes: 0))
        }
        guard let n = nasBy[e.relPath] else { continue }
        var same = (e.kind == .dir) == n.isDir
        var hash = n.md4
        if same && !n.isDir {
            same = e.size == n.size
            if same, n.mtime.map({ $0 != UInt64(max(e.mtimeNs / 1_000_000_000, 0)) }) ?? true {
                // A local file that cannot be hashed is never "the same" (the NAS may send no hash either).
                let h = try? md4(fileURL: job.localRoot.appendingPathComponent(e.relPath))
                hash = h ?? ""
                same = h != nil && h == n.md4
            }
        }
        if same {
            c.matched.append(e.relPath)
            c.matchedPairs.append((e, n, hash))
        } else {
            c.different.append(e.relPath)
            c.differentNodes.append(n)
        }
    }
    await report(.progress(phase: .comparingNAS, count: local.count + nasOnly.count, path: "",
                           differences: c.different.count + macOnly.count + nasOnly.count, bytes: 0))
    return c
}

/// Rebuilds a lost DB ("Le Mac fait foi"): matched items become synced with the NAS ids, different ones pending
/// (uploaded on top of the NAS version by the next run), and what is only on the NAS is removed, through the
/// deletion threshold. What is only on the Mac is uploaded by the next run.
public func rebuild(job: JobConfig, db: StateDB, executor: Executor, remote: any RemoteStore,
                    confirm: @Sendable (Plan) async -> Bool) async throws -> (Comparison, Executor.Outcome) {
    let c = try await compare(job: job, remote: remote)
    try db.transaction {
        try db.deleteTree("")
        try seed(db, c)
    }
    let removes = c.onlyOnNASNodes.map {
        Action.remove(Item(path: $0.path, kind: $0.isDir ? .dir : .file, fileId: $0.fileId, syncId: $0.syncId, state: .synced))
    }
    let plan = Plan(actions: removes, destructive: c.onlyOnNASCount, threshold: max(job.deletionThreshold - recentDestructive(db), 0))
    let outcome = await executor.run(plan, confirm: confirm)
    if outcome != .declined { logDestructive(db, plan) }
    return (c, outcome)
}

/// Seed matched versions and differences before planning; include every child of a replaced NAS directory so its
/// deletion is counted. Mirror mode also tracks NAS-only items; excluded copies force confirmation on parent removal.
func seed(_ db: StateDB, _ c: Comparison, mirror: Bool = false) throws {
    try db.transaction {
        for (e, n, hash) in c.matchedPairs {
            try db.upsert(Item(path: e.relPath, kind: e.kind, inode: e.inode, size: e.size, mtimeNs: e.mtimeNs,
                               md4: n.isDir ? nil : hash, fileId: n.fileId, syncId: n.syncId, state: .synced))
        }
        for n in c.differentNodes {
            try db.upsert(Item(path: n.path, kind: n.isDir ? .dir : .file, fileId: n.fileId, syncId: n.syncId,
                               state: .pending, issueMsg: "differs from the NAS (rebuild)"))
        }
        let known = Set(c.matched + c.different)
        let replacedDirs = Set(c.differentNodes.filter(\.isDir).map(\.path))
        for n in c.nasNodes where !known.contains(n.path) && (mirror || hasAncestor(n.path, in: replacedDirs)) {
            try db.upsert(Item(path: n.path, kind: n.isDir ? .dir : .file, fileId: n.fileId, syncId: n.syncId,
                               state: .synced))
        }
        // Hidden children make a parent removal an unknown-size deletion: the planner always asks.
        for n in c.hiddenNASNodes {
            try db.upsert(Item(path: n.path, kind: n.isDir ? .dir : .file, fileId: n.fileId, syncId: n.syncId,
                               state: .excluded, issueMsg: "excluded"))
        }
    }
}
