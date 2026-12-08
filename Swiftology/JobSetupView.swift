import AppKit
import ParalaXSwiftUI
import SwiftologyEngine
import SwiftUI

/// Local folder, NAS folder, exclusions, iCloud option, deletion threshold.
struct JobSetupView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismissWindow) private var dismissWindow
    @State private var browser: NASBrowser?
    @State private var localRoot: URL?
    @State private var extra = ""
    @State private var iCloud = true
    @State private var threshold = 500
    @State private var firstSyncPolicy = JobConfig.FirstSyncPolicy.mirrorMac
    @State private var backupGit = true
    @State private var newFolder = ""
    @State private var askingFolderName = false
    @State private var existing: [String] = []
    @State private var confirmExisting = false
    @State private var saving = false
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Form {
                Section("Dossier du Mac") {
                    HStack {
                        Text(localRoot?.path ?? String(localized: "Aucun dossier choisi")).lineLimit(1).truncationMode(.middle)
                            .foregroundStyle(localRoot == nil ? .secondary : .primary)
                        Spacer()
                        Button("Choisir…", action: pickFolder)
                    }
                }
                Section("Dossier du NAS") {
                    if let browser {
                        List(selection: Bindable(browser).selection) {
                            ForEach(browser.roots) { FolderRow(folder: $0, browser: browser) }
                        }
                        .frame(height: 200)
                        HStack {
                            Text(browser.selected.map { remoteRoot($0.path) } ?? String(localized: "Aucun dossier choisi"))
                                .foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                            Spacer()
                            Button("Nouveau dossier") { askingFolderName = true }.disabled(browser.selected == nil)
                        }
                        #if DEBUG
                        // Development builds only: outside the developer sandbox (DevSandbox, default drives/test).
                        if let f = browser.selected, !JobConfig(id: "", localRoot: URL(filePath: "/"), viewId: f.viewId,
                                                                 remoteRoot: remoteRoot(f.path)).isTestSandbox {
                            Text("Hors de drives/test : la sauvegarde écrira dans des données réelles.")
                                .font(.caption).foregroundStyle(ParalaXTheme.warning)
                        }
                        #endif
                        if let e = browser.error { Text(e).font(.caption).foregroundStyle(.red) }
                    }
                }
                Section("Exclusions") {
                    // The engine always applies the presets (Exclusions(job:)); shown so the user knows.
                    ForEach(JobConfig.presets.filter { $0 != ".git/" }, id: \.self) { Toggle($0, isOn: .constant(true)).disabled(true) }
                    TextEditor(text: $extra).font(.body.monospaced()).frame(height: 54)
                    Text("Autres motifs, un par ligne (style .gitignore : *.tmp, build/).").font(.caption).foregroundStyle(.secondary)
                }
                Section {
                    FirstSyncPicker(policy: $firstSyncPolicy)
                    Toggle("Sauvegarder les dépôts Git (.git)", isOn: $backupGit)
                    Toggle("Télécharger les fichiers iCloud non présents sur ce Mac pour les sauvegarder", isOn: $iCloud)
                    Stepper("Demander confirmation au-delà de \(threshold) suppressions ou remplacements",
                            value: $threshold, in: 0...100_000)
                    Text("La sauvegarde sera enregistrée à l’arrêt. Vérifiez ses règles dans Sauvegardes avant de l’activer.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            .formStyle(.grouped)
            if let error { Text(error).foregroundStyle(.red).padding(.horizontal) }
            HStack {
                Spacer()
                Button("Annuler") { dismissWindow(id: "setup") }.keyboardShortcut(.cancelAction)
                Button("Enregistrer") { Task { await save(confirmed: false) } }
                    .keyboardShortcut(.defaultAction)
                    .disabled(localRoot == nil || browser?.selected == nil || saving)
            }
            .padding([.horizontal, .bottom])
        }
        .frame(width: 560, height: 780)
        .task {
            guard browser == nil, let session = model.session else { return }
            let b = NASBrowser(session: session)
            browser = b
            await b.loadRoots()
        }
        .alert("Nouveau dossier", isPresented: $askingFolderName) {
            TextField("Nom", text: $newFolder)
            Button("Annuler", role: .cancel) {}
            Button("Créer") {
                guard let browser, let f = browser.selected else { return }
                let name = newFolder
                newFolder = ""
                Task { await browser.mkdir(name, in: f) }
            }
        }
        .alert("Ce dossier contient déjà des fichiers", isPresented: $confirmExisting) {
            Button("Annuler", role: .cancel) {}
            Button("Continuer") { Task { await save(confirmed: true) } }
        } message: {
            Text(existing.prefix(10).joined(separator: ", ") + (existing.count > 10 ? String(localized: "… (\(existing.count) éléments)") : "")
                + "\n\n" + String(localized: "Le Mac remplacera les fichiers différents. La politique choisie détermine si les fichiers présents uniquement sur le NAS seront conservés ou supprimés. Rien ne démarre à l’enregistrement."))
        }
    }

    private func pickFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.prompt = String(localized: "Choisir")
        NSApp.activate()
        if panel.runModal() == .OK { localRoot = panel.url }
    }

    private func save(confirmed: Bool) async {
        guard let localRoot, let browser, let f = browser.selected else { return }
        saving = true
        error = nil
        defer { saving = false }
        if !confirmed {
            do {
                existing = try await browser.contents(f)
            } catch {
                self.error = loginErrorMessage(error).message
                return
            }
            if !existing.isEmpty { return confirmExisting = true }
        }
        let job = JobConfig(id: "job-" + UUID().uuidString.prefix(8).lowercased(), localRoot: localRoot,
                            viewId: f.viewId, remoteRoot: remoteRoot(f.path),
                            exclusions: extra.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
                                .filter { !$0.isEmpty },
                            downloadICloudFiles: iCloud, deletionThreshold: threshold, backupGit: backupGit,
                            firstSyncPolicy: firstSyncPolicy, enabled: false)
        do {
            try model.addJob(job)
            dismissWindow(id: "setup")
        } catch {
            self.error = String(localized: "Impossible d’enregistrer la sauvegarde : \(error.localizedDescription)")
        }
    }
}

struct FolderRow: View {
    let folder: NASBrowser.Folder
    let browser: NASBrowser

    var body: some View {
        DisclosureGroup(isExpanded: Binding(get: { browser.expanded.contains(folder.id) },
                                            set: { if $0 { browser.expand(folder) } else { _ = browser.expanded.remove(folder.id) } })) {
            ForEach(browser.children[folder.id] ?? []) { FolderRow(folder: $0, browser: browser) }
        } label: {
            Label(folder.name, systemImage: folder.path == "/" ? "externaldrive" : "folder")
        }
        .tag(folder.id)
    }
}
