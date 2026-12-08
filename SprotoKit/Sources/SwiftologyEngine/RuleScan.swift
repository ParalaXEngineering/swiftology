import Foundation

public struct RuleScanMatch: Sendable, Equatable {
    public var pattern: String
    public var folders = 0
    public var files = 0
    public var bytes: Int64 = 0
    public var marked = 0
    public var unmarked: Int { folders - marked }
}

public struct RuleScanResult: Sendable, Equatable {
    public var nasRules: [RuleScanMatch] = []
    public var icloudRules: [RuleScanMatch] = []
    public var nasSuggestions: [RuleScanMatch] = []
    public var icloudSuggestions: [RuleScanMatch] = []
    public var examined = 0
    public var cancelled = false
    /// Unreadable folders make this a partial result; never present it as a complete analysis.
    public var unreadable: [String] = []
    public init() {}
}

/// `inICloud`: nil asks the file system.
public func scanRules(job: JobConfig, inICloud: Bool? = nil, progress: (Int) -> Void = { _ in }) throws -> RuleScanResult {
    try Task.checkCancellation()
    return try ruleScan(job: job, inICloud: inICloud ?? ICloudGuard.isInICloud(job.localRoot), progress: progress)
}

/// One metadata-only walk, including excluded trees so their rule totals can be measured.
func ruleScan(job: JobConfig, inICloud: Bool, progress: (Int) -> Void = { _ in }) throws -> RuleScanResult {
    let nas = job.effectivePresets + job.exclusions, icloud = job.icloudIgnore
    let nasRules = nas.map { Exclusions([$0]) }, cloudRules = icloud.map { Exclusions([$0]) }
    let active = Exclusions(job: job), listedCloud = Exclusions(icloud)
    let scanner = Scanner(root: job.localRoot, exclusions: Exclusions([]))
    var result = RuleScanResult(), throttle = ProgressThrottle()
    result.nasRules = nas.map { RuleScanMatch(pattern: $0) }
    result.icloudRules = icloud.map { RuleScanMatch(pattern: $0) }
    var folders: [(path: String, files: Int, bytes: Int64)] = []

    func walk(_ rel: String, _ full: String) throws -> (files: Int, bytes: Int64) {
        try Task.checkCancellation()
        var files = 0, bytes: Int64 = 0
        let names: [String]
        do { names = try FileManager.default.contentsOfDirectory(atPath: full) }
        catch { result.unreadable.append(rel); return (0, 0) }
        for name in names {
            try Task.checkCancellation()
            let path = normalizedPath(rel.isEmpty ? name : rel + "/" + name)
            let entry: LocalEntry?
            do { entry = try scanner.entry(path, fullPath: full + "/" + name) }
            catch { result.unreadable.append(path); continue }
            guard let e = entry, e.kind != .symlink else { continue }
            result.examined += 1
            if throttle.ready() { progress(result.examined) }
            if e.kind == .dir {
                for i in nasRules.indices where nasRules[i].matches(path, isDir: true) { result.nasRules[i].folders += 1 }
                let cloudMatches = cloudRules.indices.filter { cloudRules[$0].matches(path, isDir: true) }
                if !cloudMatches.isEmpty {
                    let marked = ICloudGuard.isMarked(URL(fileURLWithPath: full + "/" + name))
                    for i in cloudMatches {
                        result.icloudRules[i].folders += 1
                        if marked { result.icloudRules[i].marked += 1 }
                    }
                }
                let total = try walk(path, full + "/" + name)
                folders.append((path, total.files, total.bytes))
                files += total.files
                bytes += total.bytes
            } else {
                files += 1
                bytes += e.size
                for i in nasRules.indices where nasRules[i].isExcluded(path, isDir: false) {
                    result.nasRules[i].files += 1; result.nasRules[i].bytes += e.size
                }
                for i in cloudRules.indices where cloudRules[i].isExcluded(path, isDir: false) {
                    result.icloudRules[i].files += 1; result.icloudRules[i].bytes += e.size
                }
            }
        }
        return (files, bytes)
    }
    _ = try walk("", job.localRoot.path)
    // ponytail: known names or >=2,000 files averaging <64 KB; tune only after observing real job trees.
    let heavy: Set<String> = ["DerivedData", "__pycache__", ".pio", "build", ".cache", ".npm", ".gradle", "Pods",
                              ".venv", "venv", "target", ".next", "dist"]
    var suggestedNAS = Set<String>(), suggestedCloud = Set<String>()
    var patterns = Set<String>()
    let sorted = folders.sorted(by: { ($0.path.split(separator: "/").count, $0.path) < ($1.path.split(separator: "/").count, $1.path) })
    func folderPattern(_ path: String) -> String {
        escapeGlob(path) + "/"
    }
    for folder in sorted {
        try Task.checkCancellation()
        let name = (folder.path as NSString).lastPathComponent
        if !active.isExcluded(folder.path, isDir: true), !hasAncestor(folder.path, in: suggestedNAS),
           heavy.contains(name) || folder.files >= 2_000 && folder.bytes / Int64(folder.files) < 64_000 {
            suggestedNAS.insert(folder.path)
            patterns.insert(folderPattern(name))
        }
        // ponytail: iCloud suggestions use logical size >=5 GB, outermost only; no provider quota estimate.
        if inICloud, !listedCloud.isExcluded(folder.path, isDir: true), !hasAncestor(folder.path, in: suggestedCloud),
           heavy.contains(name) || folder.bytes >= 5_000_000_000 {
            suggestedCloud.insert(folder.path)
            result.icloudSuggestions.append(RuleScanMatch(pattern: folderPattern(folder.path), folders: 1,
                                                           files: folder.files, bytes: folder.bytes))
        }
    }
    for pattern in patterns.sorted() {
        let rule = Exclusions([pattern])
        var row = RuleScanMatch(pattern: pattern), matched = Set<String>()
        // Measure the whole basename rule, including nonqualifying folders, without counting nested trees twice.
        for folder in sorted {
            try Task.checkCancellation()
            if rule.matches(folder.path, isDir: true), !hasAncestor(folder.path, in: matched) {
                matched.insert(folder.path)
                row.folders += 1; row.files += folder.files; row.bytes += folder.bytes
            }
        }
        result.nasSuggestions.append(row)
    }
    progress(result.examined)
    return result
}
