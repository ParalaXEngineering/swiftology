import AppKit
import Foundation
import Observation
import SwiftologyEngine
import ServiceManagement
import SprotoKit

nonisolated struct ServerInfo: Codable, Equatable {
    var packageVersion: String
    var dsm: String
    /// Retention, when query_server_info sends it (unverified keys); the restore window hides the line otherwise.
    var keepVersions: UInt64? = nil
    var keepDays: UInt64? = nil
}

enum LoginState: Equatable {
    case idle, connecting, otpRequired
    /// Trust on first use: `previous` is the fingerprint saved for this host when it changed.
    case acceptCertificate(fingerprint: String, previous: String?)
    case done
    case failed(message: String, code: String?)
}

struct PendingConfirmation {
    let jobId: String
    let plan: Plan
    let continuation: CheckedContinuation<Bool, Never>
}

nonisolated struct IssueRow: Identifiable, Equatable {
    var id: String { path }
    let path: String
    let isDir: Bool
    let kind: String
    let message: String
    let attempts: Int
    var name: String { path.split(separator: "/").last.map(String.init) ?? path }
    var folder: String { path.split(separator: "/").dropLast().joined(separator: " › ") }
}

/// The app state: session, jobs, one JobRunner per job, and what the windows show.
@MainActor @Observable final class AppModel {
    static let defaultSupportDir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appending(path: "Swiftology", directoryHint: .isDirectory)

    let supportDir: URL
    private(set) var session: SessionConfig?
    private(set) var serverInfo: ServerInfo?
    private(set) var jobs: [JobConfig] = []
    private(set) var statuses: [String: JobStatus] = [:]
    private(set) var activity: [ActivityRow] = []
    private(set) var issues: [IssueRow] = []
    private(set) var syncedFiles: Int?
    private(set) var lastFullScan: Date?
    private(set) var confirmations: [PendingConfirmation] = []
    var pending: PendingConfirmation? { confirmations.first }
    var selectedJobID: String? {
        didSet {
            activity = []; issues = []; syncedFiles = nil; lastFullScan = nil
            refreshActivity(); refreshIssues(); refreshCounts()
        }
    }
    private(set) var loginState = LoginState.idle
    var error: String?
    /// Set by a swiftology://restore URL; the restore window opens on it.
    var restoreRequest: RestoreRequest?

    // Test seams (closures, not protocols): the real calls reach the NAS.
    /// The certificate fingerprint, read before any credential is sent.
    @ObservationIgnored var driveFingerprint: @Sendable (String) async throws -> String = Drive.fingerprint
    @ObservationIgnored var driveLogin: @Sendable (String, String, String, String?, String) async throws -> SessionConfig = {
        try await Drive.login(host: $0, user: $1, password: $2, otp: $3, fingerprint: $4)
    }
    @ObservationIgnored var driveServerInfo: @Sendable (String, String) async throws -> ServerInfo = { host, fp in
        let v = try await Drive.queryServerInfo(host: host, fingerprint: fp)
        func text(_ k: String) -> String { v[k]?.string ?? v[k]?.int.map { String($0) } ?? "?" }
        return ServerInfo(packageVersion: text("package_version"), dsm: text("dsm"), keepVersions: v["keep_versions"]?.int,
                          keepDays: v["keep_days"]?.int)
    }
    @ObservationIgnored var saveSession: @MainActor (SessionConfig) throws -> Void = Keychain.save
    @ObservationIgnored var deleteSession: @MainActor () throws -> Void = Keychain.delete
    /// The restore window's NAS calls.
    @ObservationIgnored var restoreRemote: @MainActor (SessionConfig, JobConfig) -> RestoreRemote = {
        .live(session: $0, viewId: $1.viewId)
    }
    /// Treats every job folder as in iCloud Drive (the demo's folder is not).
    @ObservationIgnored var forceICloud = false
    /// The NAS of each runner; an init argument because init starts the runners.
    @ObservationIgnored private let makeRemote: @Sendable (SessionConfig, JobConfig) -> any RemoteStore

