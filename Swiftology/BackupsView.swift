import AppKit
import ParalaXSwiftUI
import SwiftologyEngine
import SprotoKit
import SwiftUI

/// The Sauvegardes window (Backups.dc.html, BackupStates.dc.html, BackupDialogs.dc.html #1, #2): one row per job,
/// its live state, rules and options. Edits go into a draft per job, saved with Enregistrer.
struct BackupsView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.openWindow) private var openWindow
    @Environment(\.openSettings) private var openSettings
    /// Unsaved edits per job: the saved config when last edited, and the edited one (see `mergeDraft`).
    @State private var edits: [String: (base: JobConfig, edit: JobConfig)] = [:]
    @State private var tab = BackupTab.overview
    /// Jobs whose confirmation sheet was put off with Plus tard (until their pending plan is answered).
    @State private var deferred: Set<String> = []

    var body: some View {
        NavigationSplitView {
            sidebar.navigationSplitViewColumnWidth(min: 220, ideal: 250)
        } detail: {
            if let job = model.job {
                BackupDetail(job: job, draft: draftBinding(job), tab: $tab, deferred: $deferred,
                             discard: { edits[job.id] = nil })
                    .id(job.id)
            } else {
                ContentUnavailableView {
                    Label("Aucune sauvegarde", systemImage: "externaldrive.badge.plus")
                } description: {
                    model.session == nil ? Text("Connectez-vous à votre NAS pour créer une sauvegarde.")
                        : Text("Un dossier de ce Mac, copié vers un dossier du NAS.")
                } actions: {
                    Button("Nouvelle sauvegarde…") { show("setup", openWindow) }.disabled(model.session == nil)
                }
            }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            StatusBar(trailing: model.session.map { "\($0.host) · port \(drivePort)" } ?? "") {
                HStack(spacing: 6) {
                    StatusDot(color: model.session == nil ? ParalaXTheme.label : ParalaXTheme.success)
                    Text("Compte NAS et préférences générales :").foregroundStyle(ParalaXTheme.label)
                    Button("Réglages…") { NSApp.activate(); openSettings() }.buttonStyle(.link)
                }
            }
        }
        .navigationTitle("Sauvegardes")
        .navigationSubtitle(edits.isEmpty ? Text(verbatim: "") : Text("Modifié"))
        .frame(minWidth: 900, minHeight: 620)
        .inDock()
        .onChange(of: model.confirmations.map(\.jobId)) { _, ids in deferred.formIntersection(ids) }
    }

    private var sidebar: some View {
        List(selection: Binding(get: { model.job?.id }, set: { if let id = $0 { model.selectedJobID = id } })) {
            Section("Sauvegardes de ce Mac") {
                ForEach(model.jobs, id: \.id) { job in
                    JobRow(job: job).tag(job.id)
                }
            }
        }
        .listStyle(.sidebar)
        .safeAreaInset(edge: .top) {
            Button { show("setup", openWindow) } label: {
                Label("Nouvelle sauvegarde", systemImage: "plus").frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent).controlSize(.large)
            .disabled(model.session == nil)
            .padding(.horizontal, 10).padding(.top, 4)
        }
    }

    /// The draft of `job`: its saved config with the user's unsaved edits on top. Fields changed elsewhere since
    /// (Démarrer, Ignorer in Problèmes) keep their new value unless the user edited them too.
    private func draftBinding(_ job: JobConfig) -> Binding<JobConfig> {
        Binding(get: {
            let current = model.jobs.first { $0.id == job.id } ?? job
            return edits[job.id].map { mergeDraft(base: $0.base, edit: $0.edit, current: current) } ?? current
        }, set: { new in
            let current = model.jobs.first { $0.id == job.id } ?? job
            edits[job.id] = new == current ? nil : (current, new)
        })
    }
}

enum BackupTab: Hashable { case overview, rules, options }

/// A three-way merge of an unsaved edit: the fields the user changed (edit != base) over the current saved config.
nonisolated func mergeDraft(base: JobConfig, edit: JobConfig, current: JobConfig) -> JobConfig {
    var out = current
    func take<T: Equatable>(_ key: WritableKeyPath<JobConfig, T>) {
        if edit[keyPath: key] != base[keyPath: key] { out[keyPath: key] = edit[keyPath: key] }
    }
    take(\.exclusions); take(\.backupGit); take(\.icloudGuard); take(\.icloudIgnore)
    take(\.enabled); take(\.downloadICloudFiles); take(\.deletionThreshold); take(\.firstSyncPolicy)
    return out
}

