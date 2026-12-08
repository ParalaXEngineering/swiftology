// Port of the tools/sproto.py scenarios. Each runs in its own folder inside the developer sandbox (`DevSandbox`,
// default view 4 /test), asserts what the spike learned, and removes the folder. Writes anywhere else are refused
// by `testGuard`.
import Foundation
import SwiftologyEngine
import SprotoKit

let testView = DevSandbox.view
let testDir = DevSandbox.folder
let keychainService = DevSandbox.keychainService

struct GuardError: Error, CustomStringConvertible {
    let description: String
}

/// The scenarios may only write inside the developer sandbox.
@Sendable func testGuard(_ viewId: UInt64, _ path: String) throws {
    if viewId != testView || !path.hasPrefix(testDir + "/") || path.contains("..") {
        throw GuardError(description: "refusing to write outside \(testDir): view \(viewId) \(path)")
    }
}

struct CheckFailed: Error, CustomStringConvertible {
    let description: String
}

func check(_ condition: Bool, _ message: @autoclosure () -> String = "check failed") throws {
    if !condition { throw CheckFailed(description: message()) }
}

func bytes(_ s: String) -> PValue { .bytes(Data(s.utf8)) }

func randomData(_ count: Int) -> Data {
    var d = Data(count: count)
    d.withUnsafeMutableBytes { arc4random_buf($0.baseAddress, count) }
    return d
}

func openDrive(_ cfg: SessionConfig) async throws -> Drive {
    try await Drive(cfg: cfg, viewId: testView, writeGuard: testGuard)
}

func peakMemory() -> Int {
    var usage = rusage()
    getrusage(RUSAGE_SELF, &usage)
    return usage.ru_maxrss  // bytes on macOS
}

// MARK: - scenarios

func scLifecycle(_ d: Drive, _ root: String) async throws {
    let a = try await d.upload(root + "/a.txt", bytes("v1\n"))
    let b = try await d.upload(root + "/a.txt", bytes("v2\n"), syncId: a["sync_id"]?.int ?? 0)
    try check(b["file_id"] == a["file_id"] && (b["sync_id"]?.int ?? 0) > (a["sync_id"]?.int ?? 0), "modify keeps file_id")
    guard let n = try await d.node(root + "/a.txt") else { throw CheckFailed(description: "a.txt not listed") }
    try check(try await d.download(fileId: n.fileId, maxId: n.maxId) == bytes("v2\n"), "download returns v2")
    let e = try await d.upload(root + "/empty.txt", .bytes(Data()))
    try check(e["hash"]?.string == "31d6cfe0d16ae931b73c59d7e0c089c0", "empty file hash is MD4('')")
    let name = "Schéma été 日本 #1.txt".decomposedStringWithCanonicalMapping
    _ = try await d.upload(root + "/" + name, bytes("u\n"))
    let listed = try await d.node(root + "/" + name)
    let nfc = listed.map { $0.name.unicodeScalars.elementsEqual($0.name.precomposedStringWithCanonicalMapping.unicodeScalars) }
    try check(nfc == true, "server stores names as NFC")
    _ = try await d.mkdir(root + "/sub")
    let moved = try await d.rename(n, to: root + "/sub/b.txt")
    try check(Node(moved).fileId == n.fileId && moved["path"]?.string == root + "/sub/b.txt", "rename keeps file_id")
    guard let sub = try await d.node(root + "/sub") else { throw CheckFailed(description: "sub not listed") }
    _ = try await d.remove(sub)
    try check(try await d.node(root + "/sub") == nil, "remove on a folder is recursive")
}

func scLarge(_ d: Drive, _ root: String) async throws {
    let data = randomData(8 * 1024 * 1024)
    _ = try await d.upload(root + "/big.bin", .bytes(data))
    guard let n = try await d.node(root + "/big.bin") else { throw CheckFailed(description: "big.bin not listed") }
    try check(n.fileHash == md4(data), "server hash is MD4")
    try check(try await d.download(fileId: n.fileId, maxId: n.maxId) == .bytes(data), "8 MB one-shot round trip")
}