    @ObservationIgnored private var running: [String: (runner: JobRunner, db: StateDB, task: Task<Void, Never>,
                                                        consumer: Task<Void, Never>)] = [:]
    /// The last runner stop/start operation: the next one waits for it (see `serially`).
    @ObservationIgnored private var lifecycle: Task<Void, Never>?
    @ObservationIgnored private var activityRefreshed = Date.distantPast
    @ObservationIgnored private var pendingLogin: (creds: Credentials, fingerprint: String)?
    /// A fingerprint the user trusted during this login (the OTP step logs in again without asking).
    @ObservationIgnored private var accepted: (host: String, fingerprint: String)?

    init(supportDir: URL = AppModel.defaultSupportDir, session: SessionConfig?,
         remote: @escaping @Sendable (SessionConfig, JobConfig) -> any RemoteStore = {
             DriveRemote(session: $0, viewId: $1.viewId, remoteRoot: $1.remoteRoot)
         }) {
        self.supportDir = supportDir
        self.session = session
        makeRemote = remote
        if FileManager.default.fileExists(atPath: jobsURL.path) {
            do {
                let loaded = try JSONDecoder().decode([JobConfig].self, from: Data(contentsOf: jobsURL))
                try validateJobs(loaded)
                jobs = loaded
            } catch { self.error = String(localized: "Sauvegardes non démarrées : \(String(describing: error))") }
        }
        serverInfo = try? JSONDecoder().decode(ServerInfo.self, from: Data(contentsOf: serverInfoURL))
        startAll()
    }

    var jobsURL: URL { supportDir.appending(path: "jobs.json") }
    private var serverInfoURL: URL { supportDir.appending(path: "server.json") }
    func stateDir(_ id: String) -> URL { supportDir.appending(path: "jobs/\(id)", directoryHint: .isDirectory) }

    var job: JobConfig? { jobs.first { $0.id == selectedJobID } ?? jobs.first }
    var status: JobStatus? { job.flatMap { statuses[$0.id] } }

    var menuSymbol: String {
        guard session != nil else { return "exclamationmark.icloud" }
        let all = Array(statuses.values)
        if pending != nil || all.contains(where: { !$0.guardFailures.isEmpty || $0.problem != nil || !$0.issues.isEmpty
            || [.needsLogin, .needsConfirmation, .blocked].contains($0.state) }) { return "exclamationmark.icloud" }
        let state = [JobStatus.State.offline, .rootMissing, .syncing, .scanning, .paused, .idle]
            .first { state in all.contains { $0.state == state } }
        return menuBarSymbol(state)
    }

    // MARK: jobs

    private func saveJobs(_ value: [JobConfig]) throws {
        try FileManager.default.createDirectory(at: supportDir, withIntermediateDirectories: true)
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        try enc.encode(value).write(to: jobsURL, options: .atomic)
    }

    private func validateJobs(_ value: [JobConfig]) throws {
        var previous: [JobConfig] = []
        for job in value {
            try job.validate()
            guard !previous.contains(where: { $0.id == job.id || $0.overlaps(job) }) else {
                throw EngineError(String(localized: "Deux sauvegardes partagent un identifiant, un dossier du Mac ou une destination NAS."))
            }
            previous.append(job)
        }
    }

    func addJob(_ job: JobConfig) throws {
        let value = jobs + [job]
        try validateJobs(value)
        try saveJobs(value)
        jobs = value
        selectedJobID = job.id
        start(job)
    }

    /// Saves a changed job and restarts its runner (a JobRunner's config is fixed).
    func updateJob(_ job: JobConfig) throws {
        guard let i = jobs.firstIndex(where: { $0.id == job.id }) else { return }
        var value = jobs
        value[i] = job
        try validateJobs(value)
        try saveJobs(value)
        jobs = value
        let id = job.id
        // The latest saved config, not `job`: an earlier queued restart may run after a later save.
        serially {
            await self.stop(id)
            if let j = self.jobs.first(where: { $0.id == id }) { self.start(j) }
        }
    }

