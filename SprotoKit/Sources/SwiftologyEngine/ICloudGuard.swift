import CoreServices
import Darwin
import Foundation
import os

/// Keeps heavy folders (.git, node_modules, venvs, build output) out of iCloud Drive with the file provider's
/// ignore attribute, on the folders of one job only (app.md, iCloud guard). Removes it only through `release`, on the
/// user's confirmation of what `releasable` lists.
public struct ICloudGuard: Sendable {
    public static let attribute = "com.apple.fileprovider.ignore#P"
    /// Generated folders iCloud should not sync: VCS data, Synology working folders, environments, dependencies,
    /// build output and caches.
    public static let presets = [".git/", ".SynologyWorkingDirectory/", ".SynologyWorkingDirectory */", ".venv/",
                                 ".venv_*/", "venv/", "node_modules/", ".build/", "__pycache__/", ".pio/", ".pioenvs/",
                                 ".piolibdeps/", ".pytest_cache/", ".ruff_cache/", ".mypy_cache/", "DerivedData/"]
    static let log = Logger(subsystem: subsystem, category: "icloud")

    public let root: URL
    public let rules: Exclusions

    public init(root: URL, patterns: [String]) {
        self.root = root
        rules = Exclusions(patterns)
    }

    /// The guard of `job`, nil when it is off (`icloudGuard` false, or nil and the folder is not in iCloud).
    public init?(job: JobConfig) {
        guard job.icloudGuard ?? Self.isInICloud(job.localRoot) else { return nil }
        self.init(root: job.localRoot, patterns: job.icloudIgnore)
    }

    /// iCloud Drive, or Desktop & Documents synced by iCloud.
    public static func isInICloud(_ url: URL) -> Bool { FileManager.default.isUbiquitousItem(at: url) }

    public static func isMarked(_ url: URL) -> Bool {
        getxattr(url.path, attribute, nil, 0, 0, XATTR_NOFOLLOW) >= 0
    }

    /// Sets the attribute ("1", as `xattr -w`) on the folder itself, never following a symlink.
    public static func mark(_ url: URL) throws {
        let value = Array("1".utf8)
        guard setxattr(url.path, attribute, value, value.count, 0, XATTR_NOFOLLOW) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }

    public struct Sweep: Sendable, Equatable {
        public var scope = ""
        /// Matching folders, relative to the root: all of them, and those this sweep marked.
        public var matched: [String] = []
        public var newlyMarked: [String] = []
        public var failed: [String] = []
    }

    /// Marks every matching folder below the root that lacks the attribute. Never enters a matching folder (iCloud
    /// skips all of it), a `*.nosync` one or a symlink. Unreadable folders are reported.
    public func sweep(_ sub: String = "") -> Sweep {
        var out = Sweep()
        out.scope = sub
        func walk(_ rel: String, _ url: URL) {
            if !rel.isEmpty {
                var st = stat()
                guard lstat(url.path, &st) == 0 else {
                    if errno != ENOENT { out.failed.append(rel) }
                    return
                }
                guard st.st_mode & S_IFMT == S_IFDIR, !url.lastPathComponent.hasSuffix(".nosync") else { return }
                if rules.matches(rel, isDir: true) {
                    out.matched.append(rel)
                    guard !Self.isMarked(url) else { return }
                    do { try Self.mark(url); out.newlyMarked.append(rel) }
                    catch {
                        out.failed.append(rel)
                        Self.log.error("cannot mark '\(rel, privacy: .private)': \(error, privacy: .public)")
                    }
                    return
                }
            }
            let names: [String]
            do { names = try FileManager.default.contentsOfDirectory(atPath: url.path) }
            catch { out.failed.append(rel.isEmpty ? "." : rel); return }
            for name in names {
                let child = url.appending(path: name, directoryHint: .isDirectory)
                let relPath = normalizedPath(rel.isEmpty ? name : rel + "/" + name)
                walk(relPath, child)
            }
        }
        let parts = sub.split(separator: "/")
        guard !parts.contains(where: { $0 == "." || $0 == ".." || $0.hasSuffix(".nosync") }),
              !rules.isExcluded(parts.dropLast().joined(separator: "/"), isDir: true) || parts.count <= 1 else { return out }
        if sub.isEmpty { walk("", root) }
        else {
            do {
                if let entry = try Scanner(root: root, exclusions: Exclusions([])).refresh(sub), entry.kind == .dir {
                    walk(sub, root.appending(path: sub, directoryHint: .isDirectory))
                }
            } catch { out.failed.append(sub) }
        }
        if !out.newlyMarked.isEmpty || !out.failed.isEmpty {
            Self.log.notice("iCloud guard: \(out.newlyMarked.count) marked, \(out.matched.count) matched, \(out.failed.count) failed")
        }
        return out
    }

