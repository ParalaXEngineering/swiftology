import CoreServices
import Foundation
import os

public enum WatchEvent: Sendable, Equatable {
    /// Relative paths that changed (hints: re-read them with lstat).
    case paths([String])
    /// Events were lost or the root moved: do a full scan.
    case rescan
}

/// FSEvents on `root`, file-level, 1 s latency. Stops when the consumer stops iterating or is cancelled.
public func watch(_ root: URL, exclusions: Exclusions) -> AsyncStream<WatchEvent> {
    AsyncStream { continuation in
        // FSEvents reports real paths (/private/var/..., not /var/...).
        let real = realpath(root.path, nil).map { p in defer { free(p) }; return String(cString: p) } ?? root.path
        let box = WatchBox(root: real, exclusions: exclusions, continuation: continuation)
        let queue = DispatchQueue(label: "swiftology.watcher")
        var context = FSEventStreamContext(version: 0, info: Unmanaged.passUnretained(box).toOpaque(),
                                           retain: nil, release: nil, copyDescription: nil)
        let flags = kFSEventStreamCreateFlagFileEvents | kFSEventStreamCreateFlagNoDefer | kFSEventStreamCreateFlagWatchRoot
        guard let stream = FSEventStreamCreate(nil, watchCallback, &context, [real] as CFArray,
                                               FSEventStreamEventId(kFSEventStreamEventIdSinceNow), 1.0,
                                               FSEventStreamCreateFlags(flags)) else {
            WatchBox.log.error("FSEventStreamCreate failed for \(real, privacy: .public)")
            continuation.finish()
            return
        }
        box.stream = stream
        FSEventStreamSetDispatchQueue(stream, queue)
        FSEventStreamStart(stream)
        continuation.onTermination = { _ in
            // Runs on the stream's queue, so no callback is in flight; `box` stays alive until then.
            queue.async {
                guard let stream = box.stream else { return }
                FSEventStreamStop(stream)
                FSEventStreamInvalidate(stream)
                FSEventStreamRelease(stream)
                box.stream = nil
            }
        }
    }
}

final class WatchBox: @unchecked Sendable {
    static let log = Logger(subsystem: subsystem, category: "watcher")
    let root: String
    let exclusions: Exclusions
    let continuation: AsyncStream<WatchEvent>.Continuation
    var stream: FSEventStreamRef?  // only touched on the stream's queue (and once before it starts)

    init(root: String, exclusions: Exclusions, continuation: AsyncStream<WatchEvent>.Continuation) {
        self.root = root
        self.exclusions = exclusions
        self.continuation = continuation
    }

    func handle(_ paths: [String], _ flags: [FSEventStreamEventFlags]) {
        let rescanFlags = kFSEventStreamEventFlagMustScanSubDirs | kFSEventStreamEventFlagKernelDropped
            | kFSEventStreamEventFlagUserDropped | kFSEventStreamEventFlagRootChanged
        var rel: [String] = [], seen = Set<String>()
        for (path, flag) in zip(paths, flags) {
            if Int(flag) & rescanFlags != 0 {
                Self.log.notice("FSEvents asks for a rescan (flags 0x\(String(flag, radix: 16), privacy: .public))")
                continuation.yield(.rescan)
                return
            }
            guard path.hasPrefix(root + "/") else { continue }
            let p = normalizedPath(String(path.dropFirst(root.count + 1)))
            // Coalesced flags (a dir replaced by a file of the same name) carry both: not a dir for the filter,
            // refresh() decides from lstat.
            let isDir = Int(flag) & kFSEventStreamEventFlagItemIsDir != 0 && Int(flag) & kFSEventStreamEventFlagItemIsFile == 0
            if !p.isEmpty && !exclusions.isExcluded(p, isDir: isDir) && seen.insert(p).inserted { rel.append(p) }
        }
        if !rel.isEmpty { continuation.yield(.paths(rel)) }
    }
}

private func watchCallback(_ stream: ConstFSEventStreamRef, _ info: UnsafeMutableRawPointer?, _ count: Int,
                           _ paths: UnsafeMutableRawPointer, _ flags: UnsafePointer<FSEventStreamEventFlags>,
                           _ ids: UnsafePointer<FSEventStreamEventId>) {
    guard let info else { return }
    let box = Unmanaged<WatchBox>.fromOpaque(info).takeUnretainedValue()
    let cPaths = paths.assumingMemoryBound(to: UnsafePointer<CChar>.self)
    box.handle((0..<count).map { String(cString: cPaths[$0]) }, Array(UnsafeBufferPointer(start: flags, count: count)))
}