    /// Removes the job config and its local state. Never touches the NAS.
    func removeJob(_ id: String) async {
        error = nil
        await serially {
            await self.stop(id)
            let value = self.jobs.filter { $0.id != id }
            do { try self.saveJobs(value) } catch { self.error = error.localizedDescription; return }
            self.jobs = value
            try? FileManager.default.removeItem(at: self.stateDir(id))
            self.activity = []
            self.issues = []
            self.selectedJobID = self.jobs.first?.id
        }.value
    }

    // MARK: runners

    private func startAll() { for j in jobs { start(j) } }

    /// Runs runner stops and starts one after another, so two JobRunners never share a job's state.sqlite,
    /// journal and NAS folder (stop() awaits the old runner's end).
    @discardableResult private func serially(_ op: @escaping @MainActor () async -> Void) -> Task<Void, Never> {
        let previous = lifecycle
        let task = Task { await previous?.value; await op() }
        lifecycle = task
        return task
    }

    private func start(_ job: JobConfig) {
        guard job.enabled, let session, running[job.id] == nil else { return }
        let dir = stateDir(job.id), id = job.id
        let db: StateDB
        do { db = try StateDB(url: dir.appending(path: "state.sqlite")) } catch {
            self.error = String(localized: "Base d’état illisible : \(String(describing: error))")
            return
        }
        let runner = JobRunner(job: job, db: db, remote: makeRemote(session, job),
                               journal: dir.appending(path: "journal.jsonl"),
                               confirm: { [weak self] plan in await self?.askConfirmation(id, plan) ?? false })
        let consumer = Task { [weak self] in
            // Buffered statuses still arrive after a cancel: drop them, stop() has cleared this job.
            for await s in runner.statusUpdates where !Task.isCancelled { self?.update(id, s) }
        }
        running[id] = (runner, db, Task { await runner.start() }, consumer)
        refreshActivity()
        refreshIssues()
        refreshCounts()
    }

    private func stop(_ id: String) async {
        guard let r = running.removeValue(forKey: id) else { return }
        cancelConfirmation(id)
        r.consumer.cancel()
        r.task.cancel()
        await r.task.value
        statuses[id] = nil
    }

    private func restartAll() {
        serially {
            for id in Array(self.running.keys) { await self.stop(id) }
            self.startAll()
        }
    }

    private func update(_ id: String, _ s: JobStatus) {
        let old = statuses[id]
        statuses[id] = s
        guard id == job?.id else { return }
        // lastSuccess changes on every finished upload: at most one journal read per second for those.
        if old?.state != s.state || (old?.lastSuccess != s.lastSuccess && Date.now.timeIntervalSince(activityRefreshed) > 1) {
            refreshActivity()
        }
        if old?.issues != s.issues { refreshIssues() }
        if s.state == .idle && old?.state != .idle { refreshCounts() }
    }

    func togglePause() {
        guard let id = job?.id else { return }
        if status(for: id)?.state == .paused { resume(id) } else { pause(id) }
    }

    func status(for id: String) -> JobStatus? { statuses[id] }

    func pause(_ id: String) {
        guard let runner = running[id]?.runner else { return }
        Task { await runner.pause() }
    }

    func resume(_ id: String) {
        guard let runner = running[id]?.runner else { return }
        Task { await runner.resume() }
    }

    func retryNow(_ id: String) {
        guard let runner = running[id]?.runner else { return }
        Task { await runner.retryNow() }
    }

    func start(_ id: String) {
        guard var job = jobs.first(where: { $0.id == id }) else { return }
        job.enabled = true
        error = nil
        do { try updateJob(job) } catch { self.error = error.localizedDescription }
    }

