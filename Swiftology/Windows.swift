import AppKit
import SwiftologyEngine
import ParalaXSwiftUI
import ServiceManagement
import SprotoKit
import SwiftUI

/// The plan waiting for a confirmation (section 5.3).
struct ConfirmationView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismissWindow) private var dismissWindow
    private static let labels: [String: LocalizedStringResource] = ["remove": "Suppressions", "upload": "Envois", "rename": "Renommages", "mkdir": "Dossiers créés"]

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let pending = model.pending {
                let plan = pending.plan
                if let job = model.jobs.first(where: { $0.id == pending.jobId }) {
                    Text(job.localRoot.lastPathComponent).font(.headline)
                    Text(verbatim: "\(job.localRoot.path) → \(job.remoteRoot)").font(.caption).textSelection(.enabled)
                }
                (plan.untracked ? Text("Au moins \(plan.destructive) éléments seront supprimés ou remplacés sur le NAS")
                    : Text("\(plan.destructive) éléments seront supprimés ou remplacés sur le NAS"))
                    .font(.title3.weight(.semibold))
                if let why = planReasonText(plan.reason) { Text(why).font(.callout) }
                Grid(alignment: .leading, verticalSpacing: 4) {
                    ForEach(plan.counts.sorted { $0.key < $1.key }.filter { Self.labels[$0.key] != nil }, id: \.key) { e in
                        GridRow {
                            Text(Self.labels[e.key].map { String(localized: $0) } ?? e.key)
                            Text(verbatim: plan.untracked && e.key == "remove" ? atLeast(e.value, true) : "\(e.value)").monospacedDigit()
                        }
                    }
                }
                if plan.destructive > 0 {
                    Text("Éléments concernés").font(.headline)
                    PlanPathList(plan: plan).frame(height: 240)
                }
                Text("La récupération dépend de l’historique et de la corbeille activés sur le NAS.")
                    .font(.callout).foregroundStyle(.secondary)
                HStack {
                    Spacer()
                    Button("Annuler") { model.answerConfirmation(jobId: pending.jobId, ok: false); dismissWindow(id: "confirm") }
                        .keyboardShortcut(.cancelAction)
                    Button("Continuer") { model.answerConfirmation(jobId: pending.jobId, ok: true); dismissWindow(id: "confirm") }
                        .keyboardShortcut(.defaultAction)
                }
            } else {
                Text("Aucune opération en attente.").foregroundStyle(.secondary)
            }
        }
        .padding(20)
        .frame(width: 460)
    }
}

/// Items in state issue: retry, ignore (exclusion), reveal.
struct IssuesView: View {
    @Environment(AppModel.self) private var model
    @State private var selection = Set<IssueRow.ID>()
    @State private var ignoring: [IssueRow]?

    var body: some View {
        VStack(alignment: .leading) {
            if let failures = model.status?.guardFailures, !failures.isEmpty {
                Text("Protection iCloud en échec").font(.headline).foregroundStyle(.red)
                Text(failures.joined(separator: "\n")).font(.caption).textSelection(.enabled)
            }
            if model.issues.isEmpty && (model.status?.guardFailures.isEmpty ?? true) {
                ContentUnavailableView("Aucun problème", systemImage: "checkmark.circle")
            } else {
                Table(model.issues, selection: $selection) {
                    TableColumn("Nom", value: \.name)
                    TableColumn("Dossier", value: \.folder)
                    TableColumn("Problème", value: \.kind)
                    TableColumn("Message", value: \.message)
                    TableColumn("Tentatives") { Text(verbatim: "\($0.attempts)").monospacedDigit() }.width(70)
                }
                .contextMenu(forSelectionType: IssueRow.ID.self) { ids in
                    // ponytail: the engine retries all issues at once (JobRunner.retryIssues); per-item retry needs an
                    // engine API to rescan one path.
                    Button("Réessayer") { model.retryIssues() }
                    Button("Ignorer") { ignore(rows(ids)) }
                    Button("Afficher dans le Finder") { rows(ids).forEach(model.revealInFinder) }
                }
            }
        }
        .frame(minWidth: 700, minHeight: 300)
        .toolbar {
            JobPicker()
            Button("Réessayer", systemImage: "arrow.clockwise") { model.retryIssues() }.disabled(model.issues.isEmpty)
            Button("Ignorer", systemImage: "eye.slash") { ignore(rows(selection)) }.disabled(selection.isEmpty)
            Button("Afficher dans le Finder", systemImage: "folder") { rows(selection).forEach(model.revealInFinder) }
                .disabled(selection.isEmpty)
        }
        .onAppear { model.refreshIssues() }
        .onChange(of: model.job?.id) { selection = []; ignoring = nil; model.refreshIssues() }
        .confirmationDialog("Ignorer partout ?", isPresented: Binding(get: { ignoring != nil }, set: { if !$0 { ignoring = nil } }),
                            presenting: ignoring) { rows in
            Button("Ignorer") { model.ignore(rows) }
        } message: { rows in
            let names = rows.filter { !$0.path.contains("/") }.map { String(localized: "« \($0.name) »") }.joined(separator: ", ")
            Text("Tous les éléments nommés \(names) seront ignorés, à n’importe quel niveau du dossier.")
        }
    }

