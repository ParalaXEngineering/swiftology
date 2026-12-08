import Foundation
import SwiftologyEngine
import Testing
@testable import Swiftology

private nonisolated enum CardScenario: CaseIterable {
    case stopped, mac, nas, comparison, verification, confirmation, icloud, upload, removal, paused, offline, current, problem, login, missing
}

@Test(arguments: CardScenario.allCases)
private func backupCardStates(_ scenario: CardScenario) {
    let now = Date(timeIntervalSince1970: 1_000)
    var job = JobConfig(id: "card", localRoot: URL(filePath: "/source"), viewId: 4, remoteRoot: "/test/card")
    var status = JobStatus(), pending = false
    let expected: (String, BackupCard.Tone, Int, [BackupCard.Action])
    switch scenario {
    case .stopped:
        job.enabled = false
        expected = ("À l’arrêt", .grey, 0, [.start])
    case .mac:
        status.state = .scanning; status.phase = .scanningMac
        expected = ("Analyse du dossier Mac", .blue, 1, [.pause])
    case .nas:
        status.state = .scanning; status.phase = .listingNAS
        expected = ("Lecture des dossiers du NAS", .blue, 1, [.pause])
    case .comparison:
        status.state = .scanning; status.phase = .comparingNAS
        expected = ("Comparaison avec le NAS", .blue, 1, [.pause])
    case .verification:
        status.state = .scanning; status.phase = .verifying
        expected = ("Vérification du contenu", .blue, 1, [.pause])
    case .confirmation:
        pending = true
        expected = ("En attente de votre confirmation", .orange, 0, [.review, .pause])
    case .icloud:
        status.state = .syncing; status.currentAction = "download"
        expected = ("Téléchargement depuis iCloud", .blue, 1, [.pause])
    case .upload:
        status.state = .syncing; status.currentAction = "upload"; status.bytesTotal = 100; status.bytesSent = 25
        expected = ("Envoi des fichiers", .blue, 2, [.pause])
    case .removal:
        status.state = .syncing; status.currentAction = "remove"; status.actionTotals = ["remove": 4]
        status.actionsDone = ["remove": 1]
        expected = ("Suppression sur le NAS", .blue, 2, [.pause])
    case .paused:
        status.state = .paused
        expected = ("En pause", .grey, 0, [.resume])
    case .offline:
        status.state = .offline
        expected = ("NAS injoignable", .orange, 0, [.retryNow])
    case .current:
        expected = ("À jour", .green, 0, [])
    case .problem:
        status.state = .blocked; status.problem = "Accès refusé"
        expected = ("Sauvegarde bloquée", .red, 0, [.showIssues, .retryNow])
    case .login:
        status.state = .needsLogin
        expected = ("Connexion nécessaire", .red, 0, [.login])
    case .missing:
        status.state = .rootMissing
        expected = ("Dossier source introuvable", .red, 0, [.retryNow])
    }
    let card = backupCard(job: job, status: status, pending: pending, now: now)
    #expect(card.title == expected.0 && card.tone == expected.1 && card.actions == expected.3)
    let kind: Int
    switch card.progress { case .none: kind = 0; case .indeterminate: kind = 1; case .fraction: kind = 2 }
    #expect(kind == expected.2)
    #expect(!card.sideStatus.isEmpty && !card.description.isEmpty)
}

