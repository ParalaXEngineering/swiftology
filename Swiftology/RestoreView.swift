import AppKit
import ParalaXSwiftUI
import SwiftologyEngine
import SprotoKit
import SwiftUI
import UniformTypeIdentifiers

/// The restore window (Restore.dc.html, ui-spec.md section 2), for the job a swiftology:// URL names or the menu's job.
struct RestoreView: View {
    @Environment(AppModel.self) private var app
    @State private var model: RestoreModel?

    var body: some View {
        Group {
            if let model {
                RestoreBrowser(model: model)
            } else if app.session == nil {
                ContentUnavailableView("Connectez-vous à votre NAS", systemImage: "externaldrive.badge.xmark")
            } else {
                ContentUnavailableView("Aucune sauvegarde", systemImage: "folder")
            }
        }
        .frame(minWidth: 1000, minHeight: 600)
        .inDock()
        .task(id: app.restoreRequest) { await open() }
        .task(id: app.job?.id) { await open() }
        .toolbar { JobPicker() }
    }

    private func open() async {
        let request = app.restoreRequest
        if let request, app.selectedJobID != request.jobId { app.selectedJobID = request.jobId }
        if request == nil, model?.job.id == app.job?.id { return }
        guard let session = app.session,
              let job = request.flatMap({ r in app.jobs.first { $0.id == r.jobId } }) ?? app.job
        else { return model = nil }
        if model?.job != job {
            model?.cancel()
            model = RestoreModel(job: job, stateDir: app.stateDir(job.id), remote: app.restoreRemote(session, job))
        }
        guard let model else { return }
        // The window shows the backed-up items at once; the journal of removals follows (status bar).
        await model.loadItems()
        if let request, request.jobId == job.id { model.focus(request.path) }
        app.restoreRequest = nil
        await model.loadDeleted()
    }
}

private struct RestoreBrowser: View {
    @Environment(AppModel.self) private var app
    @Bindable var model: RestoreModel

    @State private var expanded: Set<String> = [""]
    /// Tous / Supprimés (toolbar): a view filter over the current folder's rows.
    @State private var onlyDeleted = false

    var body: some View {
        NavigationSplitView {
            sidebar.navigationSplitViewColumnWidth(min: 200, ideal: 240)
        } detail: {
            // .searchable always sits at the window's trailing edge, over the inspector: the inspector is wide enough for it.
            table
                .searchable(text: $model.search, placement: .toolbar, prompt: "Rechercher")
                .inspector(isPresented: .constant(true)) {
                    RestoreDetail(model: model).inspectorColumnWidth(min: 330, ideal: 340)
                }
        }
        .navigationTitle("Restaurer des fichiers")
        // ponytail: no "État au" point-in-time picker; it needs a listing of the view at a past sync id.
        .navigationSubtitle(breadcrumb(model.folder, rootName: model.job.localRoot.lastPathComponent).map(\.name)
            .joined(separator: " › "))
        .toolbar {
            ToolbarItem {
                Picker("Afficher", selection: $onlyDeleted) {
                    Text("Tous").tag(false)
                    Text("Supprimés").tag(true)
                }
                .pickerStyle(.segmented)
                .help("Tous les éléments du dossier, ou seulement les supprimés")
            }
        }
        .onChange(of: model.folder, initial: true) {
            // The current folder stays visible in the tree, whoever opened it (double click, swiftology:// URL).
            expanded.formUnion(breadcrumb(model.folder, rootName: "").map(\.path).dropLast())
        }
        .onChange(of: onlyDeleted) {
            if let id = model.selection, !shownRows.contains(where: { $0.id == id }) { model.selection = nil }
        }
        .onChange(of: model.selection) { Task { await model.loadVersions() } }
        .onDisappear { model.cancel() }
        .sheet(isPresented: $model.askDSMLogin) { DSMLoginSheet(model: model, user: app.session?.user ?? "") }
    }

