import Darwin
import Foundation
import SprotoKit
import os

let subsystem = "ParalaX-Engineering.swiftology"

/// One backup job: a local folder mirrored one way into a folder of a Drive view.
public struct JobConfig: Codable, Sendable, Equatable {
    public enum FirstSyncPolicy: String, Codable, Sendable, CaseIterable {
        case keepNASOnly, mirrorMac
    }
    public var id: String
    public var localRoot: URL
    public var viewId: UInt64
    /// Absolute path on the view, e.g. "/test/relais-job".
    public var remoteRoot: String
    /// gitignore-style patterns, added to `presets`.
    public var exclusions: [String]
    public var downloadICloudFiles: Bool
    /// More removes + overwrites than this in one plan needs a confirmation (section 5.3).
    public var deletionThreshold: Int
    /// iCloud guard (app.md, iCloud guard): nil = on when the job folder is in iCloud Drive.
    public var icloudGuard: Bool?
    /// Folders the iCloud guard keeps out of iCloud (same syntax as `exclusions`, folder patterns).
    public var icloudIgnore: [String]
    /// Back `.git/` up to the NAS (left out by `presets` otherwise), Git's lock and temp files excepted.
    public var backupGit: Bool
    public var firstSyncPolicy: FirstSyncPolicy
    public var enabled: Bool

    public static let presets = ICloudGuard.presets + [".DS_Store", "*.icloud"]

    public init(id: String, localRoot: URL, viewId: UInt64, remoteRoot: String, exclusions: [String] = [],
                downloadICloudFiles: Bool = true, deletionThreshold: Int = 500, icloudGuard: Bool? = nil,
                icloudIgnore: [String] = ICloudGuard.presets, backupGit: Bool = false,
                firstSyncPolicy: FirstSyncPolicy = .keepNASOnly, enabled: Bool = true) {
        self.id = id
        self.localRoot = localRoot
        self.viewId = viewId
        self.remoteRoot = remoteRoot
        self.exclusions = exclusions
        self.downloadICloudFiles = downloadICloudFiles
        self.deletionThreshold = deletionThreshold
        self.icloudGuard = icloudGuard
        self.icloudIgnore = icloudIgnore
        self.backupGit = backupGit
        self.firstSyncPolicy = firstSyncPolicy
        self.enabled = enabled
    }

    enum CodingKeys: String, CodingKey {
        case id, localRoot, viewId, remoteRoot, exclusions, downloadICloudFiles, deletionThreshold, icloudGuard,
             icloudIgnore, backupGit, firstSyncPolicy, enabled
    }

