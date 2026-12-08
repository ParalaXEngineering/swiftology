import Foundation
import SwiftologyEngine
import SprotoKit
import Testing
@testable import Swiftology

// Offline and fast: no real Keychain calls (JSON helpers and injected Security calls only),
// no network (login goes through injected closures).

let session = SessionConfig(host: "nas.local", user: "marc", session: "sid", serverId: "srv", certSha256: "AA:BB",
                            deviceUuid: "dev", restoreId: "rid")

func tempDir() -> URL {
    let url = FileManager.default.temporaryDirectory.appending(path: "relais-tests-\(UUID().uuidString)")
    try! FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

@Test func sessionJSONRoundTrip() throws {
    let data = try Keychain.encode(session)
    #expect(Keychain.decode(data) == session)
    // Same keys as the spike's Keychain item.
    let keys = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any]).keys
    #expect(Set(keys) == ["host", "user", "session", "server_id", "cert_sha256", "device_uuid", "restore_id"])
    #expect(Keychain.decode(Data("nope".utf8)) == nil)
}

@Test func jobsPersistAcrossLaunches() throws {
    let dir = tempDir()
    let job = JobConfig(id: "job-1", localRoot: URL(filePath: "/tmp/Été", directoryHint: .isDirectory), viewId: 4,
                        remoteRoot: "/test/relais", exclusions: ["*.tmp"], downloadICloudFiles: false, deletionThreshold: 50)
    let model = AppModel(supportDir: dir, session: nil)
    try model.addJob(job)
    #expect(FileManager.default.fileExists(atPath: dir.appending(path: "jobs.json").path))
    #expect(AppModel(supportDir: dir, session: nil).jobs == [job])
}

@Test func threeStoppedJobsCanBeSelectedAndEditedIndependently() throws {
    let dir = tempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let model = AppModel(supportDir: dir, session: session)
    for name in ["ParalaX", "ESD", "Alex"] {
        try model.addJob(JobConfig(id: name, localRoot: dir.appending(path: name), viewId: 4,
                                  remoteRoot: "/test/\(name)", firstSyncPolicy: .mirrorMac, enabled: false))
    }
    #expect(model.statuses.isEmpty)
    #expect(!FileManager.default.fileExists(atPath: dir.appending(path: "jobs").path))
    model.selectedJobID = "ESD"
    #expect(model.job?.id == "ESD")
    model.editJob { $0.backupGit = true; $0.exclusions = ["custom-build/"] }
    let loaded = AppModel(supportDir: dir, session: nil)
    #expect(loaded.jobs.count == 3)
    #expect(loaded.jobs.first { $0.id == "ESD" }?.backupGit == true)
    #expect(loaded.jobs.first { $0.id == "ParalaX" }?.backupGit == false)
}

@Test func duplicateAndOverlappingJobsAreRejectedWithoutChangingSavedJobs() throws {
    let dir = tempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let model = AppModel(supportDir: dir, session: nil)
    let a = JobConfig(id: "a", localRoot: dir.appending(path: "a"), viewId: 4, remoteRoot: "/test/a", enabled: false)
    try model.addJob(a)
    for b in [a,
              JobConfig(id: "b", localRoot: dir.appending(path: "a/child"), viewId: 4, remoteRoot: "/test/b"),
              JobConfig(id: "c", localRoot: dir.appending(path: "c"), viewId: 4, remoteRoot: "/test/a/child")] {
        #expect(throws: EngineError.self) { try model.addJob(b) }
    }
    #expect(model.jobs == [a])
    #expect(AppModel(supportDir: dir, session: nil).jobs == [a])
    try JSONEncoder().encode([a, a]).write(to: model.jobsURL)
    let invalid = AppModel(supportDir: dir, session: nil)
    #expect(invalid.jobs.isEmpty && invalid.error != nil)
}

@Test func confirmationsAreQueuedAndCancellationDoesNotHang() async throws {
    let dir = tempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let model = AppModel(supportDir: dir, session: nil)
    for name in ["a", "b"] {
        try model.addJob(JobConfig(id: name, localRoot: dir.appending(path: name), viewId: 4, remoteRoot: "/test/\(name)"))
    }
    let plan = Plan(actions: [], destructive: 2, threshold: 1)
    let a = Task { await model.askConfirmation("a", plan) }
    let b = Task { await model.askConfirmation("b", plan) }
    for _ in 0..<100 where model.confirmations.count < 2 { try await Task.sleep(for: .milliseconds(10)) }
    #expect(model.confirmations.count == 2)
    a.cancel()
    #expect(await a.value == false)
    #expect(model.pending?.jobId == "b")
    model.answerConfirmation(true)
    #expect(await b.value == true)
    #expect(model.pending == nil)
}

