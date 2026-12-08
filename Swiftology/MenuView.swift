import AppKit
import ParalaXSwiftUI
import SwiftologyEngine
import SprotoKit
import SwiftUI

/// Opens a window of this menu bar app in front (LSUIElement apps are never active on their own).
@MainActor func show(_ id: String, _ openWindow: OpenWindowAction) {
    NSApp.activate()
    openWindow(id: id)
}

/// swiftology://window/<id>: opens a window (scripts, the screenshot tool). Only the windows listed here.
nonisolated func windowRoute(_ url: URL) -> String? {
    guard url.scheme == "swiftology", url.host() == "window", let id = url.pathComponents.dropFirst().first,
          ["backups", "journal", "restore", "issues", "about"].contains(id) else { return nil }
    return id
}

/// The standard About panel: name, version and copyright from the bundle, then the licence and notices.
@MainActor func showAbout() {
    let text = NSMutableAttributedString(
        string: String(localized: "Logiciel libre sous Mozilla Public License 2.0.\nComposants tiers : SwiftNIO et SwiftNIO SSL (Apache 2.0, avec BoringSSL), ParalaXSwiftUI (MPL 2.0).\nSwiftology est un projet indépendant, ni affilié à Synology ni approuvé par Synology. Synology, DSM et Synology Drive sont des marques de Synology Inc.\n\n"),
        attributes: [.font: NSFont.systemFont(ofSize: NSFont.smallSystemFontSize), .foregroundColor: NSColor.labelColor])
    for (title, link) in [("paralax.engineering/swiftology", "https://paralax.engineering/swiftology/"),
                          ("github.com/ParalaXEngineering/swiftology", "https://github.com/ParalaXEngineering/swiftology")] {
        text.append(NSAttributedString(string: title + "\n", attributes: [
            .font: NSFont.systemFont(ofSize: NSFont.smallSystemFontSize), .link: URL(string: link)!]))
    }
    NSApp.activate()
    NSApp.orderFrontStandardAboutPanel(options: [.credits: text])
}

struct MenuBarIcon: View {
    let model: AppModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        // ponytail: a status item may render the label as a still image; the rotation then does not show.
        Image(systemName: model.menuSymbol)
            .symbolEffect(.rotate, options: .repeat(.continuous).speed(0.5),
                          isActive: (model.status?.state == .scanning || model.status?.state == .syncing) && !reduceMotion)
            .onAppear {
                AppDelegate.handler = { [model, openWindow] url in
                    if let id = windowRoute(url) { return id == "about" ? showAbout() : show(id, openWindow) }
                    guard let request = url.isFileURL ? restoreRequest(forFile: url, jobs: model.jobs) : parseRestoreURL(url)
                    else {
                        if url.isFileURL { notInBackup(url) }
                        return
                    }
                    model.restoreRequest = request
                    show("restore", openWindow)
                }
            }
    }
}

/// A file sent from the Services menu that no backup holds.
private func notInBackup(_ url: URL) {
    let alert = NSAlert()
    alert.messageText = String(localized: "« \(url.lastPathComponent) » n’est dans aucune sauvegarde")
    alert.informativeText = String(localized: "Swiftology garde les versions des fichiers de ses dossiers sauvegardés seulement.")
    NSApp.activate()
    alert.runModal()
}