    /// The table rows: all of them, or (Supprimés) the deleted items and the folders that lead to some.
    private var shownRows: [FileRow] {
        guard onlyDeleted else { return model.rows }
        return model.rows.filter { r in
            r.deleted != nil || r.isDir && model.deletedIndex.holdsDeleted(r.path)
        }
    }

    private var sidebar: some View {
        List(selection: Binding(get: { model.folder }, set: { $0.map(model.enter) })) {
            Section("Dossiers sauvegardés") {
                FolderTreeRow(node: FolderNode(path: "", deleted: false, children: model.tree), root: model.job.localRoot,
                              name: model.job.localRoot.lastPathComponent, count: model.syncedFiles, expanded: $expanded)
            }
            Section("NAS") {
                Button {
                    onlyDeleted = true
                    model.enter("")
                } label: {
                    HStack {
                        Label("Supprimés", systemImage: "trash")
                        Spacer()
                        CapsuleBadge(text: frNumber(model.deleted.count))
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("Les éléments que Swiftology a supprimés du NAS")
            }
        }
        .listStyle(.sidebar)
        .safeAreaInset(edge: .bottom) {
            VStack(alignment: .leading, spacing: 4) {
                if let host = app.session?.host {
                    HStack(spacing: 6) { StatusDot(); Text(host) }.font(.system(size: 12))
                }
                if let line = retentionLine(app.serverInfo) {
                    Text(line).font(.system(size: 11)).foregroundStyle(ParalaXTheme.label)
                }
            }
            .padding(12).frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var table: some View {
        VStack(spacing: 0) {
            Table(shownRows, selection: $model.selection) {
                TableColumn("Nom") { r in
                    NameCell(row: r, marked: r.deleted == nil && r.isDir
                             && ICloudGuard.isMarked(model.job.localRoot.appending(path: r.path)))
                }
                TableColumn("Modifié le") { r in
                    Text(r.modified.map { restoreDate($0) } ?? "—").foregroundStyle(.secondary)
                }
                .width(min: 130, ideal: 150)
                TableColumn("Taille") { r in
                    Text(r.size.map { bytes($0) } ?? "—").foregroundStyle(.secondary).frame(maxWidth: .infinity, alignment: .trailing)
                }
                .width(80)
                // ponytail: the count shows once the file was selected (one list_version per file, loaded lazily).
                TableColumn("Versions") { r in
                    Text(r.isDir ? "" : model.versionCounts[r.path].map(String.init) ?? "–")
                        .foregroundStyle(.secondary).monospacedDigit().frame(maxWidth: .infinity, alignment: .trailing)
                }
                .width(64)
            }
            .alternatingRowBackgrounds()
            .contextMenu(forSelectionType: FileRow.ID.self) { _ in } primaryAction: { ids in
                if let id = ids.first, model.rows.first(where: { $0.id == id })?.isDir == true { model.enter(id) }
            }
            .overlay {
                if shownRows.isEmpty {
                    if !model.search.trimmingCharacters(in: .whitespaces).isEmpty {
                        ContentUnavailableView.search(text: model.search)
                    } else if onlyDeleted {
                        ContentUnavailableView("Aucun élément supprimé", systemImage: "trash",
                                               description: Text("Rien n’a été supprimé dans ce dossier."))
                    } else {
                        ContentUnavailableView("Dossier vide", systemImage: "folder")
                    }
                }
            }
        }
        // ponytail: no NAS usage bar; the model has no quota data.
        .safeAreaInset(edge: .bottom, spacing: 0) {
            StatusBar(trailing: app.session.map { "\($0.host) · port \(drivePort)" } ?? "",
                      progress: model.loading ?? (model.loadingVersions ? String(localized: "Lecture des versions sur le NAS…") : nil)) {
                HStack(spacing: 6) {
                    if let done = model.done {
                        StatusDot(); Text(done).foregroundStyle(ParalaXTheme.success)
                    } else {
                        let gone = model.deletedIndex.inFolder[model.folder]?.count ?? 0
                        StatusDot(color: ParalaXTheme.label)
                        Text("\(String(localized: "\(shownRows.count) éléments")) · \(String(localized: "\(gone) supprimés")) récemment")
                    }
                }
            }
        }
    }

    /// "Versions conservées 30 jours · 32 versions max par fichier", or nil when the server did not say.
    private func retentionLine(_ info: ServerInfo?) -> String? {
        let parts = [info?.keepDays.map { String(localized: "Versions conservées \($0) jours") },
                     info?.keepVersions.map { String(localized: "\($0) versions max par fichier") }].compactMap { $0 }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }
}


/// The Finder icon of a file type (or a folder), for the table and the inspector.
private struct FileIcon: View {
    let name: String
    let isDir: Bool

    var body: some View {
        let type = isDir ? UTType.folder : UTType(filenameExtension: (name as NSString).pathExtension) ?? .data
        Image(nsImage: NSWorkspace.shared.icon(for: type)).resizable().aspectRatio(contentMode: .fit)
            .accessibilityHidden(true)
    }
}

/// Name cell: icon, name, then a "Supprimé" badge (deleted) or icloud.slash (folder kept out of iCloud).
private struct NameCell: View {
    let row: FileRow
    let marked: Bool
    @Environment(\.backgroundProminence) private var prominence

    var body: some View {
        HStack(spacing: 8) {
            FileIcon(name: row.name, isDir: row.isDir).frame(width: 16, height: 16)
                .opacity(row.deleted == nil ? 1 : 0.55)
            Text(row.name).lineLimit(1).truncationMode(.middle)
                .foregroundStyle(row.deleted == nil ? .primary : .secondary)
            if row.deleted != nil {
                // On a selected row (accent background) the badge turns white, as in the design.
                let onAccent = prominence == .increased
                Text("Supprimé").font(.caption2.weight(.semibold))
                    .padding(.horizontal, 7).padding(.vertical, 1)
                    .foregroundStyle(onAccent ? Color.white : ParalaXTheme.warning)
                    .background(onAccent ? Color.white.opacity(0.24) : ParalaXTheme.warning.opacity(0.14), in: Capsule())
            } else if marked {
                Image(systemName: "icloud.slash").font(.caption).foregroundStyle(.tertiary).help("Hors d’iCloud")
                    .accessibilityLabel("Hors d’iCloud")
            }
        }
    }
}

/// Revenir au …: previews what the folder was at a date (from each file's history), then applies it.
private struct FolderRevertPanel: View {
    @Bindable var model: RestoreModel
    let folder: String
    @State private var date = Calendar.current.date(byAdding: .day, value: -1, to: .now) ?? .now
    @State private var confirming = false

    private var plan: RevertPlan? { model.revertPlan.flatMap { $0.folder == folder && $0.date == date ? $0 : nil } }
    private var name: String { folder.isEmpty ? model.job.localRoot.lastPathComponent : String(folder.split(separator: "/").last ?? "") }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 12) {
                FileIcon(name: name, isDir: true).frame(width: 48, height: 48)
                VStack(alignment: .leading, spacing: 2) {
                    Text(name).font(.headline)
                    Text("Revenir à l’état d’une date").font(.caption).foregroundStyle(.secondary)
                }
            }
            DatePicker("Revenir au", selection: $date, in: ...Date.now, displayedComponents: [.date, .hourAndMinute])
            // Own key: "Aperçu" alone is the Backups tab (Overview); this one is a preview (Preview).
            Button(String(localized: "revert.preview", defaultValue: "Aperçu")) {
                model.start { await model.analyzeRevert(folder, at: date) }
            }
                .disabled(model.busy)
            if let plan {
                List {
                    section("À remettre comme à cette date", plan.revert.map {
                        ($0.path, $0.version.date.map { String(localized: "version du \(restoreDate($0))") } ?? "")
                    }, symbol: "clock.arrow.circlepath")
                    section("À récupérer", plan.recover.map { ($0.path, String(localized: "supprimé le \(restoreDate($0.removedAt))")) },
                            symbol: "trash")
                    section("Laissés tels quels : pas de version à cette date", plan.absent.map { ($0, "") },
                            symbol: "minus.circle")
                    section("Non analysés", plan.failed.map { ($0, "") }, symbol: "exclamationmark.triangle")
                }
                .listStyle(.plain)
                .scrollContentBackground(.hidden)
                Text("\(plan.unchanged) fichiers inchangés")
                    .font(.caption).foregroundStyle(.secondary)
            } else {
                Spacer()
            }
            if model.busy {
                HStack(spacing: 6) {
                    ProgressView().controlSize(.small)
                    if let p = model.progress { Text(p).font(.caption).lineLimit(1) }
                    Spacer()
                    Button("Annuler") { model.cancel() }.controlSize(.small)
                }
            }
            if let e = model.error { Text(e).font(.caption).foregroundStyle(.red).textSelection(.enabled) }
            if let d = model.done { Text(d).font(.caption).foregroundStyle(ParalaXTheme.success) }
            Button { confirming = true } label: { Text("Appliquer").frame(maxWidth: .infinity) }
                .buttonStyle(ModalButtonStyle(prominent: true))
                .disabled(model.busy || plan?.isEmpty != false)
        }
        .padding(18)
        .confirmationDialog(confirmTitle, isPresented: $confirming, titleVisibility: .visible) {
            Button("Appliquer") { model.start { await model.applyRevert() } }
        } message: {
            Text("Les versions actuelles restent dans l’historique du NAS. Les fichiers créés depuis ne sont pas touchés.")
        }
    }

    private var confirmTitle: String {
        guard let plan else { return "" }
        let parts = [plan.revert.isEmpty ? nil : String(localized: "remettre \(plan.revert.count) fichiers"),
                     plan.recover.isEmpty ? nil : String(localized: "récupérer \(plan.recover.count) éléments")].compactMap { $0 }
        let what = parts.count == 2 ? String(localized: "\(parts[0]) et \(parts[1])") : parts.first ?? ""
        return String(localized: "Dans \(name), \(what) comme au \(longDate(plan.date)) ?")
    }

    /// Paths shown relative to the folder.
    @ViewBuilder private func section(_ title: LocalizedStringResource, _ rows: [(path: String, detail: String)], symbol: String) -> some View {
        if !rows.isEmpty {
            Section(String(localized: title) + " (\(rows.count))") {
                ForEach(rows, id: \.path) { r in
                    Label {
                        VStack(alignment: .leading, spacing: 1) {
                            Text(folder.isEmpty ? r.path : String(r.path.dropFirst(folder.count + 1)))
                                .lineLimit(1).truncationMode(.middle)
                            if !r.detail.isEmpty { Text(r.detail).font(.caption).foregroundStyle(.secondary) }
                        }
                    } icon: { Image(systemName: symbol).foregroundStyle(.secondary) }
                }
            }
        }
    }
}

/// Asked once: DSM restores deleted items (the sync protocol cannot). The account and the device token DSM returns
/// are saved in the Keychain, so later restores log in without a code. Content types let AutoFill offer the
/// Passwords app's entries (picked by hand: a LAN host has no associated domain).
private struct DSMLoginSheet: View {
    @Bindable var model: RestoreModel
    @State var user: String
    @State private var password = ""
    @State private var otp = ""
    @State private var askOTP = false
    @State private var message: String?
    @State private var working = false