func scEvents(_ d: Drive, _ root: String) async throws {
    let since = try await d.getMaxSyncId()
    _ = try await d.upload(root + "/e.txt", bytes("e\n"))
    guard let e = try await d.node(root + "/e.txt") else { throw CheckFailed(description: "e.txt not listed") }
    _ = try await d.rename(e, to: root + "/f.txt")
    _ = try await d.mkdir(root + "/gone")
    _ = try await d.upload(root + "/gone/x.txt", bytes("x\n"))
    guard let gone = try await d.node(root + "/gone") else { throw CheckFailed(description: "gone not listed") }
    _ = try await d.remove(gone)
    let (evs, nxt) = try await d.pullEvent(since: since, path: root)
    var byPath: [String: PValue] = [:]
    for ev in evs { if let p = ev["path"]?.string { byPath[p] = ev } }
    try check((nxt ?? 0) > since, "next_sync_id advances")
    try check(byPath[root + "/e.txt"]?["type"]?.string == "move", "rename is a move event")
    try check(byPath[root + "/e.txt"]?["destination"]?["path"]?.string == root + "/f.txt", "move destination")
    try check(byPath[root + "/gone"]?["type"]?.string == "remove", "folder remove event")
    try check(byPath[root + "/gone/x.txt"] == nil, "children of a removed folder get no event")

    let first = try await d.longPoll(since: try await d.getMaxSyncId(), path: root, digest: "")
    let digest = first["profile_digest"]?.string ?? ""
    try check(first["profile_changed"]?.isTruthy ?? false, "no digest -> immediate profile_changed")
    let cursor = try await d.getMaxSyncId()
    let cfg = d.cfg
    async let woken = openDrive(cfg).longPoll(since: cursor, path: root, digest: digest)
    try await Task.sleep(for: .seconds(3))
    _ = try await d.upload(root + "/wake.txt", bytes("w\n"))
    let changes = try await woken["changes"]?.list ?? []
    try check(changes.contains(.int(d.viewId)), "long_poll reports the changed view")
}

func scConflicts(_ d: Drive, _ root: String) async throws {
    let a = try await d.upload(root + "/c.txt", bytes("base\n"))
    let aSync = a["sync_id"]?.int ?? 0
    let b = try await d.upload(root + "/c.txt", bytes("other device\n"), syncId: aSync)
    do {
        _ = try await d.upload(root + "/c.txt", bytes("stale edit\n"), syncId: aSync)
        throw CheckFailed(description: "stale sync_id was accepted")
    } catch SprotoError.server(let code, _) where code == 0x6003 {}
    let vs = try await d.listVersions(root + "/c.txt")
    try check(Array(vs.map { $0["sync_id"] }.prefix(2)) == [b["sync_id"], a["sync_id"]], "versions newest first")
    guard let n = try await d.node(root + "/c.txt") else { throw CheckFailed(description: "c.txt not listed") }
    let old = try await d.download(fileId: n.fileId, maxId: n.maxId, targetSyncId: aSync)
    try check(old == bytes("base\n"), "old version content")
    // Restore = re-upload the old content on top of the current version.
    let r = try await d.upload(root + "/c.txt", old ?? .null, syncId: n.syncId)
    guard let cur = try await d.node(root + "/c.txt") else { throw CheckFailed(description: "c.txt not listed") }
    try check(try await d.download(fileId: cur.fileId, maxId: cur.maxId) == bytes("base\n")
        && (r["sync_id"]?.int ?? 0) > n.syncId, "restore creates a new version")
}

