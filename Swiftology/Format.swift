import Foundation
import SwiftologyEngine
import SprotoKit

// Pure mappings from engine data to localized UI strings and symbols (unit tested in SwiftologyTests).

nonisolated struct ActivityRow: Identifiable, Equatable {
    let id: Int
    let name: String
    let folder: String
    let when: String
    /// "arrow.up" (upload, mkdir, rename) or "trash" (remove).
    let symbol: String
}

private nonisolated struct JournalEntry: Decodable {
    let ts: String, action: String, path: String, to: String?, result: String
}

/// The newest `limit` NAS changes of journal.jsonl lines, newest first. Skipped actions and unreadable lines are
/// left out. `rootName` is the job folder's name, the breadcrumb of a top-level item.
func activityRows(journal lines: [Substring], rootName: String, now: Date = .now, limit: Int = 5) -> [ActivityRow] {
    var rows: [ActivityRow] = []
    for (i, line) in lines.enumerated().reversed() where rows.count < limit {
        guard let e = try? JSONDecoder().decode(JournalEntry.self, from: Data(line.utf8)),
              !e.result.hasPrefix("skipped"), e.result != "prepared",
              ["upload", "mkdir", "rename", "remove"].contains(e.action),
              let date = try? Date(e.ts, strategy: .iso8601)
        else { continue }
        let parts = (e.to ?? e.path).split(separator: "/").map(String.init)
        rows.append(ActivityRow(id: i, name: parts.last ?? e.path,
                                folder: ([rootName] + parts.dropLast()).joined(separator: " › "),
                                when: relativeTime(date, now: now),
                                symbol: e.action == "remove" ? "trash" : "arrow.up"))
    }
    return rows
}

/// "à l’instant", "il y a 3 min", "il y a 2 h", "hier", then "6 oct.".
/// The formatters' locale follows the app's resolved language (French source, English translation).
nonisolated let appLocale: Locale = {
    let language = Bundle.main.preferredLocalizations.first ?? "fr"
    // The user's region formats when it speaks the UI language (fr-BE stays fr-BE); the bare language otherwise.
    return Locale.current.language.languageCode?.identifier == language ? Locale.current : Locale(identifier: language)
}()

nonisolated func relativeTime(_ date: Date, now: Date = .now, locale: Locale = appLocale) -> String {
    let s = now.timeIntervalSince(date)
    if s < 60 { return String(localized: "à l’instant") }
    if s < 3600 { return String(localized: "il y a \(Int(s / 60)) min") }
    let cal = Calendar.current
    if cal.isDate(date, inSameDayAs: now) { return String(localized: "il y a \(Int(s / 3600)) h") }
    if cal.isDate(date, inSameDayAs: now.addingTimeInterval(-86_400)) { return String(localized: "hier") }
    return date.formatted(.dateTime.day().month(.abbreviated).locale(locale))
}

/// The last `count` lines of a text file, reading at most `maxBytes` from its end (no file watcher: called on
/// status changes).
func tailLines(_ url: URL, count: Int, maxBytes: Int = 64 << 10) -> [Substring] {
    guard let h = try? FileHandle(forReadingFrom: url) else { return [] }
    defer { try? h.close() }
    let size = (try? h.seekToEnd()) ?? 0
    let start = size > UInt64(maxBytes) ? size - UInt64(maxBytes) : 0
    try? h.seek(toOffset: start)
    var lines = String(decoding: (try? h.readToEnd()) ?? Data(), as: UTF8.self).split(separator: "\n")
    if start > 0, !lines.isEmpty { lines.removeFirst() }  // cut in the middle
    return Array(lines.suffix(count))
}

/// Label of an issue_kind (architecture section 4 and Executor.classify).
nonisolated func issueLabel(_ kind: String) -> String {
    switch kind {
    case "permission": String(localized: "Accès refusé")
    case "name": String(localized: "Nom refusé par le NAS")
    case "too_large": String(localized: "Fichier trop volumineux")
    case "icloud": String(localized: "Téléchargement iCloud impossible")
    case "server": String(localized: "Erreur du NAS")
    case "read": String(localized: "Lecture impossible")
    case "refused": String(localized: "Refusé par Swiftology")
    case "network": String(localized: "Réseau")
    default: kind
    }
}

/// Menu bar template symbol (Icons.dc.html): À jour, Synchronisation, En pause, Attention, Hors ligne.
func menuBarSymbol(_ state: JobStatus.State?, issues: Int = 0) -> String {
    switch state {
    case nil: "icloud"
    case .scanning, .syncing: "arrow.triangle.2.circlepath.icloud"
    case .paused: "pause.circle"
    case .needsLogin, .needsConfirmation, .blocked: "exclamationmark.icloud"
    case .offline, .rootMissing: "icloud.slash"
    case .idle: issues > 0 ? "exclamationmark.icloud" : "checkmark.icloud"
    }
}