@Test func journalTailBecomesActivityRows() throws {
    let now = try Date("2026-10-09T12:00:00Z", strategy: .iso8601)
    let lines = [
        #"{"ts":"2026-10-08T09:00:00Z","action":"upload","path":"old.txt","result":"ok"}"#,
        #"{"ts":"2026-10-09T11:00:00Z","action":"remove","path":"Projets/Gerber.zip","result":"ok"}"#,
        #"{"ts":"2026-10-09T11:50:00Z","action":"remove","path":"Projets/back.txt","result":"skipped: back locally"}"#,
        "not json",
        #"{"ts":"2026-10-09T11:57:00Z","action":"rename","path":"a.txt","to":"Projets/Alim/b.txt","result":"ok"}"#,
        #"{"ts":"2026-10-09T11:59:30Z","action":"upload","path":"Projets/Alim/PCB.PcbDoc","result":"ok"}"#,
    ]
    let file = tempDir().appending(path: "journal.jsonl")
    try (lines.joined(separator: "\n") + "\n").write(to: file, atomically: true, encoding: .utf8)
    let rows = activityRows(journal: tailLines(file, count: 50), rootName: "Documents", now: now)
    #expect(rows.map(\.name) == ["PCB.PcbDoc", "b.txt", "Gerber.zip", "old.txt"])
    #expect(rows.map(\.folder) == ["Documents › Projets › Alim", "Documents › Projets › Alim", "Documents › Projets", "Documents"])
    #expect(rows.map(\.symbol) == ["arrow.up", "arrow.up", "trash", "arrow.up"])
    #expect(rows.map(\.when) == ["à l’instant", "il y a 3 min", "il y a 1 h", "hier"])
    #expect(activityRows(journal: tailLines(file, count: 50), rootName: "D", now: now, limit: 2).count == 2)
    // A tail cut in the middle of a line drops the partial line.
    #expect(tailLines(file, count: 50, maxBytes: 100).allSatisfy { $0.hasPrefix("{") })
}

@Test func relativeTimes() throws {
    let now = try Date("2026-10-09T12:00:00Z", strategy: .iso8601)
    #expect(relativeTime(now.addingTimeInterval(-5), now: now) == "à l’instant")
    #expect(relativeTime(now.addingTimeInterval(-125), now: now) == "il y a 2 min")
    #expect(relativeTime(now.addingTimeInterval(-10 * 86_400), now: now, locale: Locale(identifier: "fr_FR")).contains("sept."))
}

@Test func issueKindLabels() {
    #expect(issueLabel("permission") == "Accès refusé")
    #expect(issueLabel("icloud") == "Téléchargement iCloud impossible")
    #expect(issueLabel("server") == "Erreur du NAS")
    #expect(issueLabel("read") == "Lecture impossible")
    #expect(issueLabel("something-new") == "something-new")
    #expect(issueSummary(["server": 1, "permission": 3, "read": 1]) == "Accès refusé : 3 · Lecture impossible : 1 · Erreur du NAS : 1")
    #expect(planReasonText("job folder replaced")?.hasPrefix("Le dossier de la sauvegarde a été remplacé") == true)
    #expect(planReasonText("declined earlier") == "Des suppressions refusées attendent encore.")
    #expect(planReasonText(nil) == nil)
}

@Test func ignoringSeveralIssuesSavesAllExclusionsAtOnce() throws {
    let dir = tempDir()
    let model = AppModel(supportDir: dir, session: nil)
    try model.addJob(JobConfig(id: "job-1", localRoot: URL(filePath: "/tmp/x", directoryHint: .isDirectory), viewId: 4,
                               remoteRoot: "/test/relais", exclusions: ["*.tmp"], downloadICloudFiles: false,
                               deletionThreshold: 50))
    model.ignore([IssueRow(path: "a/b.txt", isDir: false, kind: "", message: "", attempts: 1),
                  IssueRow(path: "build", isDir: true, kind: "", message: "", attempts: 1)])
    #expect(AppModel(supportDir: dir, session: nil).jobs.first?.exclusions == ["*.tmp", "a/b.txt", "build/"])
}