/// A count with the app locale's digit grouping ("12 406").
func frNumber(_ n: Int, locale: Locale = appLocale) -> String { n.formatted(.number.locale(locale)) }

/// "au moins 12" when the plan has untracked items, else "12".
func atLeast(_ n: Int, _ untracked: Bool) -> String { untracked ? String(localized: "au moins \(frNumber(n))") : frNumber(n) }

extension BackupCard.Tone {
    var color: Color {
        switch self {
        case .blue: ParalaXTheme.accent
        case .orange: ParalaXTheme.warning
        case .green: ParalaXTheme.success
        case .red: .red
        case .grey: .secondary
        }
    }
}

/// SF Symbols of a job state: the card's large icon and the sidebar's small one (BackupStates.dc.html).
func backupSymbols(job: JobConfig, status: JobStatus?, pending: Bool) -> (card: String, side: String) {
    guard job.enabled else { return ("power", "power") }
    guard let s = status, s.state != .needsLogin else { return ("person.crop.circle.badge.exclamationmark", "exclamationmark.triangle") }
    if s.state == .paused { return ("pause.circle", "pause.circle") }
    if s.state == .offline { return ("wifi.slash", "wifi.slash") }
    if s.state == .rootMissing { return ("folder.badge.questionmark", "exclamationmark.triangle") }
    if pending || s.state == .needsConfirmation { return ("exclamationmark.circle", "exclamationmark.circle") }
    let running = "arrow.triangle.2.circlepath"
    if s.state == .blocked || s.state == .idle && (!s.issues.isEmpty || !s.guardFailures.isEmpty) {
        return ("exclamationmark.triangle", "exclamationmark.triangle")
    }
    if s.state == .scanning {
        switch s.phase {
        case .protectingICloud, .scanningMac: return ("laptopcomputer", running)
        case .listingNAS, .preparingNAS: return ("server.rack", running)
        case .comparingNAS, .planning: return ("arrow.left.arrow.right", running)
        case .verifying: return ("magnifyingglass", running)
        }
    }
    if s.state == .syncing {
        switch s.currentAction {
        case "download": return ("icloud.and.arrow.down", running)
        case "remove": return ("trash", running)
        default: return ("arrow.up.circle", running)
        }
    }
    if s.pendingRetries > 0 { return ("clock.arrow.circlepath", "clock.arrow.circlepath") }
    return ("checkmark.circle", "checkmark.circle")
}

/// Problems shown on a job: issue items plus iCloud guard failures.
func problemCount(_ status: JobStatus?) -> Int {
    (status?.issues.values.reduce(0, +) ?? 0) + (status?.guardFailures.count ?? 0)
}

/// One job in the sidebar: name, red problem badge, live status line in its tone color.
private struct JobRow: View {
    @Environment(AppModel.self) private var model
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let job: JobConfig

    var body: some View {
        TimelineView(.periodic(from: .now, by: 1)) { context in
            let status = model.status(for: job.id), plan = model.pendingConfirmation(for: job.id)?.plan
            let pending = plan != nil
            let card = backupCard(job: job, status: status, pending: pending, plan: plan, now: context.date)
            let symbol = backupSymbols(job: job, status: status, pending: pending).side
            let problems = problemCount(status)
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: "folder").font(.title3)
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(job.localRoot.lastPathComponent).fontWeight(.semibold).lineLimit(1)
                        Spacer(minLength: 0)
                        if problems > 0 {
                            Text(verbatim: "\(problems)").font(.caption2.weight(.semibold)).monospacedDigit()
                                .foregroundStyle(.white).padding(.horizontal, 5).frame(minWidth: 18, minHeight: 18)
                                .background(.red, in: Capsule())
                                .accessibilityLabel("\(problems) problèmes")
                        }
                    }
                    Label {
                        Text(card.sideStatus)
                    } icon: {
                        Image(systemName: symbol)
                            .symbolEffect(.rotate, options: .repeat(.continuous).speed(0.5),
                                          isActive: symbol == "arrow.triangle.2.circlepath" && !reduceMotion)
                    }
                    .font(.caption).foregroundStyle(card.tone.color).lineLimit(2)
                }
            }
            .padding(.vertical, 3)
        }
    }
}