    func isInICloud(_ url: URL) -> Bool { forceICloud || ICloudGuard.isInICloud(url) }

    func scanRules(_ job: JobConfig) async -> RuleScanResult {
        let inICloud = forceICloud
        let task = Task.detached(priority: .utility) {
            do { return try SwiftologyEngine.scanRules(job: job, inICloud: inICloud ? true : nil) }
            catch {
                var result = RuleScanResult()
                if error is CancellationError { result.cancelled = true }
                else { result.unreadable = [""] }
                return result
            }
        }
        return await withTaskCancellationHandler { await task.value } onCancel: { task.cancel() }
    }

    /// Also re-plans after a declined confirmation (the rescan asks again).
    func retryIssues() {
        guard let id = job?.id else { return }
        retryNow(id)
    }

    // MARK: confirmation (section 5.3)

    func askConfirmation(_ id: String, _ plan: Plan) async -> Bool {
        await withTaskCancellationHandler {
            guard !Task.isCancelled, jobs.contains(where: { $0.id == id && $0.enabled }) else { return false }
            return await withCheckedContinuation { confirmations.append(PendingConfirmation(jobId: id, plan: plan, continuation: $0)) }
        } onCancel: { Task { @MainActor in self.cancelConfirmation(id) } }
    }

    func answerConfirmation(_ ok: Bool) {
        guard let pending else { return }
        answerConfirmation(jobId: pending.jobId, ok: ok)
    }

    func pendingConfirmation(for id: String) -> PendingConfirmation? { confirmations.first { $0.jobId == id } }

    func answerConfirmation(jobId: String, ok: Bool) {
        guard let index = confirmations.firstIndex(where: { $0.jobId == jobId }) else { return }
        confirmations.remove(at: index).continuation.resume(returning: ok)
    }

    private func cancelConfirmation(_ id: String) {
        let removed = confirmations.filter { $0.jobId == id }
        confirmations.removeAll { $0.jobId == id }
        removed.forEach { $0.continuation.resume(returning: false) }
    }

    // MARK: activity, issues, counts

    func refreshActivity() {
        guard let job else { return activity = [] }
        activityRefreshed = .now
        activity = activityRows(journal: tailLines(stateDir(job.id).appending(path: "journal.jsonl"), count: 50),
                                rootName: job.localRoot.lastPathComponent)
    }

    func refreshIssues() {
        guard let job, let db = running[job.id]?.db else { return issues = [] }
        // Off the main actor: the query waits on the StateDB lock the runner holds during a full scan.
        Task {
            let items = await Task.detached(priority: .utility) { (try? db.items(state: .issue)) ?? [] }.value
            guard self.job?.id == job.id, running[job.id]?.db === db else { return }
            issues = items.map {
                IssueRow(path: $0.path, isDir: $0.kind == .dir, kind: issueLabel($0.issueKind ?? "unknown"),
                         message: $0.issueMsg ?? "", attempts: $0.attempts)
            }
        }
    }

    /// ponytail: loads every synced row to count files; add a COUNT query to StateDB if it shows at 100k+ files.
    private func refreshCounts() {
        guard let job, let db = running[job.id]?.db else { return }
        Task {
            let (count, scan) = await Task.detached(priority: .utility) {
                (((try? db.items(state: .synced)) ?? []).count { $0.kind == .file },
                 (try? db.meta("last_full_scan")).flatMap { try? Date($0, strategy: .iso8601) })
            }.value
            guard self.job?.id == job.id, running[job.id]?.db === db else { return }
            (syncedFiles, lastFullScan) = (count, scan)
        }
    }

    /// Ignore issues for good: an exclusion for exactly each path, one restart for all.
    func ignore(_ rows: [IssueRow]) {
        guard var job, !rows.isEmpty else { return }
        error = nil
        job.exclusions += rows.map { exactExclusion($0.path, isDir: $0.isDir) }
        do { try updateJob(job) } catch { self.error = error.localizedDescription }
    }

