#if DEBUG
import Foundation
import SprotoKit
import SwiftologyEngine

/// Demo mode for the website screenshots: Debug builds only, launch argument `-SwiftologyDemo`. A made-up folder in
/// `Demo.root`, rebuilt at every launch, backed up by the real engine into an in-memory NAS. Never reads or writes
/// the Keychain, never reaches the network, never touches the real settings folder.
enum Demo {
    static var isOn: Bool { ProcessInfo.processInfo.arguments.contains("-SwiftologyDemo") }
    /// Outside the home folder, so no user name shows in the shots.
    static let root = URL(fileURLWithPath: "/Users/Shared/Swiftology Demo", isDirectory: true)
    static let session = SessionConfig(host: "diskstation.local", user: "alex", session: "demo", serverId: "demo",
                                       certSha256: "demo", deviceUuid: "demo", restoreId: "demo")

    /// `root` other than `Demo.root`: tests.
    static func model(root: URL = Demo.root) -> AppModel {
        let support = root.appending(path: "Support", directoryHint: .isDirectory)
        let folder = root.appending(path: "Documents", directoryHint: .isDirectory)
        let job = JobConfig(id: "documents", localRoot: folder, viewId: 4, remoteRoot: "/Documents", icloudGuard: true)
        var failure: Error?
        do { try build(root: root, support: support, folder: folder, job: job) } catch { failure = error }
        let nas = DemoRemote()
        let model = AppModel(supportDir: support, session: session, remote: { _, _ in nas })
        model.saveSession = { _ in }
        model.deleteSession = {}
        model.driveFingerprint = { _ in throw SprotoError.connectionClosed }
        model.restoreRemote = { _, job in .demo(job) }
        model.forceICloud = true
        if let failure { model.error = String(describing: failure) }
        return model
    }

    private static func build(root: URL, support: URL, folder: URL, job: JobConfig) throws {
        let fm = FileManager.default
        try? fm.removeItem(at: root)
        try fm.createDirectory(at: support, withIntermediateDirectories: true)
        try JSONEncoder().encode([job]).write(to: support.appending(path: "jobs.json"))
        try JSONEncoder().encode(ServerInfo(packageVersion: "4.0.1-27889", dsm: "7.2.2-72806", keepVersions: 32,
                                            keepDays: 120)).write(to: support.appending(path: "server.json"))
        var dates: [String: Date] = [:]
        for (i, f) in files.enumerated() {
            let url = folder.appending(path: f.path)
            try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try (f.text.map { Data($0.utf8) } ?? Data(count: f.size)).write(to: url)
            // Spread over the last weeks, newest first in the list; a folder takes its newest file's date.
            let date = Date.now.addingTimeInterval(-Double(i * 37 + 2) * 3600)
            dates[f.path] = date
            var dir = (f.path as NSString).deletingLastPathComponent
            while !dir.isEmpty {
                if dates[dir] == nil { dates[dir] = date }
                dir = (dir as NSString).deletingLastPathComponent
            }
        }
        // Folders last: writing a file changes its folder's date.
        for (path, date) in dates.sorted(by: { $0.key.count > $1.key.count }) {
            try fm.setAttributes([.modificationDate: date], ofItemAtPath: folder.appending(path: path).path)
        }
    }

    /// A file: text, or zero bytes of `size` (only its size shows).
    private struct File {
        let path: String
        var text: String? = nil
        var size = 0
    }