/// The selected job: confirmation banner, header, Mac → NAS card, tabs.
private struct BackupDetail: View {
    @Environment(AppModel.self) private var model
    @Environment(\.openWindow) private var openWindow
    let job: JobConfig
    @Binding var draft: JobConfig
    @Binding var tab: BackupTab
    @Binding var deferred: Set<String>
    let discard: () -> Void

    @State private var saveError: String?
    @State private var removing = false

    private var name: String { job.localRoot.lastPathComponent }
    private var rulesDirty: Bool {
        draft.exclusions != job.exclusions || draft.backupGit != job.backupGit || draft.icloudGuard != job.icloudGuard
            || draft.icloudIgnore != job.icloudIgnore
    }
    private var optionsDirty: Bool {
        draft.enabled != job.enabled || draft.downloadICloudFiles != job.downloadICloudFiles
            || draft.deletionThreshold != job.deletionThreshold || draft.firstSyncPolicy != job.firstSyncPolicy
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                if let other = model.confirmations.first(where: { $0.jobId != job.id }) { banner(other) }
                header
                if let saveError, !((rulesDirty || optionsDirty) && tab != .overview) {
                    Text(saveError).font(.caption).foregroundStyle(.red).textSelection(.enabled)
                }
                SourceCard(job: job)
                Picker("Affichage", selection: $tab) {
                    Text("Aperçu").tag(BackupTab.overview)
                    (rulesDirty ? Text("Règles •") : Text("Règles")).tag(BackupTab.rules)
                    (optionsDirty ? Text("Options •") : Text("Options")).tag(BackupTab.options)
                }
                .pickerStyle(.segmented).labelsHidden().fixedSize().frame(maxWidth: .infinity)
                if (rulesDirty || optionsDirty) && tab != .overview { dirtyBar }
                switch tab {
                case .overview: OverviewTab(job: job, review: { deferred.remove(job.id) }, start: startJob)
                case .rules: RulesTab(job: job, draft: $draft, dirty: rulesDirty)
                case .options: optionsTab
                }
            }
            .padding(.horizontal, 24).padding(.vertical, 18)
            .frame(maxWidth: 980, alignment: .leading)
            .frame(maxWidth: .infinity)
        }
        .toolbar { toolbar }
        .sheet(isPresented: Binding(get: { model.pendingConfirmation(for: job.id) != nil && !deferred.contains(job.id) },
                                    set: { if !$0, model.pendingConfirmation(for: job.id) != nil { deferred.insert(job.id) } })) {
            ConfirmationSheet(job: job, later: { deferred.insert(job.id) })
        }
        .alert("Supprimer la sauvegarde « \(name) » ?", isPresented: $removing) {
            Button("Annuler", role: .cancel) {}
            Button("Supprimer la sauvegarde", role: .destructive) {
                discard()
                Task { await model.removeJob(job.id) }
            }
        } message: {
            Text("Swiftology cessera de sauvegarder ce dossier et oubliera ses réglages.\n\nAucun fichier n’est supprimé. Le dossier du Mac et la copie sur le NAS restent intacts :\n\(job.localRoot.path)\n\(job.remoteRoot)")
        }
    }

    private func banner(_ other: PendingConfirmation) -> some View {
        let otherName = model.jobs.first { $0.id == other.jobId }?.localRoot.lastPathComponent ?? other.jobId
        return HStack(spacing: 12) {
            Image(systemName: "exclamationmark.circle").font(.title3).foregroundStyle(ParalaXTheme.warning)
            Text("\(Text("\(otherName) attend votre confirmation").bold()) · \(frNumber(other.plan.removed)) suppressions et \(frNumber(other.plan.destructive - other.plan.removed)) remplacements sur le NAS.")
                .frame(maxWidth: .infinity, alignment: .leading)
            Button("Examiner") {
                deferred.remove(other.jobId)
                tab = .overview
                model.selectedJobID = other.jobId
            }
        }
        .padding(.horizontal, 14).padding(.vertical, 10)
        .background(ParalaXTheme.warning.opacity(0.12), in: RoundedRectangle(cornerRadius: 10))
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Confirmation en attente")
    }

    private var header: some View {
        TimelineView(.periodic(from: .now, by: 1)) { context in
            let plan = model.pendingConfirmation(for: job.id)?.plan
            let card = backupCard(job: job, status: model.status(for: job.id), pending: plan != nil, plan: plan,
                                  now: context.date)
            VStack(alignment: .leading, spacing: 4) {
                Text(name).font(.title.bold()).lineLimit(1).textSelection(.enabled)
                HStack(spacing: 6) {
                    StatusDot(color: card.tone.color)
                    Text(card.sideStatus).fontWeight(.medium).foregroundStyle(card.tone.color)
                }
            }
        }
    }

    /// Top right of the window, icons only, as Swiftium's document toolbar.
    @ToolbarContentBuilder private var toolbar: some ToolbarContent {
        let plan = model.pendingConfirmation(for: job.id)?.plan
        let card = backupCard(job: job, status: model.status(for: job.id), pending: plan != nil, plan: plan, now: .now)
        if let action = headerAction(card, enabled: job.enabled) {
            ToolbarItem { CardActionButton(job: job, action: action, header: true, review: {}, start: startJob) }
        }
        ToolbarItem {
            Button("Modifier", systemImage: "pencil") { tab = .rules }.help("Modifier")
        }
        ToolbarItem {
            Menu {
                Button("Supprimer la sauvegarde…", role: .destructive) { removing = true }
            } label: {
                Label("Plus d’actions pour cette sauvegarde", systemImage: "ellipsis")
            }
            .menuIndicator(.hidden)
            .help("Plus d’actions pour cette sauvegarde")
        }
    }

    private var dirtyBar: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 10) {
                StatusDot(color: ParalaXTheme.warning)
                Text("Non enregistré").fontWeight(.medium)
                Spacer()
                Button("Annuler") { discard(); saveError = nil }
                Button("Enregistrer") { save() }.buttonStyle(.borderedProminent).keyboardShortcut("s")
            }
            if let saveError { Text(saveError).font(.caption).foregroundStyle(.red).textSelection(.enabled) }
        }
        .padding(.leading, 14).padding(.trailing, 8).padding(.vertical, 6)
        .background(.yellow.opacity(0.14), in: RoundedRectangle(cornerRadius: 10))
        .accessibilityElement(children: .contain)
    }

    private func save() { commit(draft) }

    /// Saves through updateJob (merged draft), the first sync policy locked once the job has started.
    private func commit(_ value: JobConfig) {
        var value = value
        if model.firstSyncStarted { value.firstSyncPolicy = job.firstSyncPolicy }
        do {
            try model.updateJob(value)
            discard()
            saveError = nil
        } catch { saveError = error.localizedDescription }
    }

    /// Démarrer: with unsaved edits, the draft is saved enabled (the engine must not start on the old rules).
    private func startJob() {
        if let value = startConfig(saved: job, draft: draft) { commit(value) } else { saveError = nil; model.start(job.id) }
    }

    private var optionsTab: some View {
        VStack(alignment: .leading, spacing: 16) {
            VStack(spacing: 0) {
                optionRow("Sauvegarde activée") { switchControl("Sauvegarde activée", $draft.enabled) }
                Divider()
                optionRow("Télécharger les fichiers iCloud manquants", "Sinon ils sont ignorés et signalés.") {
                    switchControl("Télécharger les fichiers iCloud manquants", $draft.downloadICloudFiles)
                }
                Divider()
                optionRow("Confirmer au-delà de", "Suppressions et remplacements sur le NAS par passage · 0 = toujours") {
                    HStack(spacing: 6) {
                        TextField("Confirmer au-delà de", value: $draft.deletionThreshold, format: .number)
                            .labelsHidden().multilineTextAlignment(.center).monospacedDigit().frame(width: 70)
                        Stepper("Confirmer au-delà de", value: $draft.deletionThreshold, in: 0...1_000_000, step: 10)
                            .labelsHidden()
                    }
                }
                Divider()
                VStack(alignment: .leading, spacing: 6) {
                    // Not in the design: a safety setting, kept from the old Settings tab.
                    FirstSyncPicker(policy: $draft.firstSyncPolicy).disabled(model.firstSyncStarted)
                    if model.firstSyncStarted {
                        Text("Cette sauvegarde a déjà été démarrée : sa politique initiale est verrouillée. Le Mac reste prioritaire.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
                .padding(.horizontal, 14).padding(.vertical, 10)
            }
            .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(.separator))
            .onChange(of: draft.deletionThreshold) { _, v in if v < 0 { draft.deletionThreshold = 0 } }
            HStack(spacing: 12) {
                Button("Supprimer la sauvegarde…", role: .destructive) { removing = true }
                Text("Les fichiers du Mac et du NAS sont conservés.").font(.caption).foregroundStyle(.secondary)
            }
            .padding(.horizontal, 4)
        }
    }

    private func optionRow(_ title: LocalizedStringKey, _ detail: LocalizedStringKey? = nil, @ViewBuilder control: () -> some View) -> some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 1) {
                Text(title)
                if let detail { Text(detail).font(.caption).foregroundStyle(.secondary) }
            }
            Spacer()
            control()
        }
        .padding(.horizontal, 14).frame(minHeight: 44)
    }

    private func switchControl(_ label: LocalizedStringKey, _ isOn: Binding<Bool>) -> some View {
        Toggle(label, isOn: isOn).toggleStyle(.switch).labelsHidden()
    }
}