    /// Edits the selected job (Settings) and restarts its runner if enabled.
    func editJob(_ change: (inout JobConfig) -> Void) {
        guard var job else { return }
        change(&job)
        error = nil
        do { try updateJob(job) } catch { self.error = error.localizedDescription }
    }

    var firstSyncStarted: Bool {
        job.map { FileManager.default.fileExists(atPath: stateDir($0.id).appending(path: "state.sqlite").path) } ?? false
    }

    func revealInFinder(_ issue: IssueRow) {
        guard let job else { return }
        NSWorkspace.shared.activateFileViewerSelecting([job.localRoot.appending(path: issue.path)])
    }

    /// ponytail: the last 500 lines as plain text.
    func journalLines() -> [Substring] {
        guard let job else { return [] }
        return tailLines(stateDir(job.id).appending(path: "journal.jsonl"), count: 5000, maxBytes: 4 << 20)
    }

    // MARK: login

    func login(host: String, user: String, password: String, otp: String?) async {
        let c = Credentials(host: host.trimmingCharacters(in: .whitespacesAndNewlines), user: user, password: password,
                            otp: otp.flatMap { $0.isEmpty ? nil : $0 })
        loginState = .connecting
        do {
            // Fingerprint first: the password only goes over a connection pinned to a certificate the user trusts.
            let fp = try await driveFingerprint(c.host)
            let known = session?.host == c.host ? session?.certSha256 : nil
            if fp == known || (accepted?.host == c.host && accepted?.fingerprint == fp) {
                return await authenticate(c, fp)
            }
            pendingLogin = (c, fp)
            loginState = .acceptCertificate(fingerprint: fp, previous: known)
        } catch {
            fail(error)
        }
    }

    func acceptCertificate() async {
        guard let (c, fp) = pendingLogin else { return }
        pendingLogin = nil
        accepted = (c.host, fp)
        loginState = .connecting
        await authenticate(c, fp)
    }

    private func authenticate(_ c: Credentials, _ fp: String) async {
        let cfg: SessionConfig
        do { cfg = try await driveLogin(c.host, c.user, c.password, c.otp, fp) } catch { return fail(error) }
        let info = try? await driveServerInfo(c.host, fp)
        do { try saveSession(cfg) } catch {
            loginState = .failed(message: String(localized: "Impossible d’enregistrer la session dans le trousseau."),
                                 code: error.localizedDescription)
            return
        }
        session = cfg
        serverInfo = info
        if let info, let data = try? JSONEncoder().encode(info) {
            try? FileManager.default.createDirectory(at: supportDir, withIntermediateDirectories: true)
            try? data.write(to: serverInfoURL, options: .atomic)
        }
        accepted = nil
        loginState = .done
        restartAll()
    }

    private func fail(_ error: Error) {
        if case SprotoError.otpRequired = error { return loginState = .otpRequired }
        let (message, code) = loginErrorMessage(error)
        loginState = .failed(message: message, code: code)
    }

    func resetLogin() {
        pendingLogin = nil
        accepted = nil
        loginState = .idle
    }

    func logout() {
        error = nil
        serially { for id in Array(self.running.keys) { await self.stop(id) } }
        do { try deleteSession() } catch { self.error = error.localizedDescription }
        session = nil
        serverInfo = nil
        try? FileManager.default.removeItem(at: serverInfoURL)
    }

    // MARK: login item

    var loginItemStatus: SMAppService.Status { SMAppService.mainApp.status }

    func setLoginItem(_ on: Bool) {
        error = nil
        do { on ? try SMAppService.mainApp.register() : try SMAppService.mainApp.unregister() } catch {
            self.error = String(localized: "Ouverture à la connexion : \(error.localizedDescription)")
        }
    }
}

private struct Credentials {
    let host, user, password: String
    let otp: String?
}
