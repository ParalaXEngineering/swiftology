import Foundation

/// What to do for one path. Only mkdir, upload, rename and remove touch the NAS.
public enum Action: Sendable, Equatable {
    case mkdir(LocalEntry)
    /// syncId: the NAS version we last wrote (0 for a new file).
    case upload(LocalEntry, syncId: UInt64)
    /// Same content, new metadata (mtime or inode): DB only.
    case updateDB(LocalEntry, md4: String?)
    /// Keeps the NAS file_id and history. For a dir, its children move with it.
    case rename(from: Item, to: LocalEntry)
    /// Recursive on the NAS for a dir; the dir's children are dropped from the DB with it.
    case remove(Item)
    /// Recorded as excluded in the DB, never touched on the NAS.
    case exclude(LocalEntry, reason: String)
    /// Drop the row, nothing on the NAS (an excluded item that vanished, a child of a newly excluded dir).
    case forget(String)
    /// A dir that cannot be listed: recorded as an issue, its NAS copy kept as is.
    case issue(LocalEntry, kind: String)

    public var name: String {
        switch self {
        case .mkdir: "mkdir"
        case .upload: "upload"
        case .updateDB: "updateDB"
        case .rename: "rename"
        case .remove: "remove"
        case .exclude: "exclude"
        case .forget: "forget"
        case .issue: "issue"
        }
    }

    /// An upload over a NAS version we wrote.
    public var isOverwrite: Bool { if case .upload(_, let s) = self { s > 0 } else { false } }

    public var path: String {
        switch self {
        case .mkdir(let e), .upload(let e, _), .updateDB(let e, _), .exclude(let e, _), .rename(_, let e), .issue(let e, _):
            e.relPath
        case .remove(let i): i.path
        case .forget(let p): p
        }
    }
}

public struct Plan: Sendable, Equatable {
    public var actions: [Action]
    /// Action name -> count.
    public var counts: [String: Int]
    /// NAS items this plan removes or overwrites (a removed dir counts with its children).
    public var destructive: Int
    public var needsConfirmation: Bool
    /// A remove also takes NAS copies kept on purpose that the DB no longer tracks: `destructive` is a lower bound.
    public var untracked: Bool
    /// The limit `destructive` was checked against: the job's deletionThreshold minus what the last 10 minutes
    /// removed, or 0 when the job folder was replaced.
    public var threshold: Int
    /// Why the JobRunner asks when it is not just `destructive > threshold` or `untracked`: "job folder replaced",
    /// "declined earlier" (a removal while an earlier plan stays declined). nil otherwise.
    public var reason: String?

    public init(actions: [Action], destructive: Int, threshold: Int, untracked: Bool = false) {
        self.actions = actions
        self.destructive = destructive
        self.untracked = untracked
        self.threshold = threshold
        counts = actions.reduce(into: [:]) { $0[$1.name, default: 0] += 1 }
        needsConfirmation = destructive > threshold || untracked
    }

    /// NAS items this plan removes (a removed dir counts with its children): `destructive` without the overwrites,
    /// which keep the replaced version in the NAS history.
    public var removed: Int { destructive - actions.filter(\.isOverwrite).count }

    /// Every removed or overwritten path, removed ones first, for the confirmation list.
    public var destructiveRows: [(path: String, removed: Bool)] {
        actions.compactMap { if case .remove = $0 { ($0.path, true) } else { nil } }
            + actions.filter(\.isOverwrite).map { ($0.path, false) }
    }

    /// Up to 10 removed or overwritten paths, for the summary.
    public var samples: [String] { destructiveRows.prefix(10).map(\.path) }

    public var summary: String {
        let c = counts.sorted { $0.key < $1.key }.map { "\($0.key) \($0.value)" }.joined(separator: ", ")
        return "\(actions.count) actions (\(c)); \(destructive)\(untracked ? "+" : "") NAS items removed or overwritten"
            + (samples.isEmpty ? "" : "\n  e.g. " + samples.joined(separator: "\n       "))
    }
}