/// What Démarrer saves: nil when the draft has no unsaved edit (start the saved job as is), else the draft enabled.
nonisolated func startConfig(saved: JobConfig, draft: JobConfig) -> JobConfig? {
    guard draft != saved else { return nil }
    var value = draft
    value.enabled = true
    return value
}

/// The header's lifecycle button: the card's own (then left off the card, no duplicate), or Démarrer for an
/// enabled job at rest with nothing else to offer.
nonisolated func headerAction(_ card: BackupCard, enabled: Bool) -> BackupCard.Action? {
    if let action = card.actions.first(where: { [.start, .pause, .resume, .retryNow, .login].contains($0) }) { return action }
    return enabled && card.tone == .green && card.actions.isEmpty ? .start : nil
}

/// Mac → NAS: both paths, monospaced and selectable, with Copier and Afficher dans le Finder.
private struct SourceCard: View {
    @Environment(AppModel.self) private var model
    let job: JobConfig

    var body: some View {
        HStack(spacing: 10) {
            side("Mac", "laptopcomputer", job.localRoot.path) {
                Button("Copier") { copy(job.localRoot.path) }
                Button("Afficher dans le Finder") { NSWorkspace.shared.activateFileViewerSelecting([job.localRoot]) }
            }
            Image(systemName: "arrow.right").font(.title3.weight(.semibold)).foregroundStyle(.tint)
                .accessibilityLabel("Copie du Mac vers le NAS")
            side("NAS", "server.rack", [model.session?.host, job.remoteRoot].compactMap { $0 }.joined(separator: " › ")) {
                Button("Copier") { copy(job.remoteRoot) }
            }
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    private func side(_ title: String, _ symbol: String, _ path: String,
                      @ViewBuilder actions: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Label(title, systemImage: symbol).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
            Text(path).font(.callout.monospaced()).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
            Spacer(minLength: 0)
            HStack(spacing: 6) { actions() }.controlSize(.small)
        }
        .padding(.horizontal, 12).padding(.vertical, 10)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 10))
    }

    private func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }
}