    /// A folder with the attribute that no rule matches any more (a removed rule, a mark set by hand or by another
    /// tool), and what removing its mark would hand to iCloud.
    public struct Release: Sendable, Equatable {
        public struct Entry: Sendable, Equatable {
            public var name: String
            public var isDir: Bool
            public var files: Int
            public var bytes: Int64
        }
        public var path: String
        /// Its direct children that would sync, with the files and bytes below each.
        public var entries: [Entry] = []
        public var files = 0
        public var bytes: Int64 = 0
        /// Marked folders below it: they stay out of iCloud.
        public var keptOut: [String] = []
        /// Folders below it that a rule matches but that lack the attribute (a failed sweep): releasing would send them.
        public var unmarked: [String] = []
    }

    /// The marked folders below the root that no rule matches, with what each would release (marked folders below
    /// it excluded). Metadata only; never changes anything. Run after `sweep()`, so matching folders are marked.
    public func releasable() -> [Release] {
        var out: [Release] = []
        func isDir(_ url: URL) -> Bool {
            var st = stat()
            return lstat(url.path, &st) == 0 && st.st_mode & S_IFMT == S_IFDIR && !url.lastPathComponent.hasSuffix(".nosync")
        }
        func children(_ url: URL) -> [String] { (try? FileManager.default.contentsOfDirectory(atPath: url.path)) ?? [] }
        func join(_ rel: String, _ name: String) -> String { normalizedPath(rel.isEmpty ? name : rel + "/" + name) }
        // Files and bytes below `url`, pruning marked folders (into `release.keptOut`, and scanned for their own
        // releasable marks).
        func measure(_ rel: String, _ url: URL, into release: inout Release) -> (Int, Int64) {
            var total: (Int, Int64) = (0, 0)
            for name in children(url) {
                let childRel = join(rel, name), child = url.appending(path: name)
                if isDir(child) {
                    if Self.isMarked(child) {
                        release.keptOut.append(childRel)
                        if !rules.matches(childRel, isDir: true) { scan(childRel, child) }
                        continue
                    }
                    if rules.matches(childRel, isDir: true) { release.unmarked.append(childRel) }
                    let sub = measure(childRel, child, into: &release)
                    total = (total.0 + sub.0, total.1 + sub.1)
                } else {
                    var st = stat()
                    guard lstat(child.path, &st) == 0, st.st_mode & S_IFMT != S_IFDIR else { continue }
                    total = (total.0 + 1, total.1 + Int64(st.st_size))
                }
            }
            return total
        }
        func scan(_ rel: String, _ url: URL) {
            var release = Release(path: rel)
            for name in children(url).sorted() {
                let childRel = join(rel, name), child = url.appending(path: name)
                if isDir(child) {
                    if Self.isMarked(child) {
                        release.keptOut.append(childRel)
                        if !rules.matches(childRel, isDir: true) { scan(childRel, child) }
                        continue
                    }
                    if rules.matches(childRel, isDir: true) { release.unmarked.append(childRel) }
                    let (files, bytes) = measure(childRel, child, into: &release)
                    release.entries.append(.init(name: name, isDir: true, files: files, bytes: bytes))
                } else {
                    var st = stat()
                    guard lstat(child.path, &st) == 0, st.st_mode & S_IFMT != S_IFDIR else { continue }
                    release.entries.append(.init(name: name, isDir: false, files: 1, bytes: Int64(st.st_size)))
                }
            }
            release.files = release.entries.reduce(0) { $0 + $1.files }
            release.bytes = release.entries.reduce(0) { $0 + $1.bytes }
            out.append(release)
        }
        // Down to the stray marks: a matching folder is skipped whole (marked, it keeps all of it out).
        func find(_ rel: String, _ url: URL) {
            for name in children(url) {
                let childRel = join(rel, name), child = url.appending(path: name)
                guard isDir(child), !rules.matches(childRel, isDir: true) else { continue }
                if Self.isMarked(child) { scan(childRel, child) } else { find(childRel, child) }
            }
        }
        find("", root)
        return out.sorted { $0.path < $1.path }
    }

    /// Removes the attribute from `paths` (from `releasable()`), only after a full sweep marked every matching
    /// folder: refused when the sweep failed somewhere, or when a path is no longer releasable or has an unmarked
    /// matching folder below it. Returns what was released.
    public func release(_ paths: [String]) throws -> [Release] {
        let swept = sweep()
        guard swept.failed.isEmpty else {
            throw EngineError("iCloud marking failed for \(swept.failed.joined(separator: ", ")); nothing released")
        }
        let now = Dictionary(releasable().map { ($0.path, $0) }) { a, _ in a }
        let chosen = try paths.map { p -> Release in
            guard let r = now[p], r.unmarked.isEmpty else { throw EngineError("\(p) cannot be released safely") }
            return r
        }
        for r in chosen {
            guard removexattr(root.appending(path: r.path).path, Self.attribute, XATTR_NOFOLLOW) == 0 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            Self.log.notice("iCloud guard: released '\(r.path, privacy: .private)', \(r.files) files")
        }
        return chosen
    }