/// The menu bar window (Main.dc.html).
struct MenuView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.openWindow) private var openWindow
    @Environment(\.openSettings) private var openSettings

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            if !model.jobs.isEmpty { JobPicker().padding(.horizontal, 14).padding(.bottom, 8) }
            Group {
                if model.session == nil {
                    callToAction("Connectez-vous à votre NAS", "Swiftology sauvegarde un dossier de ce Mac sur votre Synology.",
                                 "Se connecter…") { show("login", openWindow) }
                } else if model.job == nil {
                    callToAction("Choisissez un dossier à sauvegarder", "Un dossier de ce Mac, copié vers un dossier du NAS.",
                                 "Choisir…") { show("setup", openWindow) }
                } else {
                    StatusCard()
                    if let p = model.pending { banner(p) }
                    activity
                }
            }
            .padding(.horizontal, 10)
            if let error = model.error {
                Text(error).font(.caption).foregroundStyle(.red).padding(.horizontal, 14).padding(.top, 8)
            }
            Divider().padding(.top, 8)
            footer
        }
        .frame(width: 360)
        .onAppear { model.refreshActivity() }
    }

    private var header: some View {
        HStack(spacing: 10) {
            Image(systemName: "arrow.triangle.2.circlepath.icloud")
                .font(.system(size: 18))
                .foregroundStyle(.white)
                .frame(width: 32, height: 32)
                .background(ParalaXTheme.accent, in: .rect(cornerRadius: 8))
            VStack(alignment: .leading, spacing: 1) {
                Text("Swiftology").font(.headline)
                Text(model.session == nil ? String(localized: "Non connecté") : model.job?.enabled == false ? String(localized: "Sauvegarde à l’arrêt") : statusLine(model.status))
                    .font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            Button { if let j = model.job { NSWorkspace.shared.open(j.localRoot) } } label: {
                Image(systemName: "folder")
            }
            .help("Ouvrir dans le Finder").disabled(model.job == nil)
            Button { show("restore", openWindow) } label: { Image(systemName: "clock.arrow.circlepath") }
                .help("Restaurer des fichiers…")
            Menu {
                Button("Sauvegardes…") { show("backups", openWindow) }.keyboardShortcut("b")
                Button("Journal…") { show("journal", openWindow) }.keyboardShortcut("l")
                Button("Restaurer des fichiers…") { show("restore", openWindow) }.keyboardShortcut("r")
                Button("Nouvelle sauvegarde…") { show("setup", openWindow) }.disabled(model.session == nil)
                Divider()
                Button("À propos de Swiftology") { showAbout() }
                Button("Réglages…") { NSApp.activate(); openSettings() }.keyboardShortcut(",")
                Divider()
                Button("Quitter Swiftology") { NSApp.terminate(nil) }.keyboardShortcut("q")
            } label: { Image(systemName: "ellipsis.circle") }
                .menuIndicator(.hidden).fixedSize()
        }
        .buttonStyle(.borderless)
        .font(.system(size: 15))
        .padding(.init(top: 14, leading: 14, bottom: 12, trailing: 12))
    }

    private func callToAction(_ title: LocalizedStringKey, _ detail: LocalizedStringKey, _ button: LocalizedStringKey, _ action: @escaping () -> Void) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title).font(.headline)
            Text(detail).font(.caption).foregroundStyle(.secondary)
            Button(button, action: action).buttonStyle(.borderedProminent)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .background(.regularMaterial, in: .rect(cornerRadius: 12))
    }

    private func banner(_ p: PendingConfirmation) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(ParalaXTheme.warning)
            VStack(alignment: .leading, spacing: 6) {
                if let job = model.jobs.first(where: { $0.id == p.jobId }) {
                    Text(job.localRoot.lastPathComponent).font(.headline)
                }
                (p.plan.untracked ? Text("Au moins \(p.plan.destructive) éléments seront supprimés ou remplacés sur le NAS")
                    : Text("\(p.plan.destructive) éléments seront supprimés ou remplacés sur le NAS"))
                    .font(.callout.weight(.medium))
                if let why = planReasonText(p.plan.reason) { Text(why).font(.caption) }
                HStack {
                    Button("Vérifier") { show("confirm", openWindow) }
                    Button("Continuer") { model.answerConfirmation(jobId: p.jobId, ok: true) }.buttonStyle(.borderedProminent)
                }
                .controlSize(.small)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(10)
        .background(ParalaXTheme.warning.opacity(0.12), in: .rect(cornerRadius: 10))
        .padding(.top, 8)
    }

    private var activity: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("Activité récente").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                .padding(.init(top: 14, leading: 4, bottom: 4, trailing: 0))
            if model.activity.isEmpty {
                Text("Aucun envoi pour l’instant").font(.caption).foregroundStyle(.secondary).padding(4)
            }
            ForEach(model.activity) { r in
                HStack(spacing: 10) {
                    Image(systemName: "doc").font(.title3).foregroundStyle(.secondary).frame(width: 22)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(r.name).lineLimit(1).truncationMode(.middle)
                        Text(verbatim: "\(r.folder) · \(r.when)").font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    }
                    Spacer()
                    Image(systemName: r.symbol)
                        .foregroundStyle(r.symbol == "trash" ? AnyShapeStyle(.secondary) : AnyShapeStyle(.tint))
                        .accessibilityLabel(r.symbol == "trash" ? Text("Supprimé") : Text("Envoyé"))
                }
                .padding(.vertical, 5).padding(.horizontal, 4)
            }
        }
    }

    private var footer: some View {
        HStack(spacing: 10) {
            Image(systemName: "externaldrive.connected.to.line.below").foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 1) {
                Text(model.session?.host ?? String(localized: "Aucun NAS")).font(.callout.weight(.medium))
                if let info = model.serverInfo {
                    Text("Drive Server \(info.packageVersion)").font(.caption).foregroundStyle(.secondary)
                }
            }
            Spacer()
            let paused = model.status?.state == .paused
            Button { model.togglePause() } label: {
                Label(paused ? LocalizedStringKey("Reprendre") : LocalizedStringKey("Suspendre"), systemImage: paused ? "play.fill" : "pause.fill")
            }
            .disabled(model.status == nil)
        }
        .padding(.init(top: 10, leading: 14, bottom: 12, trailing: 12))
    }
}