/// Header status line.
func statusLine(_ status: JobStatus?) -> String {
    guard let status else { return String(localized: "Aucune sauvegarde") }
    let issues = status.issues.values.reduce(0, +) + status.guardFailures.count
    switch status.state {
    case .scanning:
        return switch status.phase {
        case .protectingICloud: String(localized: "Vérification des exclusions iCloud…")
        case .scanningMac: String(localized: "Analyse du dossier Mac…")
        case .listingNAS: String(localized: "Lecture des dossiers du NAS…")
        case .comparingNAS: String(localized: "Comparaison du Mac et du NAS…")
        case .verifying: String(localized: "Vérification du contenu…")
        case .planning: String(localized: "Préparation des opérations…")
        case .preparingNAS: String(localized: "Vérification de la destination NAS…")
        }
    case .syncing:
        guard status.queued > 0 else { return String(localized: "Finalisation de la sauvegarde…") }
        return switch status.currentAction {
        case "upload": String(localized: "Envoi vers le NAS…")
        case "download": String(localized: "Téléchargement depuis iCloud…")
        case "remove": String(localized: "Suppression sur le NAS…")
        case "mkdir": String(localized: "Création d’un dossier sur le NAS…")
        case "rename": String(localized: "Déplacement sur le NAS…")
        case "updateDB", "exclude", "forget", "issue": String(localized: "Mise à jour de l’état local…")
        default: String(localized: "Traitement de la sauvegarde…")
        }
    case .paused: return String(localized: "En pause")
    case .offline: return String(localized: "Hors ligne")
    case .needsLogin: return String(localized: "Reconnexion nécessaire")
    case .needsConfirmation: return String(localized: "Confirmation nécessaire")
    case .rootMissing: return String(localized: "Dossier introuvable")
    case .blocked: return String(localized: "Préparation impossible")
    case .idle: return issues == 0 ? String(localized: "À jour") : String(localized: "\(issues) problèmes")
    }
}

/// A login failure message, with the raw server code (shown in small text) when there is one.
func loginErrorMessage(_ error: Error) -> (message: String, code: String?) {
    switch error {
    case SprotoError.server(let code, let reason):
        let hex = "0x" + String(code, radix: 16) + (reason.isEmpty ? "" : " · \(reason)")
        switch code {
        case 0x5001: return (String(localized: "Le NAS refuse cette version du client Drive (\(clientVersionString))."), hex)
        case 0x1008, 0x100d: return (String(localized: "Code de vérification incorrect ou expiré."), hex)
        // ponytail: wrong-password codes are not verified on the protocol; the raw code is shown below.
        case 0x4001...0x4003, 0x1000...0x1fff: return (String(localized: "Identifiant ou mot de passe incorrect."), hex)
        default: return (String(localized: "Le NAS a refusé la connexion."), hex)
        }
    case SprotoError.otpRequired: return (String(localized: "Code de vérification requis."), nil)
    case SprotoError.certificateChanged: return (String(localized: "Le certificat du NAS a changé pendant la connexion."), nil)
    case SprotoError.timeout: return (String(localized: "Le NAS ne répond pas."), nil)
    case SprotoError.refused: return (String(localized: "Le NAS a refusé la session."), nil)
    default: return (String(localized: "NAS injoignable. Vérifiez l’adresse et le réseau."), String(describing: error))
    }
}

nonisolated func bytes(_ n: Int64, locale: Locale = appLocale) -> String { n.formatted(.byteCount(style: .file).locale(locale)) }

nonisolated func etaText(_ seconds: TimeInterval) -> String {
    if seconds < 60 { return String(localized: "Moins d’une minute restante") }
    if seconds < 3600 { return String(localized: "Environ \(Int(seconds / 60)) min restantes") }
    return String(localized: "Environ \(Int(seconds / 3600)) h restantes")
}

/// Issue counts per kind, most frequent first: "Accès refusé : 3 · Erreur du NAS : 1".
nonisolated func issueSummary(_ issues: [String: Int]) -> String {
    issues.sorted { ($0.value, $1.key) > ($1.value, $0.key) }.map { String(localized: "\(issueLabel($0.key)) : \($0.value)") }
        .joined(separator: " · ")
}

/// Why a plan asks for confirmation beyond the count (Plan.reason, set by JobRunner).
nonisolated func planReasonText(_ reason: String?) -> String? {
    switch reason {
    case "job folder replaced": String(localized: "Le dossier de la sauvegarde a été remplacé : chaque suppression demande confirmation.")
    case "declined earlier": String(localized: "Des suppressions refusées attendent encore.")
    default: nil
    }
}

/// "AB:CD:…" or "abcd…" -> "AB CD EF …" (pairs).
func fingerprintPairs(_ fp: String) -> String {
    let hex = fp.uppercased().filter(\.isHexDigit)
    return stride(from: 0, to: hex.count, by: 2).map {
        let i = hex.index(hex.startIndex, offsetBy: $0)
        return String(hex[i..<(hex.index(i, offsetBy: 2, limitedBy: hex.endIndex) ?? hex.endIndex)])
    }.joined(separator: " ")
}

/// A Drive path for a job's remoteRoot: absolute, NFC, no trailing slash ("/" for a view root).
func remoteRoot(_ path: String) -> String {
    let parts = path.precomposedStringWithCanonicalMapping.split(separator: "/")
    return "/" + parts.joined(separator: "/")
}

/// Exclusion pattern matching exactly one relative path: glob characters escaped, "/" suffix for a folder.
/// ponytail: a top-level item has no "/" so Exclusions matches it by basename anywhere in the tree (IssuesView
/// asks first); anchored patterns need the engine's Exclusions to support them.
nonisolated func exactExclusion(_ relPath: String, isDir: Bool) -> String {
    escapeGlob(relPath) + (isDir ? "/" : "")
}

/// Compact duration, also used for phase elapsed time and reconnect countdowns.
nonisolated func durationText(_ seconds: TimeInterval) -> String {
    let total = max(Int(seconds), 0)
    if total >= 3600 { return String(localized: "\(total / 3600) h \(total % 3600 / 60) min \(total % 60) s") }
    if total >= 60 { return String(localized: "\(total / 60) min \(total % 60) s") }
    return String(localized: "\(total) s")
}