    /// localRoot may be a plain path ("~/Documents/x") or a file URL; the optional fields take their defaults.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        let root = try c.decode(String.self, forKey: .localRoot)
        localRoot = root.hasPrefix("file:") ? try c.decode(URL.self, forKey: .localRoot)
            : URL(fileURLWithPath: (root as NSString).expandingTildeInPath, isDirectory: true)
        viewId = try c.decode(UInt64.self, forKey: .viewId)
        remoteRoot = try c.decode(String.self, forKey: .remoteRoot)
        exclusions = try c.decodeIfPresent([String].self, forKey: .exclusions) ?? []
        downloadICloudFiles = try c.decodeIfPresent(Bool.self, forKey: .downloadICloudFiles) ?? true
        deletionThreshold = try c.decodeIfPresent(Int.self, forKey: .deletionThreshold) ?? 500
        icloudGuard = try c.decodeIfPresent(Bool.self, forKey: .icloudGuard)
        icloudIgnore = try c.decodeIfPresent([String].self, forKey: .icloudIgnore) ?? ICloudGuard.presets
        backupGit = try c.decodeIfPresent(Bool.self, forKey: .backupGit) ?? false
        firstSyncPolicy = try c.decodeIfPresent(FirstSyncPolicy.self, forKey: .firstSyncPolicy) ?? .keepNASOnly
        enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? true
        try validate()
    }

    public func validate() throws {
        guard !id.isEmpty, !id.contains("/"), id != ".", id != "..", !id.contains("\0"),
              localRoot.isFileURL, !localRoot.path.contains("\0"),
              remoteRoot.hasPrefix("/"), !remoteRoot.contains("\0"), deletionThreshold >= 0,
              !remoteRoot.split(separator: "/").contains(where: { $0 == "." || $0 == ".." }) else {
            throw EngineError("Configuration de sauvegarde invalide (identifiant, chemins ou seuil).")
        }
    }

    /// The fixed exclusions of this job: `presets`, without `.git/` when Git repositories are backed up.
    public var effectivePresets: [String] { backupGit ? Self.presets.filter { $0 != ".git/" } : Self.presets }

    /// At least one level below the developer sandbox (`DevSandbox`): the only place the CLI writes without
    /// --allow-any-view, and where Debug builds of the app back up without a warning.
    public var isTestSandbox: Bool { isInSandbox(view: DevSandbox.view, folder: DevSandbox.folder) }

    func isInSandbox(view: UInt64, folder: String) -> Bool {
        let parts = remoteRoot.split(separator: "/"), base = folder.split(separator: "/")
        return viewId == view && remoteRoot.hasPrefix("/") && !base.isEmpty && parts.count > base.count && Array(parts.prefix(base.count)) == base
            && !parts.contains("..") && !parts.contains(".")
    }

    /// Whether the two jobs would back up the same files or write into each other's NAS folder: local roots nested
    /// (symlinks resolved), or remote roots nested on the same view. The app refuses such a job (or asks for an
    /// exclusion): nested jobs overwrite each other's NAS files on every change.
    public func overlaps(_ other: JobConfig) -> Bool {
        func nested(_ a: String, _ b: String) -> Bool { a == b || isUnder(a, b) || isUnder(b, a) }
        func local(_ u: URL) -> String { normalizedPath(u.resolvingSymlinksInPath().path) }
        func remote(_ p: String) -> String { normalizedPath(p) }
        return nested(local(localRoot), local(other.localRoot))
            || viewId == other.viewId && nested(remote(remoteRoot), remote(other.remoteRoot))
    }

    /// ~/Library/Application Support/Swiftology/jobs/<id> (section 3): state.sqlite and journal.jsonl.
    public var defaultStateDir: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Swiftology/jobs/\(id)", isDirectory: true)
    }
}

/// Paths in the DB and on the wire: relative to the job root, NFC, "/"-separated, no leading slash.
public func normalizedPath(_ path: String) -> String {
    var p = Substring(path.precomposedStringWithCanonicalMapping)
    while p.hasPrefix("/") { p = p.dropFirst() }
    while p.hasSuffix("/") { p = p.dropLast() }
    return String(p)
}

/// The parent of a relative path, "" for a top-level item.
func parentPath(_ path: String) -> String {
    guard let slash = path.lastIndex(of: "/") else { return "" }
    return String(path[..<slash])
}

func isUnder(_ path: String, _ dir: String) -> Bool {
    dir.isEmpty || path.hasPrefix(dir + "/")
}

/// Whether a strict ancestor of `path` is in `dirs`.
func hasAncestor(_ path: String, in dirs: Set<String>) -> Bool {
    var d = parentPath(path)
    while !d.isEmpty {
        if dirs.contains(d) { return true }
        d = parentPath(d)
    }
    return false
}

/// Escape a literal path for Exclusions' fnmatch patterns, normalized like scanned paths.
public func escapeGlob(_ path: String) -> String {
    var escaped = ""
    for c in path.precomposedStringWithCanonicalMapping {
        if "*?[]\\".contains(c) { escaped.append("\\") }
        escaped.append(c)
    }
    return escaped
}