@Test func backupCardHonestyAndTiming() {
    let now = Date(timeIntervalSince1970: 1_000)
    let job = JobConfig(id: "card", localRoot: URL(filePath: "/source"), viewId: 4, remoteRoot: "/test/card")
    var status = JobStatus()
    status.state = .scanning; status.phase = .planning; status.compared = 123; status.differences = 4
    status.phaseStartedAt = now.addingTimeInterval(-65); status.lastActivityAt = now.addingTimeInterval(-2)
    status.currentPath = "a/b"
    let card = backupCard(job: job, status: status, pending: false, now: now)
    #expect(card.stepIndex == 2 && card.path == "a/b" && card.sideStatus == "Comparaison avec le NAS")
    #expect(card.facts.contains { $0.label == "Temps écoulé" && $0.value == "1 min 5 s" })
    #expect(card.facts.contains { $0.label == "Dernière activité" && $0.value == "à l’instant" })
    #expect(card.facts.contains { $0.label == "Éléments comparés" && $0.value == "123" })
    #expect(!card.title.contains("Envoi"))
    if case .indeterminate(let note) = card.progress { #expect(note.contains("123") && !note.contains("%")) }
    else { Issue.record("Comparison must have no fraction") }
    status.phase = .verifying; status.verified = 7; status.verifiedBytes = 70
    if case .indeterminate(let note) = backupCard(job: job, status: status, pending: false, now: now).progress {
        #expect(note.contains("7"))
    } else { Issue.record("Verification total is unknown") }
    status.state = .offline; status.nextRetryAt = now.addingTimeInterval(220); status.retryAttempts = 3
    let offline = backupCard(job: job, status: status, pending: false, now: now)
    #expect(offline.facts.contains { $0.label == "Nouvelle tentative" && $0.value == "dans 3 min 40 s" })
    status.state = .scanning; status.lastActivityAt = now.addingTimeInterval(-61)
    if case .indeterminate(let note) = backupCard(job: job, status: status, pending: false, now: now).progress {
        #expect(note.contains("Aucune activité depuis 1 min 1 s"))
    } else { Issue.record("Stalled scan must stay indeterminate") }
    let starting = backupCard(job: job, status: nil, pending: false, now: now)
    #expect(starting.title == "Démarrage…" && starting.tone == .grey && starting.actions.isEmpty)
}

@Test(arguments: [JobStatus.State.idle, .paused, .offline, .needsLogin, .needsConfirmation, .rootMissing, .blocked])
func inactiveBackupCardsOmitLiveTiming(_ state: JobStatus.State) {
    let now = Date(timeIntervalSince1970: 20_000)
    let job = JobConfig(id: "card", localRoot: URL(filePath: "/source"), viewId: 4, remoteRoot: "/test/card")
    var status = JobStatus()
    status.state = state; status.phaseStartedAt = now.addingTimeInterval(-18_230)
    status.lastActivityAt = now.addingTimeInterval(-18_230); status.lastSuccess = now.addingTimeInterval(-120)
    status.examined = 18_342; status.actionsDone = ["upload": 1_204]; status.bytesSent = 100
    let card = backupCard(job: job, status: status, pending: false, now: now)
    #expect(!card.facts.contains { ["Temps écoulé", "Dernière activité", "Durée"].contains($0.label) })
    #expect(card.facts.contains { $0.label == "Dernière sauvegarde" && $0.value == "il y a 2 min" })
    if state == .idle {
        #expect(card.facts.contains { $0.label == "Éléments vérifiés" && $0.value == "18\u{202f}342" })
        #expect(card.facts.contains { $0.label == "Transferts" && $0.value.hasPrefix("1\u{202f}204 fichiers · ") })
        #expect(card.actions.isEmpty)
        status.examined = 0
        #expect(!backupCard(job: job, status: status, pending: false, now: now).facts.contains { $0.label == "Éléments vérifiés" })
    }
}

@Test(arguments: [JobStatus.State.scanning, .syncing])
func activeBackupCardsUseRelativeActivity(_ state: JobStatus.State) {
    let now = Date(timeIntervalSince1970: 20_000)
    let job = JobConfig(id: "card", localRoot: URL(filePath: "/source"), viewId: 4, remoteRoot: "/test/card")
    var status = JobStatus()
    status.state = state; status.phaseStartedAt = now.addingTimeInterval(-65)
    status.lastActivityAt = now.addingTimeInterval(-18_230)
    let card = backupCard(job: job, status: status, pending: false, now: now)
    #expect(card.facts.contains { $0.label == "Temps écoulé" && $0.value == "1 min 5 s" })
    #expect(card.facts.contains { $0.label == "Dernière activité" && $0.value == relativeTime(status.lastActivityAt!, now: now) })
    #expect(!card.facts.contains { $0.value == "il y a 18230 s" })
}

@Test func backupCardConfirmationUsesPendingPlan() {
    let job = JobConfig(id: "card", localRoot: URL(filePath: "/source"), viewId: 4, remoteRoot: "/test/card")
    var status = JobStatus()
    status.state = .needsConfirmation; status.differences = 99
    let file = LocalEntry(relPath: "changed", kind: .file, inode: 1, size: 1, mtimeNs: 0)
    var plan = Plan(actions: [.remove(Item(path: "folder", kind: .dir, state: .synced)), .upload(file, syncId: 7),
                              .upload(file, syncId: 0)], destructive: 1_205, threshold: 12)
    let card = backupCard(job: job, status: status, pending: true, plan: plan, now: .now)
    #expect(card.facts.contains { $0.label == "Seuil" && $0.value == "12 opérations" })
    #expect(card.facts.contains { $0.label == "Opérations prévues" && $0.value == "1\u{202f}205" })
    #expect(card.facts.contains { $0.label == "Suppressions" && $0.value == "1\u{202f}204" })
    #expect(card.facts.contains { $0.label == "Remplacements" && $0.value == "1" })
    #expect(plan.removed == 1_204)
    plan.threshold = 0; plan.reason = "job folder replaced"
    let replaced = backupCard(job: job, status: status, pending: true, plan: plan, now: .now)
    #expect(replaced.facts.contains { $0.label == "Motif" && $0.value == planReasonText(plan.reason) })
    #expect(!replaced.facts.contains { $0.label == "Seuil" })
    plan.reason = nil
    #expect(backupCard(job: job, status: status, pending: true, plan: plan, now: .now).facts.contains {
        $0.label == "Seuil" && $0.value == "0 opérations"
    })
    #expect(!backupCard(job: job, status: status, pending: false, now: .now).facts.contains {
        ["Seuil", "Opérations prévues", "Suppressions", "Remplacements"].contains($0.label)
    })
}