/// One BackupCard action as a button.
private struct CardActionButton: View {
    @Environment(AppModel.self) private var model
    @Environment(\.openWindow) private var openWindow
    let job: JobConfig
    let action: BackupCard.Action
    var header = false
    let review: () -> Void
    let start: () -> Void

    var body: some View {
        let label: LocalizedStringKey = switch action {
        case .start: job.enabled ? "Démarrer" : header ? "Démarrer" : "Activer et démarrer"
        case .pause: "Suspendre"
        case .resume: "Reprendre"
        case .retryNow: header ? "Réessayer" : "Réessayer maintenant"
        case .review: "Examiner…"
        case .showIssues: "Voir les problèmes"
        case .login: "Se connecter…"
        }
        if header {
            Button(label, systemImage: symbol, action: perform).help(label)
        } else if [.start, .resume, .retryNow, .login].contains(action) {
            Button(label, action: perform).buttonStyle(.borderedProminent)
        } else {
            Button(label, action: perform)
        }
    }

    private var symbol: String {
        switch action {
        case .start, .resume: "play.fill"
        case .pause: "pause.fill"
        case .retryNow: "arrow.clockwise"
        case .review: "exclamationmark.circle"
        case .showIssues: "exclamationmark.triangle"
        case .login: "person.crop.circle"
        }
    }