/// Diffs local entries against the DB base (section 5.2) and orders the result (5.4). Pure: `hash` (relPath ->
/// md4, nil if unreadable) is only called when size or mtime changed. Run it on complete subtrees: a full scan, or
/// the hinted paths with everything below them on both sides.
public func plan(local: [LocalEntry], base: [Item], threshold: Int = 500,
                 now: Int64 = Int64(Date().timeIntervalSince1970),
                 progress: (Int, String, Int) -> Void = { _, _, _ in }, hash: (String) -> String?) -> Plan {
    let localBy = Dictionary(local.map { ($0.relPath, $0) }, uniquingKeysWith: { a, _ in a })
    var baseBy = Dictionary(base.map { ($0.path, $0) }, uniquingKeysWith: { a, _ in a })
    var actions: [Action] = []
    var destructive = 0
    var compared = 0, throttle = ProgressThrottle()
    // An excluded row with a file_id is a NAS copy kept on purpose (a dir linked back from another disk, a path
    // excluded after it was synced) whose content the DB stopped tracking. Removing it, or a dir above it, removes
    // an unknown number of NAS items: always asked. ponytail: the real count needs a NAS listing.
    var untracked = false

    // Exclusions and symlinks first: recorded, never sent.
    var excludedDirs = Set<String>()
    for e in local where e.excluded || e.kind == .symlink {
        compared += 1
        if throttle.ready() { progress(compared, e.relPath, actions.count) }
        // A dir replaced by a symlink (moved to another disk, linked back) keeps its NAS copy, as compare() does.
        if e.kind == .dir || e.kind == .symlink { excludedDirs.insert(e.relPath) }
        // ponytail: symlinks are never uploaded (protocol format unverified, section 13); the inside/outside-root
        // rule of 5.6 comes with it.
        let reason = e.excluded ? "excluded" : "symlink"
        if let b = baseBy[e.relPath], b.state == .excluded, b.issueMsg == reason { continue }
        actions.append(.exclude(e, reason: reason))
    }
    // What is below a dir that cannot be listed is unknown: never removed, never forgotten.
    let unreadable = Set(local.filter { $0.readError != nil }.map(\.relPath))
    func syncable(_ e: LocalEntry) -> Bool { !e.excluded && e.kind != .symlink }

    // Renames: a vanished base item (or one whose path now holds another kind) whose inode reappears at a new
    // path. Shallow first, so a renamed dir's children are remapped under the new name before they are looked at.
    // An issue row never created on the NAS (a dir that could not be listed) holds no NAS copy: no obstacle.
    func free(_ p: String) -> Bool { baseBy[p].map { $0.state == .issue && $0.fileId == nil } ?? true }
    var newByInode: [UInt64: LocalEntry] = [:]
    for e in local where syncable(e) && free(e.relPath) { newByInode[e.inode] = e }
    // Rows below an unreadable dir are still there as far as we know: never a rename source.
    var queue = baseBy.values.filter { b in
        localBy[b.path].map { $0.kind != b.kind } ?? true && b.state != .excluded && !hasAncestor(b.path, in: unreadable)
    }
        .sorted { ($0.path.count, $0.path) < ($1.path.count, $1.path) }
    var i = 0
    while i < queue.count {
        let item = queue[i]
        i += 1
        guard baseBy[item.path] == item, let ino = item.inode, let e = newByInode[ino], e.kind == item.kind,
              free(e.relPath) else { continue }
        actions.append(.rename(from: item, to: e))
        newByInode[ino] = nil
        baseBy[item.path] = nil
        var moved = item
        moved.path = e.relPath
        // A pending source is a rename that waited (or an upload that failed): its stats decide what else to send.
        if moved.state == .pending { moved.state = .synced }
        // An issue file records the stats of the version that failed, not of the NAS copy: a rename (often the fix
        // for a refused name) looks at its content again.
        if moved.state == .issue && moved.kind == .file { moved.mtimeNs = nil }
        baseBy[e.relPath] = moved
        guard item.kind == .dir else { continue }
        // ponytail: O(rows) per renamed dir (1000 sibling dirs renamed at once in a 100k-row base: about 8 s); a
        // sorted path index if mass dir renames show up. A renamed parent costs one pass, its children none.
        let prefix = item.path + "/"
        for child in baseBy.values where child.path.hasPrefix(prefix) {
            baseBy[child.path] = nil
            var c = child
            c.path = e.relPath + child.path.dropFirst(item.path.count)
            baseBy[c.path] = c
            if localBy[c.path] == nil && !hasAncestor(c.path, in: unreadable) { queue.append(c) }
        }
    }

    // Built once (removes are counted per row, a 10k-file folder emptied must not cost 10k passes over the base).
    let kept = baseBy.values.filter { $0.state == .excluded && $0.fileId != nil }.map(\.path)
    func keepsUntracked(_ b: Item) -> Bool { kept.contains { $0 == b.path || isUnder($0, b.path) } }
    lazy var below: [String: Int] = {  // dir -> rows below it
        var n: [String: Int] = [:]
        for p in baseBy.keys {
            var d = parentPath(p)
            while !d.isEmpty {
                n[d, default: 0] += 1
                d = parentPath(d)
            }
        }
        return n
    }()

    // Present locally.
    var removedDirs = Set<String>()
    for e in local where syncable(e) {
        compared += 1
        if throttle.ready() { progress(compared, e.relPath, actions.count) }
        if let kind = e.readError, (baseBy[e.relPath]?.kind ?? .dir) == .dir {
            let b = baseBy[e.relPath]
            if b?.state != .issue || b?.issueKind != kind { actions.append(.issue(e, kind: kind)) }
            continue
        }
        guard let b = baseBy[e.relPath] else {
            actions.append(e.kind == .dir ? .mkdir(e) : .upload(e, syncId: 0))
            continue
        }
        if b.kind != e.kind {
            // An excluded row (a symlink that was a dir) keeps the old NAS copy on purpose: never removed here.
            // A file over one with a file_id would meet that copy (most likely the dir it was) on the NAS: removed
            // first, asked (its size is unknown). ponytail: a NAS file there costs a question for one overwrite.
            if b.state != .excluded || (b.fileId != nil && e.kind == .file) {
                actions.append(.remove(b))
                destructive += 1 + (below[b.path] ?? 0)
                if keepsUntracked(b) { untracked = true }
                if b.kind == .dir { removedDirs.insert(b.path) }
            }
            actions.append(e.kind == .dir ? .mkdir(e) : .upload(e, syncId: 0))
            continue
        }
        switch b.state {
        case .pending, .excluded:
            guard b.state == .excluded || (b.retryAt ?? 0) <= now else { continue }
            actions.append(e.kind == .dir ? .mkdir(e) : .upload(e, syncId: b.syncId ?? 0))
            if e.kind == .file && (b.syncId ?? 0) > 0 { destructive += 1 }  // overwrites a NAS version
            continue
        case .issue where b.size == e.size && b.mtimeNs == e.mtimeNs && b.inode == e.inode:
            continue  // no retry until the file changes
        case .issue, .synced:
            break
        }
        if e.kind == .dir {
            // An issue dir already on the NAS (it was unreadable) only needs its row back to synced.
            if b.state == .issue { actions.append(b.fileId == nil ? .mkdir(e) : .updateDB(e, md4: nil)) }
            else if b.inode != e.inode { actions.append(.updateDB(e, md4: nil)) }
            continue
        }
        if b.size == e.size && b.mtimeNs == e.mtimeNs && b.inode == e.inode { continue }
        // Something changed: compare content. A new inode alone can be a same-size copy with a preserved mtime
        // (cp -p, rsync -t). Hashing an evicted file would download it: an evicted file is uploaded (the executor
        // downloads it first), unless only its inode changed.
        if b.size == e.size, !e.isEvicted, let h = hash(e.relPath), h == b.md4 {
            actions.append(.updateDB(e, md4: h))
        } else if e.isEvicted && b.state == .synced && b.size == e.size && b.mtimeNs == e.mtimeNs {
            actions.append(.updateDB(e, md4: b.md4))
        } else {
            actions.append(.upload(e, syncId: b.syncId ?? 0))
            if (b.syncId ?? 0) > 0 { destructive += 1 }
        }
    }

    // Missing locally: one remove per vanished subtree. A file moved to the Trash is removed on the NAS at once; put
    // back, it is a new NAS file (its old versions stay with the removed one, in the NAS recycle bin).
    // ponytail: no grace period for vanished files.
    for b in baseBy.values.sorted(by: { $0.path < $1.path }) where localBy[b.path] == nil {
        compared += 1
        if throttle.ready() { progress(compared, b.path, actions.count) }
        if hasAncestor(b.path, in: unreadable) { continue }
        if b.state == .excluded || hasAncestor(b.path, in: excludedDirs) {
            actions.append(.forget(b.path))
            continue
        }
        if hasAncestor(b.path, in: removedDirs) { continue }
        actions.append(.remove(b))
        destructive += 1
        if keepsUntracked(b) { untracked = true }
        if b.kind == .dir {
            removedDirs.insert(b.path)
            destructive += below[b.path] ?? 0
        }
    }

    progress(compared, "", actions.count)
    return Plan(actions: ordered(actions, localPaths: Set(localBy.keys)), destructive: destructive, threshold: threshold,
                untracked: untracked)
}

