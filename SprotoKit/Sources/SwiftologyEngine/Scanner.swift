import Darwin
import Foundation
import os

/// What lstat says about one item under the job root. Symlinks are never followed.
public struct LocalEntry: Sendable, Equatable {
    public var relPath: String
    public var kind: Kind
    public var inode: UInt64
    public var size: Int64
    public var mtimeNs: Int64
    /// An iCloud file whose content is not on disk (section 5.5).
    public var isEvicted = false
    /// Matched an exclusion pattern; an excluded dir is reported but not descended.
    public var excluded = false
    /// A dir whose content could not be listed: the issue kind ("permission", "read"). What is below it is
    /// unknown, so nothing below it is ever removed on the NAS.
    public var readError: String?

    public init(relPath: String, kind: Kind, inode: UInt64, size: Int64, mtimeNs: Int64, isEvicted: Bool = false,
                excluded: Bool = false) {
        self.relPath = relPath
        self.kind = kind
        self.inode = inode
        self.size = size
        self.mtimeNs = mtimeNs
        self.isEvicted = isEvicted
        self.excluded = excluded
    }
}

public struct Scanner: Sendable {
    public let root: URL
    public let exclusions: Exclusions
    private static let log = Logger(subsystem: subsystem, category: "scanner")

    public init(root: URL, exclusions: Exclusions) {
        self.root = root
        self.exclusions = exclusions
    }

    /// Everything below `sub` ("" = the whole job), excluded dirs reported but not descended. Sockets, fifos and
    /// devices are skipped. A dir that cannot be listed is reported with `readError`. Throws when `sub` itself
    /// cannot be listed (a missing or unreadable job root): an empty result must never read as "all deleted".
    public func scan(_ sub: String = "", progress: (Int, String) -> Void = { _, _ in }) throws -> [LocalEntry] {
        var throttle = ProgressThrottle()
        var out: [LocalEntry] = []
        // rel is NFC (DB and wire); full keeps the names as stored on disk.
        func walk(_ rel: String, _ full: String) throws {
            try Task.checkCancellation()
            for name in try FileManager.default.contentsOfDirectory(atPath: full) {
                try Task.checkCancellation()
                let relPath = normalizedPath(rel.isEmpty ? name : rel + "/" + name)
                guard var e = try entry(relPath, fullPath: full + "/" + name) else { continue }
                if exclusions.matches(relPath, isDir: e.kind == .dir) { e.excluded = true }
                out.append(e)
                if throttle.ready() { progress(out.count, relPath) }
                guard e.kind == .dir && !e.excluded else { continue }
                let i = out.count - 1
                do {
                    try walk(relPath, full + "/" + name)
                } catch let c as CancellationError {
                    throw c
                } catch {
                    // Vanished included: a dir renamed mid-scan must not read as emptied. Its FSEvents hints plan
                    // the rename; the "read" issue clears on the next scan.
                    out[i].readError = Self.issueKind(error)
                    Self.log.error("cannot list '\(relPath, privacy: .private)': \(error, privacy: .public)")
                }
            }
        }
        try walk(normalizedPath(sub), sub.isEmpty ? root.path : root.path + "/" + sub)
        progress(out.count, out.last?.relPath ?? sub)
        Self.log.info("scanned \(out.count) items under '\(sub, privacy: .public)'")
        return out
    }

    /// lstat of one path (an FSEvents hint); nil when it no longer exists. Throws when it cannot be read (EACCES on
    /// a parent...): unknown, not gone. Only the exact path counts: a case-insensitive volume finds "Docs" at
    /// "docs", and lstat goes through a symlinked parent the scan never enters; both are nil here.
    public func refresh(_ relPath: String) throws -> LocalEntry? {
        let p = normalizedPath(relPath), full = root.path + "/" + p
        guard !p.isEmpty, var e = try entry(p, fullPath: full) else { return nil }
        // String == ignores NFC/NFD differences, not case. realpath gives the on-disk spelling of each parent.
        let dir = parentPath(p), name = (p as NSString).lastPathComponent
        guard let rootReal = realPath(root.path), realPath(dir.isEmpty ? root.path : root.path + "/" + dir)
                == (dir.isEmpty ? rootReal : rootReal + "/" + dir),
              (try? URL(fileURLWithPath: full).resourceValues(forKeys: [.nameKey]))?.name == name else { return nil }
        e.excluded = exclusions.isExcluded(p, isDir: e.kind == .dir)
        return e
    }

    private func realPath(_ path: String) -> String? {
        guard let r = realpath(path, nil) else { return nil }
        defer { free(r) }
        return String(cString: r)
    }

    static func issueKind(_ error: Error) -> String {
        if case .permanent(let kind, _) = classify(error) { kind } else { "read" }
    }

    /// nil when the path is gone (ENOENT, ENOTDIR) or is not a file, dir or symlink; throws on any other lstat error.
    func entry(_ relPath: String, fullPath: String) throws -> LocalEntry? {
        var st = stat()
        guard lstat(fullPath, &st) == 0 else {
            if errno == ENOENT || errno == ENOTDIR { return nil }
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        let kind: Kind
        switch st.st_mode & S_IFMT {
        case S_IFDIR: kind = .dir
        case S_IFLNK: kind = .symlink
        case S_IFREG: kind = .file
        default: return nil
        }
        var e = LocalEntry(relPath: relPath, kind: kind, inode: st.st_ino, size: kind == .file ? st.st_size : 0,
                           mtimeNs: Int64(st.st_mtimespec.tv_sec) * 1_000_000_000 + Int64(st.st_mtimespec.tv_nsec))
        // Only a dataless file can lack its content; asking iCloud about every file would cost a call each.
        if kind == .file && st.st_flags & UInt32(SF_DATALESS) != 0 {
            let status = try? URL(fileURLWithPath: fullPath).resourceValues(forKeys: [.ubiquitousItemDownloadingStatusKey])
                .ubiquitousItemDownloadingStatus
            e.isEvicted = status != nil && status != .current
        }
        return e
    }
}