func scStream(_ d: Drive, _ root: String) async throws {
    let size = 64 * 1024 * 1024, chunk = 1 << 20
    let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("sproto-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tmp) }
    let src = tmp.appendingPathComponent("src.bin"), dst = tmp.appendingPathComponent("dst.bin")
    FileManager.default.createFile(atPath: src.path, contents: nil)
    let f = try FileHandle(forWritingTo: src)
    for _ in 0..<(size / chunk) { try f.write(contentsOf: randomData(chunk)) }
    try f.close()
    let rss0 = peakMemory()
    _ = try await d.upload(root + "/stream.bin", .fileRef(src))
    guard let n = try await d.node(root + "/stream.bin") else { throw CheckFailed(description: "stream.bin not listed") }
    _ = try await d.download(fileId: n.fileId, maxId: n.maxId, dest: dst)
    let grew = Double(peakMemory() - rss0) / Double(1 << 20)
    try check(try md4(fileURL: src) == md4(fileURL: dst), "streamed file round trip")
    try check(grew < 32, "peak memory grew \(Int(grew)) MB for a 64 MB file")
    print("  64 MB streamed, peak memory +\(Int(grew)) MB")
}

let scenarios: [(String, @Sendable (Drive, String) async throws -> Void)] = [
    ("lifecycle", scLifecycle), ("stream", scStream), ("large", scLarge), ("events", scEvents),
    ("conflicts", scConflicts),
]

func runScenarios(_ names: [String]) async throws -> Bool {
    let cfg = try loadKeychainSession(service: keychainService)
    var failed = 0
    let wanted = names.isEmpty ? scenarios.map(\.0) : names
    for name in wanted {
        guard let run = scenarios.first(where: { $0.0 == name })?.1 else {
            print("FAIL \(name): unknown scenario")
            failed += 1
            continue
        }
        let root = "\(testDir)/relais-\(name)-\(Int(Date().timeIntervalSince1970))"
        let start = Date()
        do {
            let d = try await openDrive(cfg)
            _ = try await d.mkdir(root)
            try await run(d, root)
            print("PASS \(name) (\(String(format: "%.1f", Date().timeIntervalSince(start)))s)")
        } catch {
            failed += 1
            print("FAIL \(name): \(type(of: error)): \(error)")
        }
        do {
            let cleanup = try await openDrive(cfg)
            if let leftover = try await cleanup.node(root) { _ = try await cleanup.remove(leftover) }
        } catch {
            print("  cleanup of \(root) failed: \(error)")
        }
    }
    return failed == 0
}

// MARK: - selftest (no network)

func selftest() async throws {
    let sample: PValue = ["_action": "list", "view_id": 1, "big": .int(1 << 40), "ok": true, "none": nil,
                          "name": "Schéma", "arr": [1, "a", ["x": 2]], "blob": .bytes(Data([0, 1]))]
    let wire = Array(try await sample.encoded().readableBytesView)
    try check(wire.first == 0x42 && Array(wire[1..<10]) == [0x10, 0x00, 0x06] + Array("action".utf8),
              "dict tag and _action -> action")
    let back = try await PValue.decode(wire)
    var expected = sample
    expected["_action"] = nil
    expected["action"] = "list"
    expected["ok"] = 1
    try check(back == reorder(expected, like: back), "round trip: \(back)")
    try check(Array(try await PValue.int(300).encoded().readableBytesView) == [0x01, 0x02, 0x01, 0x2c], "int 300")
    try check(md4(Data("abc".utf8)) == "a448017aaf21d8525fc10ae87aa6729d", "md4 abc")
    try check(md4(Data("hello".utf8)) == "866437cb7a794bce2b727acc0362ee27", "md4 hello")
    let blob = randomData(200_001)
    var h = MD4()
    for i in stride(from: 0, to: blob.count, by: 777) { h.update(blob[i..<min(i + 777, blob.count)]) }
    try check(h.finalize() == md4(blob), "incremental MD4 matches one-shot")
    print("selftest ok")
}

/// Python dicts compare without order; ours keep it. Puts `v`'s keys in `like`'s order.
func reorder(_ v: PValue, like: PValue) -> PValue {
    guard case .dict(let ref) = like, case .dict = v else { return v }
    return .dict(ref.compactMap { f in v[f.key].map { PValue.Field(key: f.key, value: $0) } })
}

@main
struct Scenarios {
    static func main() async {
        let args = Array(CommandLine.arguments.dropFirst())
        do {
            switch args.first {
            case "selftest":
                try await selftest()
            case let name? where scenarios.contains(where: { $0.0 == name }) || name == "all":
                exit(try await runScenarios(name == "all" ? [] : args) ? 0 : 1)
            default:
                print("""
                    usage: swift run sproto-scenarios <scenario...> | all | selftest
                      scenarios: \(scenarios.map(\.0).joined(separator: ", "))
                      Writes only under \(testDir)/ on view \(testView). Session from Keychain item '\(keychainService)'.
                      SPROTO_DEBUG=1 hex-dumps traffic.
                    """)
            }
        } catch {
            print("error: \(error)")
            exit(1)
        }
    }
}