    init(model: RestoreModel, user: String) {
        self.model = model
        _user = State(initialValue: user)
    }

    var body: some View {
        ModalShell(systemImage: "server.rack", subtitle: String(localized: "Compte enregistré dans le trousseau")) {
            Text("Connexion à DSM")
        } content: {
            VStack(alignment: .leading, spacing: 12) {
                Text("Pour récupérer un élément supprimé, Swiftology le restaure d’abord sur le NAS, ce qui passe par DSM. Swiftology garde ce compte dans le trousseau : la question n’est posée qu’une fois.")
                    .font(.callout).foregroundStyle(ParalaXTheme.label).fixedSize(horizontal: false, vertical: true)
                Form {
                    TextField("Utilisateur", text: $user).textContentType(.username)
                    SecureField("Mot de passe", text: $password).textContentType(.password)
                    if askOTP {
                        TextField("Code de vérification", text: $otp, prompt: Text("123456")).textContentType(.oneTimeCode)
                    }
                }
                if let message { Text(message).font(.callout).foregroundStyle(.red) }
                Spacer(minLength: 0)
            }
            .padding(20)
        } footer: {
            if working { ProgressView().controlSize(.small) }
            Spacer()
            Button("Annuler") { model.askDSMLogin = false }.keyboardShortcut(.cancelAction)
                .buttonStyle(ModalButtonStyle())
            Button("Se connecter") { Task { await submit() } }
                .keyboardShortcut(.defaultAction)
                .buttonStyle(ModalButtonStyle(prominent: true))
                .disabled(working || user.isEmpty || password.isEmpty || askOTP && otp.isEmpty)
        }
        .modalSizing(.form)
    }