/// Exclusion patterns. "name/" matches a directory by basename (and so everything under it); a pattern with
/// another "/" matches the relative path; anything else matches the basename. All with fnmatch(3).
/// ponytail: no negation ("!") and no anchoring ("/x"); upgrade to full gitignore semantics when a job needs them.
public struct Exclusions: Sendable {
    let dirs: [String], paths: [String], names: [String]
    /// Git's transient files inside a `.git` folder (`*.lock`, `tmp_*`), for jobs that back `.git/` up.
    var gitTransient = false

    public init(_ patterns: [String]) {
        var dirs: [String] = [], paths: [String] = [], names: [String] = []
        // NFC like the paths they are matched against (a pattern pasted from Finder can be NFD).
        // ponytail: case-sensitive even on a case-insensitive volume; FNM_CASEFOLD there if a job needs it.
        for p in patterns.map(\.precomposedStringWithCanonicalMapping) where !p.isEmpty {
            if p.hasSuffix("/") { dirs.append(String(p.dropLast())) }
            else if p.contains("/") { paths.append(p) }
            else { names.append(p) }
        }
        (self.dirs, self.paths, self.names) = (dirs, paths, names)
    }

    public init(job: JobConfig) {
        self.init(job.effectivePresets + job.exclusions)
        gitTransient = job.backupGit
    }

    /// The item itself matches, ignoring its ancestors (the scanner never descends into an excluded dir).
    public func matches(_ relPath: String, isDir: Bool) -> Bool {
        let name = relPath.split(separator: "/").last.map(String.init) ?? relPath
        if gitTransient, !isDir, name.hasSuffix(".lock") || name.hasPrefix("tmp_"),
           relPath.split(separator: "/").dropLast().contains(".git") { return true }
        return names.contains { fnmatch($0, name, 0) == 0 }
            || paths.contains { fnmatch($0, relPath, FNM_PATHNAME) == 0 }
            || (isDir && dirs.contains { fnmatch($0, $0.contains("/") ? relPath : name, FNM_PATHNAME) == 0 })
    }

    /// The item or one of its ancestors matches.
    public func isExcluded(_ relPath: String, isDir: Bool) -> Bool {
        var prefix = ""
        let parts = relPath.split(separator: "/")
        for (i, part) in parts.enumerated() {
            prefix = prefix.isEmpty ? String(part) : prefix + "/" + part
            if matches(prefix, isDir: isDir || i < parts.count - 1) { return true }
        }
        return false
    }
}

public struct EngineError: Error, CustomStringConvertible {
    public let description: String
    public init(_ description: String) { self.description = description }
}

/// The NAS folder developer tools may write to: the CLI (`run`, `compare`), the scenarios and `tools/sproto.py`.
/// `SWIFTOLOGY_TEST_VIEW` (a view id) and `SWIFTOLOGY_TEST_FOLDER` (an absolute folder on that view) set it; the
/// defaults are the maintainers' sandbox, view 4 `/test`. Point them at an empty folder made for this.
public enum DevSandbox {
    public static let view = ProcessInfo.processInfo.environment["SWIFTOLOGY_TEST_VIEW"].flatMap { UInt64($0) } ?? 4
    public static let folder = ProcessInfo.processInfo.environment["SWIFTOLOGY_TEST_FOLDER"] ?? "/test"
    /// The Keychain item of the developer tools' session, saved by `python3 tools/sproto.py login`.
    public static let keychainService = "swiftology-dev"
}

/// The session saved by `python3 tools/sproto.py login` (`security` CLI, as the script does).
public func loadKeychainSession(service: String = DevSandbox.keychainService) throws -> SessionConfig {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/usr/bin/security")
    p.arguments = ["find-generic-password", "-s", service, "-a", "default", "-w"]
    let out = Pipe()
    p.standardOutput = out
    p.standardError = FileHandle.nullDevice
    try p.run()
    let data = out.fileHandleForReading.readDataToEndOfFile()
    p.waitUntilExit()
    guard p.terminationStatus == 0 else { throw EngineError("No saved session. Run: python3 tools/sproto.py login") }
    return try JSONDecoder().decode(SessionConfig.self, from: data)
}
