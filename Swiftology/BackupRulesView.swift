import AppKit
import ParalaXSwiftUI
import SwiftologyEngine
import SwiftUI

/// Règles: what the NAS backup leaves out, and what the iCloud guard keeps on the Mac (Backups.dc.html). Every
/// change goes into the draft; Analyser measures the draft's rules (metadata only, nothing changes).
struct RulesTab: View {
    @Environment(AppModel.self) private var model
    /// The saved config.
    let job: JobConfig
    @Binding var draft: JobConfig
    let dirty: Bool

    @State private var scan: RuleScanResult?
    @State private var scanDate: Date?
    @State private var scanTask: Task<Void, Never>?
    /// Suggestions put aside with Ignorer, as "nas:<pattern>" / "ic:<pattern>".
    @State private var dismissed: Set<String> = []
    @State private var ruleText = ""
    @State private var icloudRuleText = ""
    @State private var sweep: ICloudGuard.Sweep?
    @State private var sweepDate: Date?
    @State private var sweeping = false
    @State private var folderError: String?
    /// After Appliquer: marked folders no rule matches any more, offered back to iCloud in a sheet.
    @State private var releases: [ICloudGuard.Release] = []

    private var name: String { job.localRoot.lastPathComponent }

    var body: some View {
        VStack(alignment: .leading, spacing: 24) {
            nasSection
            icloudSection
        }
        .onDisappear { scanTask?.cancel() }
        .sheet(isPresented: Binding(get: { !releases.isEmpty }, set: { if !$0 { releases = [] } })) {
            if let g = ICloudGuard(job: job) { ReleaseSheet(guardian: g, releases: releases) { releases = [] } }
        }
    }

    // MARK: scan

    private var analyzeControl: some View {
        Group {
            if scanTask != nil {
                HStack(spacing: 6) {
                    ProgressView().controlSize(.small)
                    Button("Annuler") { scanTask?.cancel() }
                }
            } else {
                Button("Analyser", systemImage: "magnifyingglass") { analyze() }
                    .help("Mesure ce que chaque règle exclut et propose des dossiers à exclure. Rien n’est modifié.")
            }
        }
    }

    private func analyze() {
        let config = draft
        scanTask = Task {
            let result = await model.scanRules(config)
            // A cancelled walk is incomplete: keep the previous analysis.
            if !result.cancelled { (scan, scanDate) = (result, .now) }
            scanTask = nil
        }
    }

    private var scanLine: (text: String, color: Color) {
        if scanTask != nil { return (String(localized: "Analyse en cours…"), .secondary) }
        guard let scan, let scanDate else { return (String(localized: "Pas encore analysé"), .secondary) }
        if scan.unreadable == [""] { return (String(localized: "Analyse impossible : le dossier ne peut pas être lu."), .red) }
        let when = String(localized: "Analysé \(relativeTime(scanDate))")
        if !scan.unreadable.isEmpty {
            let n = scan.unreadable.count
            return (String(localized: "\(when) · analyse partielle, \(String(localized: "\(n) éléments illisibles"))"), ParalaXTheme.warning)
        }
        return (String(localized: "\(when) · \(frNumber(scan.examined)) éléments examinés"), .secondary)
    }

    private func metric(_ m: RuleScanMatch?) -> String {
        m.map { String(localized: "\(frNumber($0.files)) fichiers · \(bytes($0.bytes))") } ?? String(localized: "non analysé")
    }

    private func folders(_ m: RuleScanMatch?) -> String {
        m.map { $0.folders > 0 ? " · " + String(localized: "\($0.folders) dossiers") : "" } ?? ""
    }

    /// "dossier, à tout niveau" for a pattern typed or picked by hand.
    private func reading(_ p: String) -> String {
        patternMeaning(p).hint
    }

    private func bar(_ value: Int64, max: Int64) -> Double? {
        value > 0 ? Swift.max(Double(value) / Double(Swift.max(max, 1)), 0.03) : nil
    }

    // MARK: NAS

