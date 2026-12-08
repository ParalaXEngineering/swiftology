import Foundation
import SwiftologyEngine

nonisolated func patternReading(_ text: String) -> (ok: Bool, hint: String) {
    let meaning = patternMeaning(text)
    return meaning.ok ? (true, String(localized: "Lu comme : \(meaning.hint).")) : meaning
}

/// What a valid pattern means ("dossier, à tout niveau"), or why it is refused.
nonisolated func patternMeaning(_ text: String) -> (ok: Bool, hint: String) {
    if text.hasPrefix("!") { return (false, String(localized: "La négation (!) n’est pas prise en charge.")) }
    if text.hasPrefix("/") { return (false, String(localized: "Commencez par un chemin relatif, sans / initial.")) }
    if text.isEmpty { return (false, String(localized: "Saisissez un motif.")) }
    let path = text.hasSuffix("/") ? String(text.dropLast()) : text
    if path.contains("/") { return (true, String(localized: "chemin depuis la source, à cet endroit seulement (à tout niveau : nom/)")) }
    if text.hasSuffix("/") { return (true, String(localized: "dossier, à tout niveau")) }
    // fnmatch treats escaped metacharacters as literals, including a backslash escaped by another backslash.
    let characters = Array(text)
    var escaped = false
    for (i, c) in characters.enumerated() {
        if escaped { escaped = false; continue }
        if c == "\\" { escaped = true; continue }
        if "*?".contains(c) { return (true, String(localized: "motif de nom, à tout niveau")) }
        guard c == "[" else { continue }
        var bracket = i + 1
        if bracket < characters.count, characters[bracket] == "!" || characters[bracket] == "^" { bracket += 1 }
        // A leading ] inside a bracket expression is literal, and needs a second ] to close it.
        if bracket < characters.count, characters[bracket] == "]" { bracket += 1 }
        var bracketEscape = false
        while bracket < characters.count {
            let end = characters[bracket]
            if bracketEscape { bracketEscape = false }
            else if end == "\\" { bracketEscape = true }
            else if end == "]" { return (true, String(localized: "motif de nom, à tout niveau")) }
            bracket += 1
        }
    }
    return (true, String(localized: "nom exact, à tout niveau"))
}

nonisolated struct BackupCard {
    enum Tone: Equatable { case blue, orange, green, red, grey }
    enum Progress: Equatable {
        case none
        case indeterminate(note: String)
        case fraction(value: Double, left: String, right: String)
    }
    enum Action: Equatable { case start, pause, resume, retryNow, review, showIssues, login }

    var sideStatus = ""
    var title = ""
    var description = ""
    var tone = Tone.blue
    var progress = Progress.none
    var tiles: [(value: String, label: String, muted: Bool)] = []
    var facts: [(label: String, value: String)] = []
    var pathLabel = ""
    var path: String?
    var stepIndex = -1
    var actions: [Action] = []
}