    private func submit() async {
        working = true
        defer { working = false }
        switch await model.dsmLogin(user: user, password: password, otp: askOTP ? otp : nil) {
        case nil: break  // the sheet closes: askDSMLogin is cleared
        case .otpRequired:
            (askOTP, message) = (true, askOTP ? String(localized: "Code de vérification incorrect.") : nil)
        case .authFailed(404):
            message = String(localized: "Code de vérification incorrect ou expiré.")
        case .authFailed(400):
            message = String(localized: "Identifiant ou mot de passe incorrect.")
        case .authFailed(let code), .api(let code):
            message = String(localized: "DSM a refusé la connexion (code \(code)).")
        default:
            message = String(localized: "DSM a refusé la connexion.")
        }
    }
}

/// One folder of the sidebar tree, tagged with its path for the list selection; deleted folders are muted.
private struct FolderTreeRow: View {
    let node: FolderNode
    let root: URL
    var name: String?
    /// Backed-up file count, shown on the job's root row.
    var count: Int?
    @Binding var expanded: Set<String>

    var body: some View {
        if node.children.isEmpty {
            label
        } else {
            DisclosureGroup(isExpanded: Binding(get: { expanded.contains(node.path) },
                                                set: { if $0 { expanded.insert(node.path) } else { expanded.remove(node.path) } })) {
                ForEach(node.children) { FolderTreeRow(node: $0, root: root, expanded: $expanded) }
            } label: { label }
        }
    }