    private static let kb = 1024, mb = 1024 * 1024
    private static let files: [File] = [
        File(path: "Notes/Meeting notes.md", text: """
            # Product meeting

            ## Agenda
            - Release plan for the autumn update
            - Website refresh
            - Support backlog

            ## Decisions
            - Launch date: 14 November
            - Beta opens to the mailing list first
            - New screenshots for the website

            ## Action items
            - Sam: draft the release notes
            - Alex: update the pricing page
            - Jo: review the onboarding flow
            - Alex: book the photo shoot
            - Sam: answer the oldest support tickets
            - Jo: check the translations
            """),
        File(path: "Notes/Ideas.txt", text: "Offline mode for the field app\nDark theme for the dashboard\nExport to CSV\n"),
        File(path: "Notes/Reading list.md", text: "- The Design of Everyday Things\n- Shape Up\n- A Philosophy of Software Design\n"),
        File(path: "Finance/Budget 2026.csv", text: "Month,Income,Expenses\nJanuary,8200,6100\nFebruary,7900,5800\nMarch,8600,6400\n"),
        File(path: "Finance/Invoices/Invoice-2026-041.pdf", size: 184 * kb),
        File(path: "Finance/Invoices/Invoice-2026-042.pdf", size: 192 * kb),
        File(path: "Finance/Invoices/Invoice-2026-043.pdf", size: 176 * kb),
        File(path: "Finance/Tax return 2025.pdf", size: 1200 * kb),
        File(path: "Photos/Lisbon trip/IMG_4102.heic", size: 2 * mb),
        File(path: "Photos/Lisbon trip/IMG_4107.heic", size: 2 * mb),
        File(path: "Photos/Lisbon trip/IMG_4115.heic", size: 3 * mb),
        File(path: "Photos/Lisbon trip/IMG_4123.heic", size: 2 * mb),
        File(path: "Letters/Lease renewal.docx", size: 64 * kb),
        File(path: "Projects/Website/index.html", text: "<!DOCTYPE html>\n<title>Studio</title>\n<h1>Hello</h1>\n"),
        File(path: "Projects/Website/style.css", text: "body { font: 16px system-ui; margin: 0 auto; max-width: 60rem; }\n"),
        File(path: "Projects/Website/README.md", text: "# Website\n\nStatic site, built with `make`.\n"),
        File(path: "Projects/Website/.git/HEAD", text: "ref: refs/heads/main\n"),
        File(path: "Projects/Website/.git/objects/pack/pack-1.pack", size: 6 * mb),
        File(path: "Projects/Website/node_modules/esbuild/bin/esbuild", size: 9 * mb),
        File(path: "Projects/Website/node_modules/typescript/lib/typescript.js", size: 8 * mb),
        File(path: "Projects/Field app/Package.swift", text: "// swift-tools-version: 6.0\nimport PackageDescription\n"),
        File(path: "Projects/Field app/Sources/App/App.swift", text: "import SwiftUI\n\n@main struct FieldApp: App {}\n"),
        File(path: "Projects/Field app/.build/debug/FieldApp", size: 12 * mb),
        File(path: "Projects/Reports/report.py", text: "import csv\n\nprint('report')\n"),
        File(path: "Projects/Reports/.venv/lib/python3.13/site-packages/numpy/core.so", size: 7 * mb),
        File(path: "Projects/Reports/__pycache__/report.cpython-313.pyc", size: 4 * kb),
    ]

    /// Version `age` of a text file (0 is the current one): fewer action items, an earlier date before.
    nonisolated static func older(_ text: String, age: Int) -> String {
        guard age > 0 else { return text }
        var lines = text.components(separatedBy: "\n")
        lines.removeLast(min(age * 2, max(lines.count - 1, 0)))
        let old = lines.joined(separator: "\n")
        return age >= 2 ? old.replacingOccurrences(of: "14 November", with: "7 November") : old
    }
}