nonisolated func backupCard(job: JobConfig, status: JobStatus?, pending: Bool, plan: Plan? = nil, now: Date) -> BackupCard {
    var card = BackupCard()
    let s = status ?? JobStatus()
    func set(_ side: LocalizedStringResource, _ title: LocalizedStringResource, _ description: LocalizedStringResource,
             _ tone: BackupCard.Tone, _ step: Int = -1, _ actions: [BackupCard.Action] = []) {
        card.sideStatus = String(localized: side); card.title = String(localized: title)
        card.description = String(localized: description)
        card.tone = tone; card.stepIndex = step; card.actions = actions
    }
    func fact(_ label: LocalizedStringResource, _ value: String) { card.facts.append((String(localized: label), value)) }
    func number(_ count: Int) -> String { count.formatted(.number.locale(appLocale)) }
    func analysis(_ count: Int, _ label: LocalizedStringResource) {
        card.progress = .indeterminate(note: String(localized: "\(number(count)) \(String(localized: label).lowercased()) · total inconnu"))
        fact(label, number(count))
    }
    func operationProgress(_ done: Int, _ total: Int, _ label: LocalizedStringResource) {
        let label = String(localized: label)
        if total > 0 {
            card.progress = .fraction(value: min(max(Double(done) / Double(total), 0), 1),
                                      left: String(localized: "\(number(done)) \(label) sur \(number(total))"),
                                      right: String(localized: "Aucune donnée transférée"))
        } else { card.progress = .indeterminate(note: String(localized: "\(number(done)) \(label) · total inconnu")) }
    }
    if !job.enabled {
        set("À l’arrêt", "À l’arrêt", "Tâche enregistrée mais désactivée.", .grey, -1, [.start])
    } else if status == nil {
        set("Démarrage…", "Démarrage…", "Préparation de la sauvegarde.", .grey)
    } else if s.state == .needsLogin {
        set("Reconnexion nécessaire", "Connexion nécessaire", "Connectez-vous au NAS pour reprendre la sauvegarde.", .red, -1, [.login])
        if s.loginReason == .certificateChanged { card.description = String(localized: "Le certificat du NAS a changé. Vérifiez-le avant de vous reconnecter.") }
        if s.loginReason == .otpRequired { card.description = String(localized: "Un code de vérification est nécessaire pour se reconnecter au NAS.") }
    } else if s.state == .paused {
        set("En pause", "En pause", "La sauvegarde reprendra au même endroit.", .grey, 4, [.resume])
        fact("Déjà envoyé", bytes(s.bytesSent))
        fact("Reste", String(localized: "\(number(s.queued)) opérations"))
    } else if s.state == .offline {
        set("NAS injoignable", "NAS injoignable", "Le NAS ne répond pas. Nouvel essai automatique dès que la connexion le permet.", .orange, 1, [.retryNow])
        if let next = s.nextRetryAt {
            let retry = durationText(max(next.timeIntervalSince(now), 0))
            fact("Nouvelle tentative", String(localized: "dans \(retry)"))
            card.sideStatus = String(localized: "\(card.sideStatus) · nouvel essai dans \(retry)")
        }
        fact("Tentatives", number(s.retryAttempts))
        if let last = s.lastSuccess { fact("Dernier contact", relativeTime(last, now: now)) }
    } else if s.state == .rootMissing {
        set("Dossier introuvable", "Dossier source introuvable", "Le dossier du Mac ne peut pas être lu. Aucune suppression n’est planifiée.", .red, -1, [.retryNow])
        card.path = job.localRoot.path; card.pathLabel = String(localized: "Dossier source")
    } else if plan != nil || pending || s.state == .needsConfirmation {
        set("Attend votre confirmation", "En attente de votre confirmation", "Rien n’a encore été supprimé ni remplacé pour ce plan.", .orange, 4,
            plan != nil || pending ? [.review, .pause] : [.retryNow])
        if let plan {
            if plan.threshold == 0, let reason = planReasonText(plan.reason) { fact("Motif", reason) }
            else { fact("Seuil", String(localized: "\(number(plan.threshold)) opérations")) }
            fact("Opérations prévues", number(plan.destructive))
            fact("Suppressions", number(plan.removed))
            fact("Remplacements", number(plan.destructive - plan.removed))
        }
    } else if s.state == .blocked || s.state == .idle && (!s.issues.isEmpty || !s.guardFailures.isEmpty) {
        set("Problème", "Sauvegarde bloquée", "Des éléments demandent votre attention.", .red, -1, [.showIssues, .retryNow])
        if let problem = s.problem { card.description = problem }
        if !s.issues.isEmpty { fact("Problèmes", issueSummary(s.issues)) }
    } else if s.state == .scanning {
        card.path = s.currentPath
        card.actions = [.pause]
        switch s.phase {
        case .protectingICloud:
            set("Analyse du dossier Mac", "Vérification des exclusions iCloud", "Vérification de la protection des dossiers avant l’analyse.", .blue, 0, [.pause])
            card.progress = .indeterminate(note: String(localized: "Vérification en cours · total inconnu"))
            card.pathLabel = String(localized: "Dossier en cours")
        case .scanningMac:
            set("Analyse du dossier Mac", "Analyse du dossier Mac", "Liste des éléments du dossier source. Rien n’est encore envoyé.", .blue, 0, [.pause])
            analysis(s.examined, "Éléments examinés"); card.pathLabel = String(localized: "Dossier en cours")
        case .listingNAS, .preparingNAS:
            set("Lecture des dossiers du NAS", "Lecture des dossiers du NAS", "Swiftology lit la destination sur le NAS.", .blue, 1, [.pause])
            analysis(s.foldersRead, "Dossiers lus"); card.pathLabel = String(localized: "Dossier du NAS en cours")
        case .comparingNAS, .planning:
            set("Comparaison avec le NAS", "Comparaison avec le NAS", "Swiftology décide quoi envoyer, remplacer ou supprimer. Rien n’est encore envoyé.", .blue, 2, [.pause])
            analysis(s.compared, "Éléments comparés"); fact("Différences trouvées", number(s.differences))
            card.pathLabel = String(localized: "Élément en cours")
        case .verifying:
            set("Vérification du contenu", "Vérification du contenu", "Même taille, métadonnées modifiées : Swiftology lit le contenu pour trancher.", .blue, 3, [.pause])
            analysis(s.verified, "Fichiers vérifiés"); fact("Octets lus", bytes(s.verifiedBytes))
            card.pathLabel = String(localized: "Fichier en cours")
        }
    } else if s.state == .syncing {
        card.path = s.currentPath
        if s.currentAction == "download" {
            set("Téléchargement depuis iCloud", "Téléchargement depuis iCloud", "Fichier absent du Mac, téléchargé avant l’envoi.", .blue, 4, [.pause])
            // ponytail: the executor reports only the download phase; add bytes when its iCloud API supplies them.
            card.progress = .indeterminate(note: String(localized: "Téléchargement en cours · total inconnu"))
            card.pathLabel = String(localized: "Fichier téléchargé")
        } else if s.currentAction == "remove" {
            set("Suppression de fichiers sur le NAS", "Suppression sur le NAS", "Retrait des éléments absents du Mac. Le Mac n’est pas touché.", .blue, 4, [.pause])
            operationProgress(s.actionsDone["remove", default: 0], s.actionTotals["remove", default: 0], "suppressions")
            card.pathLabel = String(localized: "Suppression en cours")
        } else {
            set("Envoi de fichiers", "Envoi des fichiers", "Application des différences trouvées.", .blue, 4, [.pause])
            card.pathLabel = String(localized: "Fichier en cours")
            if s.bytesTotal > 0 {
                let rate = s.rate > 0 ? "\(bytes(Int64(s.rate)))/s" : String(localized: "Débit en attente")
                let right = s.eta.map { rate + " · " + etaText($0) } ?? rate
                card.progress = .fraction(value: min(max(Double(s.bytesSent) / Double(s.bytesTotal), 0), 1),
                                          left: String(localized: "\(bytes(s.bytesSent)) sur \(bytes(s.bytesTotal))"), right: right)
            } else { operationProgress(s.actionsTotal - s.queued, s.actionsTotal, "opérations") }
        }
        for (action, label) in [("upload", String(localized: "Fichiers envoyés")), ("mkdir", String(localized: "Dossiers créés")),
                                ("remove", String(localized: "Suppressions"))] {
            let done = s.actionsDone[action, default: 0], total = s.actionTotals[action, default: 0]
            card.tiles.append(("\(number(done)) / \(number(total))", label, total == 0))
        }
        card.tiles.insert(("\(number(s.overwritesDone)) / \(number(s.overwritesTotal))", String(localized: "Remplacements"), s.overwritesTotal == 0), at: 2)
    } else if s.pendingRetries > 0 {
        let waiting: LocalizedStringResource = "\(s.pendingRetries) fichiers en attente d’un nouvel essai"
        set(waiting, waiting, "Ces éléments ne sont pas encore sauvegardés. Swiftology réessaiera automatiquement.", .orange, -1, [.retryNow])
    } else {
        set("À jour", "À jour", "Le dernier passage est terminé pour ce dossier.", .green, 5)
        if s.examined > 0 { fact("Éléments vérifiés", number(s.examined)) }
        fact("Transferts", String(localized: "\(number(s.actionsDone["upload", default: 0])) fichiers · \(bytes(s.bytesSent))"))
    }
    if let last = s.lastSuccess { fact("Dernière sauvegarde", relativeTime(last, now: now)) }
    if job.enabled, s.state == .scanning || s.state == .syncing {
        if let began = s.phaseStartedAt { fact("Temps écoulé", durationText(max(now.timeIntervalSince(began), 0))) }
        if let last = s.lastActivityAt {
            let elapsed = max(now.timeIntervalSince(last), 0)
            fact("Dernière activité", relativeTime(last, now: now))
            if elapsed > 60, s.state == .scanning {
                card.progress = .indeterminate(note: String(localized: "Aucune activité depuis \(durationText(elapsed)) · Swiftology attend une réponse"))
            }
        }
    }
    return card
}