    private var label: some View {
        Label {
            HStack(spacing: 4) {
                Text(name ?? node.name).foregroundStyle(node.deleted ? .secondary : .primary)
                if !node.deleted, !node.path.isEmpty, ICloudGuard.isMarked(root.appending(path: node.path)) {
                    Image(systemName: "icloud.slash").font(.caption).foregroundStyle(.tertiary).help("Hors d’iCloud")
                        .accessibilityLabel("Hors d’iCloud")
                }
                if let count {
                    Spacer()
                    Text(frNumber(count)).font(.caption).foregroundStyle(.secondary).monospacedDigit()
                        .help("Fichiers sauvegardés")
                        .accessibilityLabel("\(count) fichiers sauvegardés")
                }
            }
        } icon: {
            // Live folders keep the sidebar's accent tint, as in the design; deleted ones are muted.
            if node.deleted { Image(systemName: "trash").foregroundStyle(.secondary) } else { Image(systemName: "folder") }
        }
        .tag(node.path)
    }
}

private struct RestoreDetail: View {
    @Bindable var model: RestoreModel
    @State private var confirming: FileRow?
    @State private var comparing: ComparePair?

    var body: some View {
        if let row = model.selected, !(row.isDir && row.deleted == nil) {
            content(row)
        } else {
            // A live folder, or the folder shown when nothing is selected.
            FolderRevertPanel(model: model, folder: model.selected?.path ?? model.folder)
        }
    }