    private func perform() {
        switch action {
        case .start: start()
        case .pause: model.pause(job.id)
        case .resume: model.resume(job.id)
        case .retryNow: model.retryNow(job.id)
        case .review: review()
        case .showIssues: model.selectedJobID = job.id; show("issues", openWindow)
        case .login: show("login", openWindow)
        }
    }
}

/// Aperçu: the live card, the six steps of a pass, recent activity and links.
private struct OverviewTab: View {
    @Environment(AppModel.self) private var model
    @Environment(\.openWindow) private var openWindow
    let job: JobConfig
    let review: () -> Void
    let start: () -> Void
    private static let steps: [LocalizedStringResource] = ["Analyse du Mac", "Lecture du NAS", "Comparaison", "Vérification", "Transferts", "À jour"]

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            TimelineView(.periodic(from: .now, by: 1)) { context in
                let status = model.status(for: job.id), pending = model.pendingConfirmation(for: job.id) != nil
                let card = backupCard(job: job, status: status, pending: pending, plan: model.pendingConfirmation(for: job.id)?.plan, now: context.date)
                VStack(alignment: .leading, spacing: 16) {
                    cardView(card, symbol: backupSymbols(job: job, status: status, pending: pending).card)
                    if card.stepIndex >= 0 { stepStrip(card) }
                }
            }
            HStack(alignment: .top, spacing: 16) {
                activity.frame(maxWidth: .infinity)
                links.frame(width: 240)
            }
        }
    }

    private func cardView(_ card: BackupCard, symbol: String) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: symbol).font(.title2).foregroundStyle(card.tone.color)
                    .frame(width: 36, height: 36).background(.background, in: RoundedRectangle(cornerRadius: 10))
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 3) {
                    Text(card.title).font(.headline)
                    Text(card.description).font(.callout).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            switch card.progress {
            case .none: EmptyView()
            case .indeterminate(let note):
                VStack(alignment: .leading, spacing: 5) {
                    ProgressView().progressViewStyle(.linear).tint(card.tone.color).accessibilityLabel(card.title)
                    Text(note).font(.caption).foregroundStyle(.secondary)
                }
            case .fraction(let value, let left, let right):
                VStack(alignment: .leading, spacing: 5) {
                    ProgressView(value: value).tint(card.tone.color).accessibilityLabel(left)
                    HStack {
                        Text(left)
                        Spacer()
                        Text(right)
                    }
                    .font(.caption).monospacedDigit().foregroundStyle(.secondary)
                }
            }
            if !card.tiles.isEmpty {
                LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 8), count: 4), spacing: 8) {
                    ForEach(card.tiles.indices, id: \.self) { i in
                        let tile = card.tiles[i]
                        VStack(alignment: .leading, spacing: 2) {
                            Text(tile.value).font(.headline).monospacedDigit()
                                .foregroundStyle(tile.muted ? .secondary : .primary)
                            Text(tile.label).font(.caption).foregroundStyle(.secondary)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 10).padding(.vertical, 8)
                        .background(.background, in: RoundedRectangle(cornerRadius: 8))
                        .accessibilityElement(children: .combine)
                    }
                }
            }
            if !card.facts.isEmpty {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 170), spacing: 16, alignment: .leading)],
                          alignment: .leading, spacing: 8) {
                    ForEach(card.facts.indices, id: \.self) { i in
                        VStack(alignment: .leading, spacing: 1) {
                            Text(card.facts[i].label).font(.caption).foregroundStyle(.secondary)
                            Text(card.facts[i].value).fontWeight(.medium).monospacedDigit()
                        }
                        .accessibilityElement(children: .combine)
                    }
                }
            }
            if let path = card.path {
                VStack(alignment: .leading, spacing: 2) {
                    Text(card.pathLabel).font(.caption).foregroundStyle(.secondary)
                    Text(path).font(.callout.monospaced()).textSelection(.enabled).lineLimit(2).truncationMode(.middle)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 10).padding(.vertical, 8)
                .background(.background.opacity(0.75), in: RoundedRectangle(cornerRadius: 8))
            }
            if !cardActions(card).isEmpty {
                HStack(spacing: 8) {
                    Spacer()
                    ForEach(cardActions(card), id: \.self) { CardActionButton(job: job, action: $0, review: review, start: start) }
                }
            }
        }
        .padding(16)
        .background(card.tone.color.opacity(0.1), in: RoundedRectangle(cornerRadius: 12))
    }

    /// The card's actions without the one the header shows.
    private func cardActions(_ card: BackupCard) -> [BackupCard.Action] {
        let shown = headerAction(card, enabled: job.enabled)
        return card.actions.filter { $0 != shown }
    }

    private func stepStrip(_ card: BackupCard) -> some View {
        HStack(alignment: .top, spacing: 4) {
            ForEach(Self.steps.indices, id: \.self) { i in
                let done = i < card.stepIndex || card.stepIndex == 5, now = i == card.stepIndex && card.stepIndex != 5
                VStack(alignment: .leading, spacing: 6) {
                    Capsule().fill(done ? AnyShapeStyle(Color.blue) : now ? AnyShapeStyle(card.tone.color) : AnyShapeStyle(.quaternary))
                        .frame(height: 4)
                    Text(Self.steps[i]).font(.caption).fontWeight(now ? .semibold : .regular)
                        .foregroundStyle(now ? .primary : done ? .secondary : .tertiary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(card.stepIndex == 5 ? Text("Étapes d’un passage : terminé")
                            : Text("Étapes d’un passage : étape \(card.stepIndex + 1) sur 6, \(String(localized: Self.steps[card.stepIndex]))"))
    }

    private var activity: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Activité récente").font(.headline)
            VStack(spacing: 0) {
                if model.activity.isEmpty {
                    Text("Aucun envoi pour l’instant").font(.callout).foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading).padding(12)
                }
                ForEach(Array(model.activity.enumerated()), id: \.element.id) { i, r in
                    if i > 0 { Divider() }
                    HStack(spacing: 10) {
                        Text(r.when).font(.caption).foregroundStyle(.secondary).monospacedDigit().frame(width: 80, alignment: .leading)
                        Image(systemName: r.symbol).foregroundStyle(r.symbol == "trash" ? AnyShapeStyle(.secondary) : AnyShapeStyle(.tint))
                            .accessibilityLabel(r.symbol == "trash" ? Text("Supprimé") : Text("Envoyé"))
                        Text(r.name).lineLimit(1).truncationMode(.middle)
                        Text(r.folder).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.head)
                        Spacer(minLength: 0)
                    }
                    .padding(.horizontal, 12).padding(.vertical, 7)
                }
            }
            .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(.separator))
        }
    }

    private var links: some View {
        let problems = problemCount(model.status(for: job.id))
        return VStack(alignment: .leading, spacing: 6) {
            Text("Pour cette sauvegarde").font(.headline)
            link("Journal", "doc.text") { show("journal", openWindow) }
            link("Problèmes", "exclamationmark.triangle", trailing: problems > 0 ? "\(problems)" : String(localized: "Aucun"),
                 alert: problems > 0) { show("issues", openWindow) }
            link("Restaurer…", "clock.arrow.circlepath") { show("restore", openWindow) }
        }
    }

    private func link(_ title: LocalizedStringKey, _ symbol: String, trailing: String? = nil, alert: Bool = false,
                      action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack {
                Label(title, systemImage: symbol)
                Spacer()
                if let trailing { Text(trailing).fontWeight(.semibold).foregroundStyle(alert ? .red : .secondary) }
            }
            .frame(maxWidth: .infinity)
        }
        .controlSize(.large)
    }
}