    private var nasSection: some View {
        let match = { (p: String) in scan?.nasRules.first { $0.pattern == p } }
        let otherPresets = JobConfig.presets.filter { $0 != ".git/" }
        let measured = otherPresets.filter { (match($0)?.files ?? 0) > 0 || (match($0)?.folders ?? 0) > 0 }
        let silent = otherPresets.filter { !measured.contains($0) }
        let custom = draft.exclusions
        let suggestions = (scan?.nasSuggestions ?? []).filter {
            !draft.exclusions.contains($0.pattern) && !dismissed.contains("nas:" + $0.pattern)
        }
        let maxFiles = Int64(([".git/"] + measured + custom).compactMap { match($0)?.files }.max() ?? 0)
        let maxAll = Swift.max(maxFiles, Int64(suggestions.map(\.files).max() ?? 0))
        let gitOn = !draft.backupGit
        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                Image(systemName: "server.rack").foregroundStyle(.secondary).accessibilityHidden(true)
                Text("Exclus du NAS").font(.title3.weight(.semibold))
                Text(scanLine.text).font(.caption).foregroundStyle(scanLine.color).frame(maxWidth: .infinity, alignment: .leading)
                analyzeControl
            }
            VStack(spacing: 0) {
                RuleRow(pattern: ".git/", label: (gitOn ? String(localized: "Dépôts Git") : String(localized: "Dépôts Git sauvegardés sur le NAS")) + folders(match(".git/")),
                        fraction: gitOn ? bar(Int64(match(".git/")?.files ?? 0), max: maxAll) : nil,
                        metric: gitOn ? metric(match(".git/")) : "", on: gitOn) {
                    Toggle("Exclure .git/ du NAS", isOn: Binding(get: { gitOn }, set: { draft.backupGit = !$0 }))
                        .toggleStyle(.switch).labelsHidden().controlSize(.small)
                } trailing: { EmptyView() }
                ForEach(measured, id: \.self) { p in
                    Divider()
                    RuleRow(pattern: p, label: String(localized: "Exclu d’office") + folders(match(p)),
                            fraction: bar(Int64(match(p)?.files ?? 0), max: maxAll), metric: metric(match(p)), on: true) {
                        Image(systemName: "lock.fill").foregroundStyle(.secondary).help("Exclu d’office, toujours actif")
                            .accessibilityLabel("Exclu d’office")
                    } trailing: { EmptyView() }
                }
                ForEach(custom, id: \.self) { p in
                    Divider()
                    RuleRow(pattern: p, label: String(localized: "Ajouté à la main · \(reading(p))") + folders(match(p)),
                            fraction: bar(Int64(match(p)?.files ?? 0), max: maxAll), metric: metric(match(p)), on: true) {
                        Image(systemName: "line.3.horizontal.decrease.circle").foregroundStyle(.tint).accessibilityHidden(true)
                    } trailing: {
                        HStack(spacing: 6) {
                            if !job.exclusions.contains(p) { NewBadge() }
                            Button("Retirer \(p)", systemImage: "xmark") { draft.exclusions.removeAll { $0 == p } }
                                .labelStyle(.iconOnly).buttonStyle(.borderless).foregroundStyle(.secondary)
                        }
                    }
                }
                if !suggestions.isEmpty {
                    Divider()
                    suggestionHeader("\(suggestions.count) dossiers remplis de petits fichiers", "Tout exclure") {
                        draft.exclusions += suggestions.map(\.pattern)
                    }
                    ForEach(suggestions, id: \.pattern) { g in
                        Divider()
                        RuleRow(pattern: g.pattern, label: String(localized: "\(g.folders) dossiers"),
                                fraction: bar(Int64(g.files), max: maxAll), metric: metric(g), on: false) {
                            Button("Exclure \(g.pattern)", systemImage: "plus.circle.fill") { draft.exclusions.append(g.pattern) }
                                .labelStyle(.iconOnly).buttonStyle(.borderless).font(.title3).foregroundStyle(.tint)
                        } trailing: {
                            Button("Ignorer") { dismissed.insert("nas:" + g.pattern) }.buttonStyle(.borderless)
                                .accessibilityLabel("Ignorer la suggestion \(g.pattern)")
                        }
                        .background(.blue.opacity(0.04))
                    }
                }
                Divider()
                manualField($ruleText, into: $draft.exclusions, taken: draft.effectivePresets,
                            prompt: "Ajouter un motif…  ex. *.log, build/") {
                    Text("+ \(silent.count) fichiers système exclus d’office").font(.caption).foregroundStyle(.secondary)
                        .help(silent.joined(separator: ", "))
                }
            }
            .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(.separator))
        }
    }

    /// A pattern typed by hand (Exclusions syntax), added to `list` unless it is already there or in `taken`.
    private func manualField(_ entry: Binding<String>, into list: Binding<[String]>, taken: [String], prompt: LocalizedStringKey,
                             @ViewBuilder note: () -> some View = { EmptyView() }) -> some View {
        let text = entry.wrappedValue.trimmingCharacters(in: .whitespaces)
        let read = patternReading(text)
        let duplicate = list.wrappedValue.contains(text) || taken.contains(text)
        let canAdd = !text.isEmpty && read.ok && !duplicate
        let add = { if canAdd { list.wrappedValue.append(text); entry.wrappedValue = "" } }
        return VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 10) {
                TextField("Ajouter un motif", text: entry, prompt: Text(prompt))
                    .font(.callout.monospaced()).textFieldStyle(.roundedBorder).onSubmit(add)
                Button("Ajouter", action: add).disabled(!canAdd)
                note()
            }
            if !text.isEmpty {
                Text(duplicate ? String(localized: "Déjà dans la liste.") : read.hint).font(.caption)
                    .foregroundStyle(duplicate ? ParalaXTheme.warning : read.ok ? Color.secondary : Color.red)
            }
        }
        .padding(.horizontal, 12).padding(.vertical, 8)
        .background(.quaternary.opacity(0.3))
    }

    private func suggestionHeader(_ title: LocalizedStringKey, _ allLabel: LocalizedStringKey, all: @escaping () -> Void) -> some View {
        HStack {
            Text(title).font(.callout.weight(.semibold)).foregroundStyle(.tint)
            Spacer()
            Button(allLabel, action: all).buttonStyle(.borderedProminent).controlSize(.small)
        }
        .padding(.horizontal, 12).padding(.vertical, 8)
        .background(.blue.opacity(0.07))
    }

    // MARK: iCloud

    @ViewBuilder private var icloudSection: some View {
        let inICloud = model.isInICloud(job.localRoot)
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                Image(systemName: "icloud").foregroundStyle(.secondary).accessibilityHidden(true)
                Text("Gardés hors d’iCloud").font(.title3.weight(.semibold))
                (inICloud ? Text("Restent sur le Mac, toujours sauvegardables sur le NAS") : Text(verbatim: "")).font(.caption)
                    .foregroundStyle(.secondary).frame(maxWidth: .infinity, alignment: .leading)
                if inICloud {
                    Picker("Protection iCloud", selection: $draft.icloudGuard) {
                        Text("Auto").tag(Bool?.none)
                        Text("Activée").tag(Bool?.some(true))
                        Text("Désactivée").tag(Bool?.some(false))
                    }
                    .pickerStyle(.segmented).labelsHidden().fixedSize()
                    analyzeControl
                }
            }
            if inICloud {
                icloudRules
            } else {
                Label("Ce dossier n’est pas dans iCloud Drive : rien à protéger.", systemImage: "icloud.slash")
                    .font(.callout).foregroundStyle(.secondary).padding(.horizontal, 14).padding(.vertical, 12)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 12))
            }
        }
    }

    private var icloudRules: some View {
        let active = draft.icloudGuard ?? true
        // A sweep after the scan makes its marked/unmarked counts stale: statuses are hidden until the next scan.
        let fresh = (scanDate ?? .distantPast) > (sweepDate ?? .distantPast)
        let match = { (p: String) in scan?.icloudRules.first { $0.pattern == p } }
        let presets = ICloudGuard.presets
        let measured = presets.filter { draft.icloudIgnore.contains($0) && (match($0)?.folders ?? 0) > 0 }
        let others = presets.filter { !measured.contains($0) }
        let custom = draft.icloudIgnore.filter { !presets.contains($0) }
        let suggestions = (scan?.icloudSuggestions ?? []).filter {
            !draft.icloudIgnore.contains($0.pattern) && !dismissed.contains("ic:" + $0.pattern)
        }
        let maxBytes = Swift.max((measured + custom).compactMap { match($0)?.bytes }.max() ?? 0,
                                 suggestions.map(\.bytes).max() ?? 0)
        let pending = fresh ? job.icloudIgnore.compactMap { match($0)?.unmarked }.reduce(0, +) : 0
        func status(_ p: String, on: Bool) -> (String, Color)? {
            guard on else { return (String(localized: "Synchronisé"), .secondary) }
            guard active else { return (String(localized: "Désactivée"), .secondary) }
            guard fresh, let m = match(p) else { return nil }
            if m.folders == 0 { return (String(localized: "Aucun dossier"), .secondary) }
            return m.unmarked == 0 ? (String(localized: "Sur le Mac"), ParalaXTheme.success) : (String(localized: "En attente"), ParalaXTheme.warning)
        }
        func icMetric(_ m: RuleScanMatch?) -> String {
            m.map { String(localized: "\(bytes($0.bytes)) · \(frNumber($0.files)) fichiers") } ?? String(localized: "non analysé")
        }
        func toggle(_ p: String) -> Binding<Bool> {
            Binding(get: { draft.icloudIgnore.contains(p) }, set: { on in
                if on { draft.icloudIgnore.append(p) } else { draft.icloudIgnore.removeAll { $0 == p } }
            })
        }
        return VStack(spacing: 0) {
            ForEach(Array((measured + custom).enumerated()), id: \.element) { i, p in
                if i > 0 { Divider() }
                let isPreset = presets.contains(p)
                RuleRow(pattern: p, label: (isPreset ? String(localized: "Motif d’office") : String(localized: "Ajouté à la main · \(reading(p))")) + folders(match(p)),
                        fraction: bar(match(p)?.bytes ?? 0, max: maxBytes), metric: icMetric(match(p)), on: true) {
                    if isPreset {
                        Toggle("Garder \(p) hors d’iCloud", isOn: toggle(p)).toggleStyle(.switch).labelsHidden().controlSize(.small)
                    } else {
                        Image(systemName: "folder").foregroundStyle(.tint).accessibilityHidden(true)
                    }
                } trailing: {
                    HStack(spacing: 6) {
                        if let s = status(p, on: true) { HStack(spacing: 5) { StatusDot(color: s.1); Text(s.0).font(.caption).foregroundStyle(s.1) } }
                        if !isPreset {
                            Button("Retirer \(p)", systemImage: "xmark") { draft.icloudIgnore.removeAll { $0 == p } }
                                .labelStyle(.iconOnly).buttonStyle(.borderless).foregroundStyle(.secondary)
                        }
                    }
                }
            }
            if !measured.isEmpty || !custom.isEmpty { Divider() }
            DisclosureGroup("Autres motifs d’office (\(others.count))") {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(others, id: \.self) { p in
                        Toggle(isOn: toggle(p)) { Text(p).font(.callout.monospaced()) }
                    }
                }
                .padding(.top, 4)
            }
            .padding(.horizontal, 12).padding(.vertical, 8)
            if !suggestions.isEmpty {
                Divider()
                suggestionHeader("\(suggestions.count) suggestions",
                                 "Tout garder sur le Mac") { draft.icloudIgnore += suggestions.map(\.pattern) }
                ForEach(suggestions, id: \.pattern) { g in
                    Divider()
                    RuleRow(pattern: g.pattern, label: String(localized: "Dossier volumineux"), fraction: bar(g.bytes, max: maxBytes),
                            metric: icMetric(g), on: false) {
                        Button("Garder \(g.pattern) hors d’iCloud", systemImage: "plus.circle.fill") {
                            draft.icloudIgnore.append(g.pattern)
                        }
                        .labelStyle(.iconOnly).buttonStyle(.borderless).font(.title3).foregroundStyle(.tint)
                    } trailing: {
                        Button("Ignorer") { dismissed.insert("ic:" + g.pattern) }.buttonStyle(.borderless)
                            .accessibilityLabel("Ignorer la suggestion \(g.pattern)")
                    }
                    .background(.blue.opacity(0.04))
                }
            }
            Divider()
            // Presets switched off are not "taken": typing one turns it back on.
            manualField($icloudRuleText, into: $draft.icloudIgnore, taken: [],
                        prompt: "Ajouter un motif de dossier…  ex. .claude/, build*/")
            Divider()
            applyBar(active: active, pending: pending, fresh: fresh)
        }
        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(.separator))
        .opacity(active ? 1 : 0.55)
    }

    private func applyBar(active: Bool, pending: Int, fresh: Bool) -> some View {
        let line: (String, Color) = if !active {
            (String(localized: "Protection désactivée : iCloud synchronise tout."), .secondary)
        } else if let sweep, let sweepDate, !fresh {
            (String(localized: "Appliqué \(relativeTime(sweepDate)) · \(String(localized: "\(sweep.newlyMarked.count) dossiers marqués"))")
             + (sweep.failed.isEmpty ? "" : " · " + String(localized: "\(sweep.failed.count) en échec")), sweep.failed.isEmpty ? ParalaXTheme.success : .red)
        } else if pending > 0 {
            (String(localized: "\(pending) en attente · appliqué après l’enregistrement ou maintenant"), .secondary)
        } else if fresh {
            (String(localized: "Tout est appliqué"), .secondary)
        } else { ("", .secondary) }
        return VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 10) {
                Button("Ajouter un dossier…", systemImage: "folder.badge.plus") { addFolder() }
                Text(line.0).font(.caption).foregroundStyle(line.1).frame(maxWidth: .infinity, alignment: .trailing)
                if sweeping { ProgressView().controlSize(.small) }
                if active {
                    Button("Appliquer") { Task { await apply() } }
                        .buttonStyle(.borderedProminent)
                        .disabled(sweeping || dirty || ICloudGuard(job: job) == nil)
                        .help(dirty ? Text("Enregistrez d’abord : Appliquer utilise les règles enregistrées.") : Text("Marque maintenant les dossiers correspondants."))
                }
            }
            if let folderError { Text(folderError).font(.caption).foregroundStyle(.red) }
            if let failed = sweep?.failed, !failed.isEmpty, !fresh {
                Text(failed.joined(separator: "\n")).font(.caption.monospaced()).foregroundStyle(.red).textSelection(.enabled)
            }
        }
        .padding(.horizontal, 12).padding(.vertical, 8)
        .background(.quaternary.opacity(0.3))
    }

    /// Folders picked inside the source, stored as relative folder patterns.
    private func addFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = true
        panel.directoryURL = job.localRoot
        panel.prompt = String(localized: "Garder hors d’iCloud")
        panel.message = String(localized: "Choisissez des dossiers dans \(name).")
        panel.begin { response in
            guard response == .OK else { return }
            var outside = false
            for url in panel.urls {
                guard let rule = icloudFolderRule(url, root: job.localRoot) else { outside = true; continue }
                if !draft.icloudIgnore.contains(rule) { draft.icloudIgnore.append(rule) }
            }
            folderError = outside ? String(localized: "Choisissez un dossier situé dans \(name).") : nil
        }
    }

    /// The guard's sweep with the saved rules: marks matching folders now, then lists the marked folders no rule
    /// matches any more (a rule removed): those are offered back to iCloud, never released without the sheet.
    private func apply() async {
        guard let g = ICloudGuard(job: job) else { return }
        sweeping = true
        (sweep, releases) = await Task.detached(priority: .userInitiated) {
            let swept = g.sweep()
            return (swept, swept.failed.isEmpty ? g.releasable() : [])
        }.value
        sweepDate = .now
        sweeping = false
    }
}