@Test func backupCardGroupsAnalysisAndTransferCounts() {
    let job = JobConfig(id: "card", localRoot: URL(filePath: "/source"), viewId: 4, remoteRoot: "/test/card")
    var status = JobStatus()
    status.state = .scanning; status.examined = 18_342
    let scanning = backupCard(job: job, status: status, pending: false, now: .now)
    #expect(scanning.facts.contains { $0.label == "Éléments examinés" && $0.value == "18\u{202f}342" })
    #expect(scanning.progress == .indeterminate(note: "18\u{202f}342 éléments examinés · total inconnu"))
    status.state = .syncing; status.currentAction = "remove"
    status.actionsDone = ["remove": 1_204]; status.actionTotals = ["remove": 3_410]
    status.overwritesDone = 1_204; status.overwritesTotal = 3_410
    let syncing = backupCard(job: job, status: status, pending: false, now: .now)
    #expect(syncing.tiles.contains { $0.label == "Suppressions" && $0.value == "1\u{202f}204 / 3\u{202f}410" })
    #expect(syncing.tiles.contains { $0.label == "Remplacements" && $0.value == "1\u{202f}204 / 3\u{202f}410" })
    #expect(syncing.progress == .fraction(value: Double(1_204) / 3_410,
        left: "1\u{202f}204 suppressions sur 3\u{202f}410", right: "Aucune donnée transférée"))
}

@Test(arguments: [(1, "1 fichier en attente d’un nouvel essai"), (3, "3 fichiers en attente d’un nouvel essai")])
func pendingRetriesShowAttentionUntilCleared(_ count: Int, _ waiting: String) {
    let job = JobConfig(id: "card", localRoot: URL(filePath: "/source"), viewId: 4, remoteRoot: "/test/card")
    var status = JobStatus()
    status.pendingRetries = count
    let card = backupCard(job: job, status: status, pending: false, now: .now)
    #expect(card.title == waiting && card.sideStatus == waiting)
    #expect(card.tone == .orange && card.progress == .none && card.actions == [.retryNow])
    status.pendingRetries = 0
    let done = backupCard(job: job, status: status, pending: false, now: .now)
    #expect(done.title == "À jour" && done.tone == .green)
}