    private func content(_ row: FileRow) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 12) {
                FileIcon(name: row.name, isDir: row.isDir).frame(width: 24, height: 24)
                    .opacity(row.deleted == nil ? 1 : 0.6)
                    .frame(width: 40, height: 40).background(ParalaXTheme.tint, in: RoundedRectangle(cornerRadius: 11))
                VStack(alignment: .leading, spacing: 2) {
                    Text(row.name).font(.system(size: 14, weight: .semibold)).textSelection(.enabled)
                    Text(subtitle(row)).font(.system(size: 12)).foregroundStyle(ParalaXTheme.label)
                }
            }
            if let d = row.deleted {
                Text("Supprimé le \(longDate(d.removedAt)). Il reste dans la corbeille du NAS tant que sa durée de conservation n’est pas écoulée.")
                    .font(.callout).padding(10).frame(maxWidth: .infinity, alignment: .leading)
                    .background(ParalaXTheme.warning.opacity(0.12), in: RoundedRectangle(cornerRadius: 10))
            }
            if row.isDir {
                Spacer()
            } else {
                HStack {
                    SectionHeader("Historique des versions")
                    if model.loadingVersions { ProgressView().controlSize(.mini) }
                    Spacer()
                    if !model.versions.isEmpty {
                        Text(verbatim: "\(model.versions.count)").font(.caption).foregroundStyle(.secondary).monospacedDigit()
                    }
                }
                // Not a List: its selection highlight cannot be removed, and only the dot marks the selected version.
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(model.versions) { v in
                            let selected = v.id == model.selectedVersion
                            Button { model.selectedVersion = v.id } label: {
                                VersionTimelineRow(version: v, selected: selected, first: v.id == model.versions.first?.id,
                                                   last: v.id == model.versions.last?.id)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityAddTraits(selected ? .isSelected : [])
                        }
                    }
                }
                // The list takes the height the actions leave, and shows its scroller: older versions are below.
                .scrollIndicators(.visible)
                .frame(minHeight: 160, maxHeight: .infinity)
                .layoutPriority(1)
                .focusable().focusEffectDisabled()
                .onMoveCommand { direction in
                    guard let i = model.versions.firstIndex(where: { $0.id == model.selectedVersion }) else { return }
                    let next = direction == .up ? i - 1 : direction == .down ? i + 1 : i
                    if model.versions.indices.contains(next) { model.selectedVersion = model.versions[next].id }
                }
            }
            if model.busy {
                HStack(spacing: 6) {
                    ProgressView().controlSize(.small)
                    if let p = model.progress { Text(p).font(.caption).lineLimit(1) }
                    Spacer()
                    Button("Annuler") { model.cancel() }.controlSize(.small)
                }
            }
            if let e = model.error {
                Text(e).font(.caption).foregroundStyle(.red).textSelection(.enabled)
            }
            actions(row)
        }
        .padding(18)
        .frame(maxHeight: .infinity, alignment: .top)
        .confirmationDialog(confirmTitle, isPresented: Binding(get: { confirming != nil }, set: { if !$0 { confirming = nil } }),
                            titleVisibility: .visible, presenting: confirming) { row in
            if row.deleted != nil {
                Button("Récupérer") { model.start { await model.recover(row) } }
            } else if let v = model.version {
                Button("Restaurer") { model.start { await model.restore(row, v) } }
            }
        } message: { row in
            row.deleted == nil ? Text("La version actuelle reste dans l’historique du NAS.")
                : Text("Il est d’abord restauré sur le NAS, puis écrit à son emplacement d’origine sur le Mac.")
        }
        .sheet(item: $comparing) { CompareSheet(model: model, row: row, pair: $0) }
    }

    @ViewBuilder private func actions(_ row: FileRow) -> some View {
        let live = row.deleted == nil
        if !(live && row.isDir) {
            VStack(spacing: 8) {
                // The label fills the width: a frame on the Button itself would not stretch its bezel on macOS.
                Button { confirming = row } label: {
                    (live ? (model.version?.isCurrent == true ? Text("Version actuelle") : Text("Restaurer cette version")) : Text("Récupérer"))
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(ModalButtonStyle(prominent: true))
                .disabled(model.busy || live && model.version?.isCurrent != false)
                // ponytail: no Coup d’œil button; Quick Look of an old version needs a download to a temp file first.
                if live && !row.isDir {
                    Button { saveCopy(row) } label: { Text("Enregistrer une copie…").frame(maxWidth: .infinity) }
                        .buttonStyle(ModalButtonStyle())
                        .disabled(model.busy || live && model.version == nil)
                    // ponytail: not for a deleted file (the NAS serves it only once restored), as Enregistrer une copie.
                    if mayBeText(row.name), let pair = comparePair(model.versions, selected: model.version) {
                        Button { comparing = pair } label: {
                            (pair.new.id == model.version?.id ? Text("Comparer avec la version précédente") : Text("Comparer avec la version actuelle"))
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(ModalButtonStyle())
                        .disabled(model.busy)
                    }
                }
            }
        }
    }

    private func subtitle(_ row: FileRow) -> String {
        let count = model.versionCounts[row.path].map { String(localized: "\($0) versions") }
        return [row.size.map { bytes($0) }, count].compactMap { $0 }.joined(separator: " · ")
    }

    private var confirmTitle: String {
        guard let row = confirming else { return "" }
        if let d = row.deleted {
            if d.kind == .dir {
                let below = d.path + "/"
                let n = model.deleted.count { $0.kind == .file && $0.path.hasPrefix(below) }
                return n == 0 ? String(localized: "Récupérer le dossier \(row.name) à son emplacement d’origine ?")
                    : n == 1 ? String(localized: "Récupérer le fichier de \(row.name) à son emplacement d’origine ?")
                    : String(localized: "Récupérer les \(n) fichiers de \(row.name) à leur emplacement d’origine ?")
            }
            return String(localized: "Récupérer \(row.name) à son emplacement d’origine ?")
        }
        let when = model.version?.date.map { longDate($0) } ?? String(localized: "version \(model.version?.syncId ?? 0)")
        return String(localized: "Remplacer la version actuelle de \(row.name) par celle du \(when) ?")
    }

    private func saveCopy(_ row: FileRow) {
        let v = model.version
        let panel = NSSavePanel()
        panel.nameFieldStringValue = copyName(row.name, date: v?.date ?? row.deleted?.removedAt ?? .now)
        let folder = model.job.localRoot.appending(path: parentOf(row.path), directoryHint: .isDirectory)
        panel.directoryURL = exists(folder) ? folder : model.job.localRoot
        panel.begin { response in
            guard response == .OK, let url = panel.url else { return }
            model.start { await model.saveCopy(row, v, to: url) }
        }
    }
}

/// One version in the inspector timeline: a dot on a vertical line (accent when selected), the date, an "Actuelle"
/// badge, then size and device.
private struct VersionTimelineRow: View {
    let version: VersionRow
    let selected: Bool
    let first: Bool
    let last: Bool

    var body: some View {
        let dot = selected ? ParalaXTheme.accent : Color(nsColor: .tertiaryLabelColor)
        let line = ParalaXTheme.separator
        HStack(alignment: .top, spacing: 10) {
            ZStack(alignment: .top) {
                VStack(spacing: 0) {
                    Rectangle().fill(first ? Color.clear : line).frame(width: 1.5, height: 14)
                    Rectangle().fill(last ? Color.clear : line).frame(width: 1.5).frame(maxHeight: .infinity)
                }
                Circle().fill(selected ? dot : Color(nsColor: .controlBackgroundColor))
                    .overlay(Circle().strokeBorder(dot, lineWidth: 1.5))
                    .frame(width: 9, height: 9).padding(.top, 10)
            }
            .frame(width: 10)
            .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(version.date.map { restoreDate($0) } ?? String(localized: "Version \(version.syncId)"))
                        .fontWeight(selected ? .semibold : .regular)
                        .foregroundStyle(selected ? ParalaXTheme.text : Color.primary)
                    if version.isCurrent {
                        CapsuleBadge(text: String(localized: "Actuelle"), foreground: ParalaXTheme.accent, background: ParalaXTheme.field)
                    }
                }
                Text([version.size.map { bytes($0) }, version.device.isEmpty ? nil : version.device].compactMap { $0 }
                    .joined(separator: " · "))
                    .font(.caption).foregroundStyle(selected ? ParalaXTheme.label : Color.secondary)
            }
            .padding(.horizontal, 8).padding(.vertical, 5)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .fixedSize(horizontal: false, vertical: true)  // the line fills the row's height
        .accessibilityElement(children: .combine)
    }
}