/// Remettre dans iCloud: the marked folders no rule matches any more, each with what it would send to iCloud (its
/// files and folders, sizes, the marked folders below that stay out). Nothing is selected at first; the release
/// sweeps again and refuses if anything could not be marked.
private struct ReleaseSheet: View {
    let guardian: ICloudGuard
    let releases: [ICloudGuard.Release]
    let close: () -> Void
    @State private var selected: Set<String> = []
    @State private var working = false
    @State private var failure: String?

    var body: some View {
        ModalShell(systemImage: "icloud.and.arrow.up",
                   subtitle: String(localized: "Ces dossiers sont gardés hors d’iCloud, mais aucune règle ne les concerne plus.")) {
            Text("Remettre dans iCloud ?")
        } content: {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    ForEach(releases, id: \.path) { r in folder(r) }
                }
                .padding(20)
            }
        } footer: {
            if working { ProgressView().controlSize(.small) }
            if let failure { Text(failure).font(.caption).foregroundStyle(.red).lineLimit(3) }
            Spacer()
            Button("Laisser hors d’iCloud", action: close).keyboardShortcut(.cancelAction).buttonStyle(ModalButtonStyle())
            Button("Remettre dans iCloud") { Task { await release() } }
                .keyboardShortcut(.defaultAction).buttonStyle(ModalButtonStyle(prominent: true))
                .disabled(selected.isEmpty || working)
        }
        .modalSizing(.form)
    }

    private func folder(_ r: ICloudGuard.Release) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Toggle(isOn: Binding(get: { selected.contains(r.path) },
                                 set: { if $0 { selected.insert(r.path) } else { selected.remove(r.path) } })) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(r.path).font(.callout.monospaced().weight(.semibold))
                    Text("\(frNumber(r.files)) fichiers · \(bytes(r.bytes))").font(.caption).foregroundStyle(.secondary)
                }
            }
            .disabled(!r.unmarked.isEmpty)
            if !r.unmarked.isEmpty {
                Text("À marquer d’abord : \(r.unmarked.joined(separator: ", "))").font(.caption).foregroundStyle(.red)
            }
            // What would sync, largest first.
            ForEach(r.entries.sorted { $0.bytes > $1.bytes }, id: \.name) { e in
                HStack {
                    Image(systemName: e.isDir ? "folder" : "doc").foregroundStyle(.secondary).frame(width: 16)
                    Text(e.name).lineLimit(1).truncationMode(.middle)
                    Spacer()
                    Text(e.isDir ? "\(frNumber(e.files)) fichiers · \(bytes(e.bytes))" : "\(bytes(e.bytes))")
                        .foregroundStyle(.secondary).monospacedDigit()
                }
                .font(.caption)
            }
            .padding(.leading, 22)
            if !r.keptOut.isEmpty {
                Text("Restent hors d’iCloud : \(r.keptOut.map { String($0.dropFirst(r.path.count + 1)) }.joined(separator: ", "))")
                    .font(.caption).foregroundStyle(.secondary).padding(.leading, 22)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func release() async {
        working = true
        defer { working = false }
        let (g, paths) = (guardian, Array(selected))
        do {
            _ = try await Task.detached(priority: .userInitiated) { try g.release(paths) }.value
            close()
        } catch {
            failure = String(localized: "Rien n’a été remis dans iCloud : \(String(describing: error))")
        }
    }
}