/// Section 5.4: forget first; then the actions that shape the tree (removes of a path that comes back as another
/// kind, mkdirs, renames) in dependency order; updateDB, exclude and issue after them, so they land on the row a
/// rename moved there and never change the row a rename is about to move away; uploads, smallest first; removes last.
func ordered(_ actions: [Action], localPaths: Set<String>) -> [Action] {
    // Level of a tree action: it runs after whatever creates its parent dir (a mkdir, a rename into place), after
    // the rename that brings its source into place, and after whatever frees its path (a rename away, a
    // kind-change remove). A kind-change remove runs after the renames that take something out of it.
    var producer: [String: Action] = [:]
    var renames: [(from: String, action: Action)] = [], replaced: [String: Action] = [:]
    for a in actions {
        switch a {
        case .mkdir: producer[a.path] = a
        case .rename(let from, _):
            producer[a.path] = a
            renames.append((from.path, a))
        case .remove(let i) where localPaths.contains(i.path): replaced[i.path] = a
        default: break
        }
    }
    var memo: [String: Int] = [:]
    func pathLevel(_ p: String) -> Int {  // when p (or the dir it is in) is in place on the NAS
        var d = p
        while !d.isEmpty {
            if let a = producer[d] { return level(a) }
            d = parentPath(d)
        }
        return 0
    }
    func freedLevel(_ p: String) -> Int {
        let away = renames.filter { $0.from == p || isUnder($0.from, p) }.map { level($0.action) }
        return max(away.max() ?? 0, replaced[p].map(level) ?? 0)
    }
    func level(_ a: Action) -> Int {
        let key = a.name + " " + a.path
        if let l = memo[key] { return l }
        memo[key] = 0  // never loops, even on a malformed plan
        let l: Int = switch a {
        case .mkdir(let e): max(pathLevel(parentPath(e.relPath)), freedLevel(e.relPath)) + 1
        case .rename(let from, let e):
            max(pathLevel(parentPath(e.relPath)), pathLevel(parentPath(from.path)), freedLevel(e.relPath)) + 1
        // ...and after the rename that brings it into place (a kind change inside a renamed dir).
        case .remove(let i):
            max(renames.filter { isUnder($0.from, i.path) }.map { level($0.action) }.max() ?? -1, pathLevel(parentPath(i.path))) + 1
        default: 0
        }
        memo[key] = l
        return l
    }
    func depth(_ p: String) -> Int { p.split(separator: "/").count }
    func key(_ a: Action) -> (Int, Int, Int64, String) {
        switch a {
        case .forget: (0, 0, 0, a.path)
        case .updateDB, .exclude, .issue: (2, 0, -1, a.path)
        case .remove(let i) where localPaths.contains(i.path): (1, level(a), 0, a.path)
        case .mkdir, .rename: (1, level(a), Int64(depth(a.path)), a.path)
        case .upload(let e, _): (2, 0, e.size, a.path)
        case .remove: (3, 0, 0, a.path)
        }
    }
    return actions.sorted { key($0) < key($1) }
}