/// Comparer: a unified diff of two versions of a text file, changes with three lines of context.
private struct CompareSheet: View {
    @Environment(\.dismiss) private var dismiss
    let model: RestoreModel
    let row: FileRow
    let pair: ComparePair
    @State private var lines: [DiffLine]?
    @State private var failure: String?

    var body: some View {
        ModalShell(systemImage: "doc.on.doc", subtitle: "\(name(pair.old)) → \(name(pair.new))") {
            Text("Comparer \(row.name)")
        } content: {
            if let failure {
                ContentUnavailableView("Comparaison impossible", systemImage: "doc.questionmark", description: Text(failure))
            } else if let lines, lines.isEmpty {
                ContentUnavailableView("Aucune différence", systemImage: "equal",
                                       description: Text("Le texte de ces deux versions est identique."))
            } else if let lines {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(lines.indices, id: \.self) { i in line(lines[i]) }
                    }
                    .padding(.vertical, 8)
                }
            } else {
                ProgressView("Téléchargement des deux versions…")
            }
        } footer: {
            Spacer()
            Button("Fermer") { dismiss() }.keyboardShortcut(.defaultAction).buttonStyle(ModalButtonStyle(prominent: true))
        }
        .modalSizing(.wide)
        .task {
            do { lines = try await model.compare(row, pair) } catch is CancellationError {} catch { failure = restoreErrorMessage(error) }
        }
    }

    private func name(_ v: VersionRow) -> String {
        let date = v.date.map { restoreDate($0) } ?? String(v.syncId)
        return v.isCurrent ? String(localized: "Version du \(date) (actuelle)") : String(localized: "Version du \(date)")
    }

    @ViewBuilder private func line(_ line: DiffLine) -> some View {
        if case .gap(let count) = line.kind {
            Text("\(count) lignes identiques")
                .font(.caption).foregroundStyle(ParalaXTheme.label)
                .frame(maxWidth: .infinity).padding(.vertical, 4).background(ParalaXTheme.track)
        } else {
            let (sign, tint): (String, Color) = switch line.kind {
            case .added: ("+", ParalaXTheme.success)
            case .removed: ("−", .red)
            default: (" ", .clear)
            }
            HStack(alignment: .top, spacing: 8) {
                Group {
                    Text(line.old.map(String.init) ?? "").frame(width: 44, alignment: .trailing)
                    Text(line.new.map(String.init) ?? "").frame(width: 44, alignment: .trailing)
                }
                .foregroundStyle(ParalaXTheme.label)
                Text(sign).foregroundStyle(tint)
                // An empty Text has no height.
                Text(line.text.isEmpty ? " " : line.text).textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .font(.system(size: 12, design: .monospaced))
            .padding(.horizontal, 12).padding(.vertical, 1)
            .background(tint.opacity(0.14))
            .accessibilityElement(children: .combine)
        }
    }
}
