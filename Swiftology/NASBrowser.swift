import Foundation
import Observation
import SprotoKit

/// The NAS folder picker of the job setup: team folders plus home (view 1), subfolders listed lazily per
/// expanded folder.
@MainActor @Observable final class NASBrowser {
    struct Folder: Identifiable, Hashable {
        let viewId: UInt64
        /// Absolute in its view, NFC; "/" for the view root.
        let path: String
        let name: String
        var id: String { "\(viewId):\(path)" }
    }

    let session: SessionConfig
    private(set) var roots: [Folder] = []
    private(set) var children: [Folder.ID: [Folder]] = [:]
    var expanded: Set<Folder.ID> = []
    var selection: Folder.ID?
    var error: String?
    /// ponytail: one session per view, opened on first use and dropped with the browser.
    @ObservationIgnored private var drives: [UInt64: Drive] = [:]

    init(session: SessionConfig) { self.session = session }

    private func drive(_ viewId: UInt64) async throws -> Drive {
        if let d = drives[viewId] { return d }
        let d = try await Drive(cfg: session, viewId: viewId)
        drives[viewId] = d
        return d
    }

    var selected: Folder? {
        guard let selection else { return nil }
        return (roots + children.values.joined()).first { $0.id == selection }
    }

    static func childPath(_ parent: String, _ name: String) -> String { remoteRoot(parent + "/" + name) }

    private func report(_ error: Error) { self.error = loginErrorMessage(error).message }

    func loadRoots() async {
        error = nil
        do {
            let teams = try await drive(1).listTeamFolders().compactMap { v -> Folder? in
                guard let id = v["view_id"]?.int else { return nil }
                return Folder(viewId: id, path: "/", name: v["name"]?.string ?? "view \(id)")
            }
            roots = [Folder(viewId: 1, path: "/", name: String(localized: "Mon Drive"))] + teams
        } catch { report(error) }
    }

    func expand(_ f: Folder) {
        expanded.insert(f.id)
        if children[f.id] == nil { Task { await loadChildren(f) } }
    }

    func loadChildren(_ f: Folder) async {
        error = nil
        do {
            children[f.id] = try await drive(1).list(viewId: f.viewId, path: f.path, dirsOnly: true)
                .map { Folder(viewId: f.viewId, path: remoteRoot($0.path), name: $0.name) }
        } catch { report(error) }
    }

    /// Names in a folder (files and folders), to warn before backing up into a non-empty one.
    func contents(_ f: Folder) async throws -> [String] {
        try await drive(1).list(viewId: f.viewId, path: f.path).map(\.name)
    }

    func mkdir(_ name: String, in f: Folder) async {
        error = nil
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, !name.contains("/"), name != ".", name != ".." else {
            error = String(localized: "Nom de dossier invalide.")
            return
        }
        let path = Self.childPath(f.path, name)
        do {
            _ = try await drive(f.viewId).mkdir(path)
            await loadChildren(f)
            expanded.insert(f.id)
            selection = Folder(viewId: f.viewId, path: path, name: name).id
        } catch { report(error) }
    }
}