extension RestoreRemote {
    /// Four versions of every file, made from the demo folder: the current one and three older ones.
    nonisolated static func demo(_ job: JobConfig) -> RestoreRemote {
        let root = job.localRoot, prefix = job.remoteRoot + "/", current: UInt64 = 104
        @Sendable func local(_ path: String) -> URL { root.appending(path: String(path.dropFirst(prefix.count))) }
        @Sendable func text(_ path: String) -> String? {
            (try? Data(contentsOf: local(path))).flatMap { String(data: $0, encoding: .utf8) }
        }
        return RestoreRemote(
            listVersions: { path in
                let attrs = try FileManager.default.attributesOfItem(atPath: local(path).path)
                let mtime = UInt64((attrs[.modificationDate] as? Date ?? .now).timeIntervalSince1970)
                let size = (attrs[.size] as? Int) ?? 0, t = text(path)
                return [0, 1, 3, 9].enumerated().map { age, days in
                    let s = t.map { Demo.older($0, age: age).utf8.count } ?? max(size - age * 4096, 0)
                    return ["sync_id": .int(current - UInt64(age)), "mtime": .int(mtime - UInt64(days * 86_400)),
                            "file": ["size": .int(UInt64(s))], "client_id": age == 2 ? "iMac" : "MacBook Pro"]
                }
            },
            download: { id, _, target, dest in
                let age = Int(current - (target ?? current))
                if let t = text(id) { try Data(Demo.older(t, age: age).utf8).write(to: dest) }
                else { try Data(contentsOf: local(id)).write(to: dest) }
            },
            node: { path in
                var isDir: ObjCBool = false
                guard FileManager.default.fileExists(atPath: local(path).path, isDirectory: &isDir) else { return nil }
                return Node(["path": .string(path), "file_id": .string(path), "sync_id": .int(current), "max_id": .int(current),
                             "file_type": isDir.boolValue ? "dir" : "file"])
            },
            restoreRemoved: { _, _ in },
            dsmLogin: { _, _, _ in })
    }
}

/// In-memory NAS for the demo: keeps nodes, not contents. ponytail: no 0x6003 on a stale sync_id, no failures;
/// the engine's tests have the faithful fake (SprotoKit/Tests FakeRemote).
actor DemoRemote: RemoteStore {
    private var nodes: [String: RemoteNode] = [:]
    private var next: UInt64 = 100

    private func put(_ path: String, isDir: Bool, size: Int64 = 0, md4: String = "", mtime: UInt64? = nil) -> RemoteNode {
        next += 1
        let n = RemoteNode(path: path, isDir: isDir, fileId: nodes[path]?.fileId ?? "f\(next)", syncId: next, maxId: next,
                           size: size, md4: md4, mtime: mtime)
        nodes[path] = n
        return n
    }

    private func under(_ p: String, _ dir: String) -> Bool { dir.isEmpty ? !p.isEmpty : p.hasPrefix(dir + "/") }

    func mkdir(_ path: String) async throws -> RemoteNode { put(path, isDir: true) }

    func upload(_ path: String, file: URL, syncId: UInt64, mtime: UInt64) async throws -> RemoteNode {
        let size = (try FileManager.default.attributesOfItem(atPath: file.path)[.size] as? Int64) ?? 0
        return put(path, isDir: false, size: size, md4: try md4(fileURL: file), mtime: mtime)
    }

    func rename(_ path: String, syncId: UInt64, maxId: UInt64, isDir: Bool, to: String) async throws -> RemoteNode {
        for (p, var n) in nodes where p == path || under(p, path) {
            nodes[p] = nil
            n.path = to + p.dropFirst(path.count)
            nodes[n.path] = n
        }
        return nodes[to] ?? put(to, isDir: isDir)
    }

    func remove(_ path: String, syncId: UInt64, maxId: UInt64, isDir: Bool) async throws {
        for p in nodes.keys where p == path || under(p, path) { nodes[p] = nil }
    }

    func node(_ path: String) async throws -> RemoteNode? {
        path.isEmpty ? RemoteNode(path: "", isDir: true, fileId: "root", syncId: 1) : nodes[path]
    }

    func listRecursive(_ path: String) async throws -> [RemoteNode] {
        nodes.values.filter { under($0.path, path) }.sorted { $0.path < $1.path }
    }

    func reconnect() async throws {}
}
#endif