/// One of the status card states: sync, à jour, pause, problèmes (plus offline, login, confirmation, folder
/// missing).
struct StatusCard: View {
    @Environment(AppModel.self) private var model
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if model.job?.enabled == false {
                row("pause.circle", .secondary, "Sauvegarde à l’arrêt", String(localized: "Vérifiez ses règles dans Sauvegardes avant de l’activer."))
                Button("Démarrer cette sauvegarde") { model.editJob { $0.enabled = true } }
            } else if let s = model.status { content(s) } else { row("hourglass", .secondary, "Démarrage…", "") }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .background(.regularMaterial, in: .rect(cornerRadius: 12))
    }

    @ViewBuilder private func content(_ s: JobStatus) -> some View {
        let issues = s.issues.values.reduce(0, +) + s.guardFailures.count
            if !s.guardFailures.isEmpty {
                Text("Protection iCloud en échec : \(s.guardFailures.prefix(5).joined(separator: ", "))")
                    .font(.caption).foregroundStyle(.red).textSelection(.enabled)
            }
            switch s.state {
            case .syncing, .scanning:
                Label(statusLine(s),
                      systemImage: "arrow.triangle.2.circlepath")
                    .font(.headline).foregroundStyle(.tint)
                if s.state == .scanning {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text("Le total des opérations sera connu à la fin de l’analyse.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                } else {
                    if let path = s.currentPath {
                        Text(path).font(.caption).foregroundStyle(.secondary)
                            .lineLimit(2).truncationMode(.middle).help(path)
                    }
                    let completed = max(s.actionsTotal - s.queued, 0)
                    Text("\(completed) sur \(s.actionsTotal) opérations traitées")
                        .font(.caption).foregroundStyle(.secondary)
                    ProgressView(value: Double(completed), total: Double(max(s.actionsTotal, 1)))
                    if s.bytesTotal > 0 {
                        Text("Données envoyées : \(bytes(s.bytesSent)) sur \(bytes(s.bytesTotal))")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    if s.currentAction == "upload" {
                        HStack {
                            Text(verbatim: s.rate > 0 ? "\(bytes(Int64(s.rate)))/s" : "")
                            Spacer()
                            if let eta = s.eta { Text(etaText(eta)) }
                        }
                        .font(.caption).foregroundStyle(.secondary)
                    }
                }
            case .idle where issues > 0:
                row("exclamationmark.triangle", ParalaXTheme.warning, "\(issues) problèmes", issueSummary(s.issues))
                Button("Voir les problèmes") { show("issues", openWindow) }.controlSize(.small)
            case .idle:
                let last = s.lastSuccess ?? model.lastFullScan
                row("checkmark.circle", ParalaXTheme.success, "Tout est à jour",
                    [last.map { String(localized: "Dernière synchronisation \(relativeTime($0))") },
                     model.syncedFiles.map { String(localized: "\(frNumber($0)) fichiers") }]
                        .compactMap { $0 }.joined(separator: " · "))
            case .paused:
                HStack {
                    row("pause.circle", .secondary, "Synchronisation suspendue", String(localized: "Reprise quand vous le décidez"))
                    Button("Reprendre") { model.togglePause() }.buttonStyle(.borderedProminent).controlSize(.small)
                }
            case .offline:
                row("icloud.slash", .secondary, "NAS injoignable", String(localized: "Nouvelle tentative automatique"))
            case .rootMissing:
                row("folder.badge.questionmark", ParalaXTheme.warning, "Dossier introuvable", model.job?.localRoot.path ?? "")
            case .blocked:
                row("exclamationmark.triangle", ParalaXTheme.warning, "Préparation impossible", s.problem ?? "")
                Button("Réessayer") { model.retryIssues() }
            case .needsLogin:
                row("person.crop.circle.badge.exclamationmark", ParalaXTheme.warning, "Reconnexion nécessaire",
                    s.loginReason == .certificateChanged ? String(localized: "Le certificat du NAS a changé : vérifiez son empreinte.")
                        : s.loginReason == .otpRequired ? String(localized: "Code de vérification requis.") : String(localized: "Le NAS a refusé la session."))
                Button("Se connecter…") { show("login", openWindow) }.controlSize(.small)
            case .needsConfirmation:
                row("exclamationmark.triangle", ParalaXTheme.warning, "En attente de confirmation",
                    model.pending == nil ? String(localized: "Suppressions refusées : rien n’est supprimé sur le NAS.") : String(localized: "Vérifiez les suppressions prévues."))
                if model.pending == nil {
                    Button("Revoir les suppressions") { model.retryIssues() }.controlSize(.small)
                }
            }
            if issues > 0 && s.state != .idle {
                HStack(alignment: .firstTextBaseline) {
                    Text(issueSummary(s.issues)).font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    Button("Voir les problèmes") { show("issues", openWindow) }.buttonStyle(.link).font(.caption)
                }
            }
    }

    private func row(_ symbol: String, _ color: Color, _ title: LocalizedStringResource, _ detail: String) -> some View {
        HStack(spacing: 10) {
            Image(systemName: symbol).font(.title2).foregroundStyle(color)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.headline)
                if !detail.isEmpty { Text(detail).font(.caption).foregroundStyle(.secondary) }
            }
        }
    }
}