/// BackupDialogs #1: the selected job's plan above its threshold. Plus tard leaves it pending (the banner and the
/// card still offer it); Suspendre declines it (nothing removed, asked again after Reprendre) and pauses the job.
private struct ConfirmationSheet: View {
    @Environment(AppModel.self) private var model
    let job: JobConfig
    let later: () -> Void

    var body: some View {
        if let plan = model.pendingConfirmation(for: job.id)?.plan {
            let name = job.localRoot.lastPathComponent
            ModalShell(systemImage: "exclamationmark.circle",
                       subtitle: String(localized: "Cette demande concerne la sauvegarde \(name).")) {
                Text("\(name) demande une confirmation")
            } content: {
                VStack(alignment: .leading, spacing: 14) {
                Grid(alignment: .leading, horizontalSpacing: 8, verticalSpacing: 2) {
                    GridRow { Text("Mac").foregroundStyle(.secondary); Text(job.localRoot.path).monospaced() }
                    GridRow {
                        Text("NAS").foregroundStyle(.secondary)
                        Text([model.session?.host, job.remoteRoot].compactMap { $0 }.joined(separator: " › ")).monospaced()
                    }
                }
                .font(.caption).textSelection(.enabled)
                .padding(.horizontal, 10).padding(.vertical, 8).frame(maxWidth: .infinity, alignment: .leading)
                .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 8))
                HStack(spacing: 8) {
                    tile(atLeast(plan.removed, plan.untracked), "suppressions sur le NAS")
                    tile(frNumber(plan.destructive - plan.removed), "remplacements sur le NAS")
                }
                // As the card: the reason replaces the threshold when the threshold is 0 (job folder replaced).
                let why = planReasonText(plan.reason)
                Group {
                    if plan.threshold == 0, let why {
                        Text(why)
                    } else {
                        Text("C’est au-delà de votre seuil de \(Text(frNumber(plan.threshold)).bold()) opérations.")
                        if let why { Text(why) }
                    }
                }
                .font(.callout)
                Text("Ces éléments n’existent plus sur le Mac, ou y ont une autre version : Swiftology les retire ou les remplace sur le NAS. \(Text("Les fichiers du Mac ne sont pas touchés.").bold()) Rien n’a encore été fait. La récupération dépend de l’historique et de la corbeille activés sur le NAS.")
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                if plan.destructive > 0 { PlanPathList(plan: plan) }
                }
                .padding(20)
                .frame(maxHeight: .infinity, alignment: .top)
            } footer: {
                // The folder name truncates first (full name in the title and help); the actions stay visible.
                Button {
                    model.answerConfirmation(jobId: job.id, ok: false)
                    model.pause(job.id)
                } label: {
                    Text("Suspendre \(name)").lineLimit(1).truncationMode(.middle)
                }
                .buttonStyle(ModalButtonStyle())
                .help("Suspendre \(name)")
                Spacer()
                Button("Plus tard") { later() }.keyboardShortcut(.defaultAction).buttonStyle(ModalButtonStyle())
                    .layoutPriority(2)
                Button(role: .destructive) {
                    model.answerConfirmation(jobId: job.id, ok: true)
                } label: {
                    Text("Autoriser \(atLeast(plan.destructive, plan.untracked)) opérations").lineLimit(1)
                }
                .buttonStyle(ModalButtonStyle(prominent: true))
                .layoutPriority(2)
            }
            .modalSizing(.form)
        }
    }

    private func tile(_ value: String, _ label: LocalizedStringKey) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(value).font(.title2.bold()).monospacedDigit()
            Text(label).font(.callout).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 12).padding(.vertical, 10)
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(.separator))
        .accessibilityElement(children: .combine)
    }
}