    /// `relPath` if it is a matching folder (and none of its ancestors is: those cover it already), marked now.
    /// For folders Swiftology itself creates, and for new-folder events.
    @discardableResult public func markIfMatching(_ relPath: String) throws -> Bool {
        let parts = relPath.split(separator: "/").map(String.init)
        guard let last = parts.last, !last.hasSuffix(".nosync"),
              rules.matches(relPath, isDir: true),
              !rules.isExcluded(parts.dropLast().joined(separator: "/"), isDir: true) || parts.count == 1
        else { return false }
        let url = root.appending(path: relPath, directoryHint: .isDirectory)
        var st = stat()
        guard lstat(url.path, &st) == 0, st.st_mode & S_IFMT == S_IFDIR, !Self.isMarked(url) else { return false }
        do {
            try Self.mark(url)
            return true
        } catch {
            Self.log.error("cannot mark '\(relPath, privacy: .private)': \(error, privacy: .public)")
            throw error
        }
    }

    /// Marks matching folders as soon as they are created or renamed in: a folder-only FSEvents stream with no
    /// latency, so iCloud sees as few of their items as possible. Runs until the task is cancelled.
    public func watchNewFolders(report: @Sendable (Sweep) async -> Void = { _ in }) async {
        let (events, continuation) = AsyncStream.makeStream(of: [String].self)
        let real = realpath(root.path, nil).map { p in defer { free(p) }; return String(cString: p) } ?? root.path
        let box = FolderBox(continuation: continuation, root: real)
        let queue = DispatchQueue(label: "swiftology.icloud-guard")
        var context = FSEventStreamContext(version: 0, info: Unmanaged.passUnretained(box).toOpaque(),
                                           retain: nil, release: nil, copyDescription: nil)
        let flags = kFSEventStreamCreateFlagFileEvents | kFSEventStreamCreateFlagNoDefer
        guard let stream = FSEventStreamCreate(nil, folderCallback, &context, [real] as CFArray,
                                               FSEventStreamEventId(kFSEventStreamEventIdSinceNow), 0,
                                               FSEventStreamCreateFlags(flags)) else {
            Self.log.error("FSEventStreamCreate failed for the iCloud guard")
            await report(Sweep(failed: ["."]))
            return
        }
        FSEventStreamSetDispatchQueue(stream, queue)
        guard FSEventStreamStart(stream) else {
            FSEventStreamInvalidate(stream)
            FSEventStreamRelease(stream)
            await report(Sweep(failed: ["."]))
            return
        }
        defer {
            queue.sync {
                FSEventStreamStop(stream)
                FSEventStreamInvalidate(stream)
                FSEventStreamRelease(stream)
            }
        }
        await withTaskCancellationHandler {
            for await paths in events {
                for path in Set(paths) where path == real || path.hasPrefix(real + "/") {
                    let sub = path == real ? "" : normalizedPath(String(path.dropFirst(real.count + 1)))
                    await report(sweep(sub))
                }
            }
        } onCancel: {
            continuation.finish()
        }
    }
}

private final class FolderBox: @unchecked Sendable {
    let continuation: AsyncStream<[String]>.Continuation
    let root: String
    init(continuation: AsyncStream<[String]>.Continuation, root: String) {
        self.continuation = continuation
        self.root = root
    }
}

private func folderCallback(_ stream: ConstFSEventStreamRef, _ info: UnsafeMutableRawPointer?, _ count: Int,
                            _ paths: UnsafeMutableRawPointer, _ flags: UnsafePointer<FSEventStreamEventFlags>,
                            _ ids: UnsafePointer<FSEventStreamEventId>) {
    guard let info else { return }
    let box = Unmanaged<FolderBox>.fromOpaque(info).takeUnretainedValue()
    let rescan = kFSEventStreamEventFlagMustScanSubDirs | kFSEventStreamEventFlagKernelDropped
        | kFSEventStreamEventFlagUserDropped | kFSEventStreamEventFlagRootChanged
    if (0..<count).contains(where: { Int(flags[$0]) & rescan != 0 }) {
        box.continuation.yield([box.root])
        return
    }
    let cPaths = paths.assumingMemoryBound(to: UnsafePointer<CChar>.self)
    let wanted = kFSEventStreamEventFlagItemIsDir
    let changed = kFSEventStreamEventFlagItemCreated | kFSEventStreamEventFlagItemRenamed
    let dirs = (0..<count).filter { Int(flags[$0]) & wanted != 0 && Int(flags[$0]) & changed != 0 }.map { String(cString: cPaths[$0]) }
    if !dirs.isEmpty { box.continuation.yield(dirs) }
}