@Test func removalProgressUsesOperationsAndNoRate() {
    let job = JobConfig(id: "card", localRoot: URL(filePath: "/source"), viewId: 4, remoteRoot: "/test/card")
    var status = JobStatus()
    status.state = .syncing; status.currentAction = "remove"
    status.actionTotals = ["remove": 4]; status.actionsDone = ["remove": 1]; status.rate = 1_000
    let card = backupCard(job: job, status: status, pending: false, now: .now)
    #expect(card.progress == .fraction(value: 0.25, left: "1 suppressions sur 4", right: "Aucune donnée transférée"))
    status.currentAction = "upload"; status.bytesTotal = 4; status.bytesSent = 1
    if case .fraction(let fraction, _, _) = backupCard(job: job, status: status, pending: false, now: .now).progress {
        #expect(fraction == 0.25)
    } else { Issue.record("Upload has a known byte total") }
}

@Test(arguments: [
    ("a/b/", true, "Lu comme : chemin depuis la source, à cet endroit seulement (à tout niveau : nom/)."),
    ("a/*.tmp", true, "Lu comme : chemin depuis la source, à cet endroit seulement (à tout niveau : nom/)."),
    ("cache/", true, "Lu comme : dossier, à tout niveau."),
    ("*.tmp", true, "Lu comme : motif de nom, à tout niveau."),
    ("[ab].txt", true, "Lu comme : motif de nom, à tout niveau."),
    ("a?", true, "Lu comme : motif de nom, à tout niveau."),
    (#"literal\*"#, true, "Lu comme : nom exact, à tout niveau."),
    (#"[a\]"#, true, "Lu comme : nom exact, à tout niveau."),
    ("[]]", true, "Lu comme : motif de nom, à tout niveau."),
    ("]literal[", true, "Lu comme : nom exact, à tout niveau."),
    ("[literal", true, "Lu comme : nom exact, à tout niveau."),
    ("exact.txt", true, "Lu comme : nom exact, à tout niveau."),
    ("!cache/", false, "La négation (!) n’est pas prise en charge."),
    ("/cache/", false, "Commencez par un chemin relatif, sans / initial."),
    ("", false, "Saisissez un motif.")
])
func patternReadingMatchesEngineSyntax(_ text: String, _ ok: Bool, _ hint: String) {
    let result = patternReading(text)
    #expect(result.ok == ok && result.hint == hint)
}

@Test func perJobActionsAndConfirmationDoNotDependOnSelection() async throws {
    let dir = tempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let model = AppModel(supportDir: dir, session: nil)
    for id in ["a", "b"] {
        try model.addJob(JobConfig(id: id, localRoot: dir.appending(path: id), viewId: 4, remoteRoot: "/test/\(id)", enabled: false))
    }
    model.selectedJobID = "a"
    model.start("b")
    #expect(model.jobs.first { $0.id == "b" }?.enabled == true)
    #expect(model.jobs.first { $0.id == "a" }?.enabled == false)
    #expect(model.selectedJobID == "a" && model.status(for: "b") == nil)
    model.pause("b"); model.resume("b"); model.retryNow("b"); model.start("missing")
    model.start("a")
    let plan = Plan(actions: [], destructive: 2, threshold: 1)
    let a = Task { await model.askConfirmation("a", plan) }
    let b = Task { await model.askConfirmation("b", plan) }
    for _ in 0..<100 where model.confirmations.count < 2 { try await Task.sleep(for: .milliseconds(10)) }
    #expect(model.pendingConfirmation(for: "a")?.jobId == "a")
    #expect(model.pendingConfirmation(for: "b")?.jobId == "b")
    model.answerConfirmation(jobId: "b", ok: true)
    #expect(await b.value == true)
    #expect(model.pendingConfirmation(for: "b") == nil && model.pendingConfirmation(for: "a") != nil)
    model.answerConfirmation(false)
    #expect(await a.value == false)
}

@Test func appRuleScanReturnsCountsAndPropagatesCancellation() async throws {
    let dir = tempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let root = dir.appending(path: "source")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    try Data("abc".utf8).write(to: root.appending(path: "file.tmp"))
    let job = JobConfig(id: "scan", localRoot: root, viewId: 4, remoteRoot: "/test/scan", exclusions: ["*.tmp"])
    let model = AppModel(supportDir: dir, session: nil)
    let result = await model.scanRules(job)
    #expect(result.nasRules.last?.files == 1 && result.nasRules.last?.bytes == 3)
    let task = Task {
        withUnsafeCurrentTask { $0?.cancel() }
        return await model.scanRules(job)
    }
    #expect(await task.value.cancelled)
}