/// Every path a plan removes or replaces, in a list of its own: 500 more rows each time the end of the list shows.
struct PlanPathList: View {
    private static let page = 500
    let plan: Plan
    @State private var rows: [(path: String, removed: Bool)] = []
    @State private var shown = PlanPathList.page

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(0..<min(shown, rows.count), id: \.self) { i in
                        if i > 0 { Divider() }
                        HStack(spacing: 10) {
                            (rows[i].removed ? Text("SUPPRIMÉ") : Text("REMPLACÉ")).font(.caption2.weight(.semibold))
                                .foregroundStyle(rows[i].removed ? .red : ParalaXTheme.warning).frame(width: 74, alignment: .leading)
                            Text(rows[i].path).font(.caption.monospaced()).lineLimit(1).truncationMode(.middle)
                            Spacer(minLength: 0)
                        }
                        .padding(.horizontal, 10).padding(.vertical, 6)
                        .onAppear { if i == shown - 1 { shown += Self.page } }
                    }
                }
            }
            .frame(minHeight: 120, maxHeight: .infinity)
            .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(.separator))
            Text(caption).font(.caption).foregroundStyle(.secondary)
        }
        .onChange(of: plan.actions.count, initial: true) {
            rows = plan.destructiveRows
            shown = Self.page
        }
    }

    /// A removed folder is one row but counts with what it holds.
    private var caption: String {
        let lines = String(localized: "\(rows.count) lignes")
        guard plan.destructive > rows.count else { return lines }
        return String(localized: "\(lines) · un dossier supprimé compte avec son contenu (\(atLeast(plan.destructive, plan.untracked)) opérations au total)")
    }
}