/// The pattern of a folder picked inside `root`: its relative path, glob characters escaped, ending in "/".
/// nil for the root itself or a folder outside it. A top-level folder ("Clients/") matches that name at any depth
/// (no anchored patterns in Exclusions).
nonisolated func icloudFolderRule(_ url: URL, root: URL) -> String? {
    let base = root.standardizedFileURL.resolvingSymlinksInPath().path
    let path = url.standardizedFileURL.resolvingSymlinksInPath().path
    guard path.hasPrefix(base + "/") else { return nil }
    let rel = String(path.dropFirst(base.count + 1))
    return rel.isEmpty ? nil : escapeGlob(rel) + "/"
}

/// One rule: control, pattern and description, bar, metric, trailing status or actions.
private struct RuleRow<Leading: View, Trailing: View>: View {
    let pattern: String
    let label: String
    /// Bar length, nil for no bar.
    let fraction: Double?
    let metric: String
    let on: Bool
    @ViewBuilder var leading: Leading
    @ViewBuilder var trailing: Trailing

    var body: some View {
        HStack(spacing: 12) {
            leading.frame(width: 38)
            VStack(alignment: .leading, spacing: 1) {
                Text(pattern).font(.callout.monospaced().weight(.semibold)).lineLimit(1).truncationMode(.middle)
                Text(label).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            ProgressView(value: fraction ?? 0).tint(on ? Color.blue : Color.gray).frame(width: 110)
                .opacity(fraction == nil ? 0 : 1).accessibilityHidden(true)
            Text(metric).font(.callout).monospacedDigit().foregroundStyle(.secondary).frame(width: 150, alignment: .trailing)
            trailing.frame(width: 110, alignment: .trailing)
        }
        .padding(.horizontal, 12).padding(.vertical, 8)
    }
}

private struct NewBadge: View {
    var body: some View {
        Text("Nouveau").font(.caption2.weight(.semibold)).foregroundStyle(ParalaXTheme.warning)
            .padding(.horizontal, 6).padding(.vertical, 1).background(ParalaXTheme.warning.opacity(0.15), in: Capsule())
    }
}