@Test func menuBarSymbols() {
    #expect(menuBarSymbol(.idle) == "checkmark.icloud")
    #expect(menuBarSymbol(.idle, issues: 2) == "exclamationmark.icloud")
    #expect(menuBarSymbol(.syncing) == "arrow.triangle.2.circlepath.icloud")
    #expect(menuBarSymbol(.paused) == "pause.circle")
    #expect(menuBarSymbol(.needsLogin) == "exclamationmark.icloud")
    #expect(menuBarSymbol(.needsConfirmation) == "exclamationmark.icloud")
    #expect(menuBarSymbol(.offline) == "icloud.slash")
    #expect(menuBarSymbol(.rootMissing) == "icloud.slash")
    #expect(menuBarSymbol(nil) == "icloud")
}

@Test func statusLabelsDescribeAnalysisAndOperations() {
    var s = JobStatus()
    s.state = .scanning
    let phases: [(JobStatus.Phase, String)] = [
        (.protectingICloud, "Vérification des exclusions iCloud…"),
        (.scanningMac, "Analyse du dossier Mac…"),
        (.listingNAS, "Lecture des dossiers du NAS…"),
        (.comparingNAS, "Comparaison du Mac et du NAS…"),
        (.planning, "Préparation des opérations…"),
        (.preparingNAS, "Vérification de la destination NAS…")
    ]
    for (phase, label) in phases {
        s.phase = phase
        #expect(statusLine(s) == label)
    }
    s.state = .syncing
    s.queued = 3
    let operations = [
        "upload": "Envoi vers le NAS…", "download": "Téléchargement depuis iCloud…",
        "remove": "Suppression sur le NAS…", "mkdir": "Création d’un dossier sur le NAS…",
        "rename": "Déplacement sur le NAS…", "forget": "Mise à jour de l’état local…"
    ]
    for (action, label) in operations {
        s.currentAction = action
        #expect(statusLine(s) == label)
    }
    s.currentAction = nil
    #expect(statusLine(s) == "Traitement de la sauvegarde…")
    s.queued = 0
    #expect(statusLine(s) == "Finalisation de la sauvegarde…")
}

/// A model whose login closures answer from `results` in order (no network, no Keychain). The probe returns
/// `fingerprints` in order (the last one repeats). `sent()` lists the OTP of each credential send, with the fingerprint
/// it was pinned to.
func loginModel(_ results: [Result<SessionConfig, SprotoError>], fingerprints: [String] = ["AA:BB"],
                session existing: SessionConfig? = nil)
    -> (AppModel, saved: () -> [SessionConfig], sent: () -> [String])
{
    let model = AppModel(supportDir: tempDir(), session: existing)
    let queue = LockedQueue(results), fps = LockedQueue(fingerprints.map { Result<String, SprotoError>.success($0) })
    model.driveFingerprint = { _ in try fps.next(nil, keepLast: true).get() }
    model.driveLogin = { _, _, _, otp, fp in try queue.next("\(otp ?? "-")@\(fp)").get() }
    model.driveServerInfo = { _, _ in ServerInfo(packageVersion: "4.0.3-17892", dsm: "7.4") }
    var saved: [SessionConfig] = []
    model.saveSession = { saved.append($0) }
    return (model, { saved }, { queue.log.compactMap { $0 } })
}

nonisolated final class LockedQueue<T>: @unchecked Sendable {
    private var results: [Result<T, SprotoError>]
    private(set) var log: [String?] = []
    private let lock = NSLock()
    init(_ results: [Result<T, SprotoError>]) { self.results = results }
    func next(_ entry: String?, keepLast: Bool = false) -> Result<T, SprotoError> {
        lock.withLock {
            log.append(entry)
            return keepLast && results.count == 1 ? results[0] : results.removeFirst()
        }
    }
}

@Test func loginSuccessAsksToTrustTheCertificate() async {
    let (model, saved, sent) = loginModel([.success(session)])
    #expect(model.loginState == .idle)
    await model.login(host: " nas.local ", user: "marc", password: "pw", otp: nil)
    #expect(model.loginState == .acceptCertificate(fingerprint: "AA:BB", previous: nil))
    #expect(sent().isEmpty)  // no password sent before the user trusts the certificate
    #expect(model.session == nil && saved().isEmpty)
    await model.acceptCertificate()
    #expect(sent() == ["-@AA:BB"])  // then sent over a connection pinned to it
    #expect(model.loginState == .done)
    #expect(model.session == session && saved() == [session])
    #expect(model.serverInfo == ServerInfo(packageVersion: "4.0.3-17892", dsm: "7.4"))
}