    /// A top-level item can only be excluded by name, which matches it at every depth: ask first.
    private func ignore(_ rows: [IssueRow]) {
        if rows.contains(where: { !$0.path.contains("/") }) { ignoring = rows } else { model.ignore(rows) }
    }

    private func rows(_ ids: Set<IssueRow.ID>) -> [IssueRow] { model.issues.filter { ids.contains($0.id) } }
}

struct SettingsView: View {
    @Environment(AppModel.self) private var model
    @State private var loginItem = SMAppService.mainApp.status

    private var loginItemText: String {
        switch loginItem {
        case .enabled: String(localized: "Activé")
        case .requiresApproval: String(localized: "À autoriser dans Réglages Système › Général › Ouverture")
        case .notFound: String(localized: "Introuvable : lancez Swiftology depuis le dossier Applications")
        default: String(localized: "Désactivé")
        }
    }

    var body: some View {
        TabView {
            Tab("Général", systemImage: "gearshape") {
                Form {
                    Toggle("Ouvrir Swiftology à l’ouverture de session", isOn: Binding(
                        get: { loginItem == .enabled || loginItem == .requiresApproval },
                        set: { model.setLoginItem($0); loginItem = model.loginItemStatus }))
                    Text(loginItemText).font(.caption).foregroundStyle(.secondary)
                    if let error = model.error { Text(error).foregroundStyle(.red) }
                    Text(verbatim: "Swiftology \(Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "?") (\(Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "?"))")
                        .font(.caption).foregroundStyle(.secondary)
                }
                .formStyle(.grouped)
            }
            Tab("Compte", systemImage: "externaldrive.connected.to.line.below") {
                Form {
                    if let s = model.session {
                        LabeledContent("Compte", value: String(localized: "\(s.user) sur \(s.host)"))
                        if let info = model.serverInfo {
                            LabeledContent("Serveur", value: "Drive Server \(info.packageVersion) · DSM \(info.dsm)")
                        }
                        Button("Se déconnecter") { model.logout() }
                    } else {
                        Text("Non connecté").foregroundStyle(.secondary)
                    }
                }
                .formStyle(.grouped)
            }
        }
        .frame(width: 520, height: 300)
    }
}

/// One journal.jsonl line, decoded for the table.
struct JournalRow: Identifiable {
    let id: Int
    let date: Date?
    let line: JournalLine
}

nonisolated func journalRows(_ lines: [Substring]) -> [JournalRow] {
    let decoder = JSONDecoder()
    return lines.enumerated().compactMap { i, raw in
        (try? decoder.decode(JournalLine.self, from: Data(raw.utf8))).map {
            JournalRow(id: i, date: try? Date($0.ts, strategy: .iso8601), line: $0)
        }
    }
}

/// Label and symbol of a journal action.
nonisolated func journalAction(_ action: String) -> (label: String, symbol: String) {
    switch action {
    case "upload": (String(localized: "Envoi"), "arrow.up.circle")
    case "remove": (String(localized: "Suppression"), "trash")
    case "rename": (String(localized: "Renommage"), "arrow.right.circle")
    case "mkdir": (String(localized: "Dossier créé"), "folder.badge.plus")
    default: (action, "questionmark.circle")
    }
}