@Test func loginWithOTP() async {
    let (model, saved, sent) = loginModel([.failure(.otpRequired), .success(session)])
    await model.login(host: "nas.local", user: "marc", password: "pw", otp: nil)
    await model.acceptCertificate()
    #expect(model.loginState == .otpRequired)
    // The fingerprint accepted a moment ago is not asked again.
    await model.login(host: "nas.local", user: "marc", password: "pw", otp: "123456")
    #expect(model.loginState == .done && saved() == [session])
    #expect(sent() == ["-@AA:BB", "123456@AA:BB"])
}

@Test func certificateChangeIsShownAndSameCertificateIsTrusted() async {
    let (model, saved, sent) = loginModel([.success(session)], fingerprints: ["CC:DD", "AA:BB"], session: session)
    await model.login(host: "nas.local", user: "marc", password: "pw", otp: nil)
    #expect(model.loginState == .acceptCertificate(fingerprint: "CC:DD", previous: "AA:BB"))
    model.resetLogin()
    #expect(model.session == session && saved().isEmpty && sent().isEmpty)
    // The fingerprint already trusted for this host: logged in without asking.
    await model.login(host: "nas.local", user: "marc", password: "pw", otp: nil)
    #expect(model.loginState == .done && saved() == [session] && sent() == ["-@AA:BB"])

    let (failing, _, _) = loginModel([.failure(.certificateChanged(expected: "AA", got: "BB"))], session: session)
    await failing.login(host: "nas.local", user: "marc", password: "pw", otp: "1")
    #expect(failing.loginState == .failed(message: "Le certificat du NAS a changé pendant la connexion.", code: nil))
}

@Test func serverErrorCodesMapToFrench() async {
    var known = session
    known.host = "h"
    let (model, _, _) = loginModel([.failure(.server(code: 0x5001, reason: "client version too low")),
                                    .failure(.server(code: 0x1008, reason: "")), .failure(.server(code: 0x9999, reason: "x"))],
                                   session: known)
    await model.login(host: "h", user: "u", password: "p", otp: nil)
    #expect(model.loginState == .failed(message: "Le NAS refuse cette version du client Drive (4.0.3-17892).",
                                        code: "0x5001 · client version too low"))
    await model.login(host: "h", user: "u", password: "p", otp: "000000")
    #expect(model.loginState == .failed(message: "Code de vérification incorrect ou expiré.", code: "0x1008"))
    await model.login(host: "h", user: "u", password: "p", otp: nil)
    #expect(model.loginState == .failed(message: "Le NAS a refusé la connexion.", code: "0x9999 · x"))
}

@Test func nasPathBuilding() {
    #expect(remoteRoot("/") == "/")
    #expect(remoteRoot("test/relais/") == "/test/relais")
    #expect(NASBrowser.childPath("/", "test") == "/test")
    #expect(NASBrowser.childPath("/test", "relais-job") == "/test/relais-job")
    let nfd = "/test/Re\u{0301}sume\u{0301}"  // "Résumé" decomposed, as Finder may give it
    #expect(Array(remoteRoot(nfd).unicodeScalars) == Array("/test/R\u{00E9}sum\u{00E9}".unicodeScalars))
    #expect(NASBrowser.Folder(viewId: 4, path: "/test", name: "test").id == "4:/test")
}

@Test func ignoreMatchesExactlyThatPath() {
    let ex = Exclusions([exactExclusion("Projets/b[1]*.txt", isDir: false), exactExclusion("Projets/build", isDir: true)])
    #expect(ex.isExcluded("Projets/b[1]*.txt", isDir: false))
    #expect(!ex.isExcluded("Projets/b1x.txt", isDir: false))
    #expect(ex.isExcluded("Projets/build/out.o", isDir: false))
    #expect(!ex.isExcluded("Autres/build/out.o", isDir: false))
}

@Test func fingerprintIsGroupedInPairs() {
    #expect(fingerprintPairs("ab:cd:ef:01") == "AB CD EF 01")
    #expect(fingerprintPairs("abcde") == "AB CD E")
}

@Test func journalLinesDecodeAndSkipJunk() {
    let rows = journalRows([
        #"{"ts":"2026-10-11T10:52:07Z","action":"remove","path":"a.pdf","result":"ok","size":3}"#,
        "not json",
        #"{"ts":"2026-10-12T18:16:24Z","action":"rename","path":"x","to":"y","result":"already done on the NAS"}"#,
    ])
    #expect(rows.map(\.line.action) == ["remove", "rename"])
    #expect(rows.map(\.id) == [0, 2])
    #expect(rows[0].date == Date(timeIntervalSince1970: 1_791_715_927))
    #expect(journalAction("upload").label == "Envoi")
}