/// The NAS changes of the job (journal.jsonl), newest first: filter by action, search by path, refreshed every 5 s.
struct JournalView: View {
    @Environment(AppModel.self) private var model
    @State private var rows: [JournalRow] = []
    @State private var action = ""
    @State private var search = ""
    @State private var selection = Set<JournalRow.ID>()

    private var shown: [JournalRow] {
        let q = search.trimmingCharacters(in: .whitespaces)
        return rows.filter {
            (action.isEmpty || $0.line.action == action)
                && (q.isEmpty || $0.line.path.localizedCaseInsensitiveContains(q) || $0.line.to?.localizedCaseInsensitiveContains(q) == true)
        }
    }

    var body: some View {
        Table(shown, selection: $selection) {
            TableColumn("Date") { r in Text(r.date.map { restoreDate($0) } ?? r.line.ts).monospacedDigit() }
                .width(min: 120, ideal: 140)
            TableColumn("Action") { r in
                let a = journalAction(r.line.action)
                Label(a.label, systemImage: a.symbol)
            }
            .width(min: 110, ideal: 130)
            TableColumn("Élément") { r in
                Text(r.line.to.map { "\(r.line.path) → \($0)" } ?? r.line.path).lineLimit(1).truncationMode(.middle)
                    .help(r.line.to.map { "\(r.line.path) → \($0)" } ?? r.line.path)
            }
            TableColumn("Taille") { r in
                Text(r.line.size.map { bytes($0) } ?? "").frame(maxWidth: .infinity, alignment: .trailing)
            }
            .width(80)
            TableColumn("Résultat") { r in
                Text(r.line.result == "ok" ? "" : r.line.result).foregroundStyle(.secondary)
            }
            .width(min: 80, ideal: 160)
        }
        .contextMenu(forSelectionType: JournalRow.ID.self) { ids in
            Button("Voir les versions…") { versions(ids) }
        } primaryAction: { versions($0) }
        .overlay { if rows.isEmpty { ContentUnavailableView("Journal vide", systemImage: "list.bullet.rectangle") } }
        .frame(minWidth: 760, minHeight: 360)
        .toolbar {
            Picker("Action", selection: $action) {
                Text("Toutes").tag("")
                ForEach(["upload", "remove", "rename", "mkdir"], id: \.self) { Text(journalAction($0).label).tag($0) }
            }
        }
        .searchable(text: $search, placement: .toolbar, prompt: "Rechercher un chemin")
        .inDock()
        .task(id: model.job?.id) {
            selection = []
            while !Task.isCancelled {
                rows = journalRows(model.journalLines()).reversed()
                try? await Task.sleep(for: .seconds(5))
            }
        }
    }

    @Environment(\.openWindow) private var openWindow

    /// Opens the restore window on the item (its new path for a rename).
    private func versions(_ ids: Set<JournalRow.ID>) {
        guard let job = model.job, let r = rows.first(where: { ids.contains($0.id) }) else { return }
        model.restoreRequest = RestoreRequest(jobId: job.id, path: normalizedPath(r.line.to ?? r.line.path))
        show("restore", openWindow)
    }
}

struct JobPicker: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        Picker("Sauvegarde", selection: Binding(get: { model.job?.id ?? "" }, set: { model.selectedJobID = $0 })) {
            ForEach(model.jobs, id: \.id) { job in
                Text(job.localRoot.lastPathComponent + " · " + (job.enabled ? statusLine(model.statuses[job.id]) : String(localized: "À l’arrêt")))
                    .tag(job.id)
            }
        }
        .disabled(model.jobs.isEmpty)
    }
}

struct FirstSyncPicker: View {
    @Binding var policy: JobConfig.FirstSyncPolicy

    var body: some View {
        Picker("Première synchronisation", selection: $policy) {
            Text("Conserver les fichiers présents uniquement sur le NAS").tag(JobConfig.FirstSyncPolicy.keepNASOnly)
            Text("Faire correspondre le NAS au Mac").tag(JobConfig.FirstSyncPolicy.mirrorMac)
        }
        Text("Le Mac remplace toujours les fichiers différents. Le second choix supprime aussi les fichiers présents uniquement sur le NAS, selon le seuil de confirmation. Les exclusions restent respectées.")
            .font(.caption).foregroundStyle(.secondary)
    }
}
