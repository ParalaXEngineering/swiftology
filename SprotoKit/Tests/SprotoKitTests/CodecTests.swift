import Foundation
import NIOCore
import Testing
@testable import SprotoKit
@testable import sproto_scenarios

func wire(_ v: PValue) async throws -> [UInt8] { Array(try await v.encoded().readableBytesView) }

func tempDir() throws -> URL {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("sprotokit-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

/// Parent of every suite. Serialized because streams64MiBWithBoundedMemory measures process-wide peak memory,
/// which tests running alongside it would distort.
@Suite(.serialized) enum All {}

extension All {
    @Suite struct MD4Tests {
        @Test func vectors() {
            #expect(md4(Data()) == "31d6cfe0d16ae931b73c59d7e0c089c0")
            #expect(md4(Data("abc".utf8)) == "a448017aaf21d8525fc10ae87aa6729d")
            #expect(md4(Data("hello".utf8)) == "866437cb7a794bce2b727acc0362ee27")
            #expect(md4(Data("12345678901234567890123456789012345678901234567890123456789012345678901234567890".utf8))
                == "e33b4ddc9c38f2199c3e7b164fcc0536")  // RFC 1320 test suite
        }

        @Test func incrementalMatchesOneShot() {
            let blob = randomData(200_001)
            var h = MD4()
            for i in stride(from: 0, to: blob.count, by: 777) { h.update(blob[i..<min(i + 777, blob.count)]) }
            #expect(h.finalize() == md4(blob))
        }

        @Test func fileMatchesMemory() throws {
            let dir = try tempDir()
            defer { try? FileManager.default.removeItem(at: dir) }
            let data = randomData(3 * 1024 * 1024 + 5)
            let url = dir.appendingPathComponent("f.bin")
            try data.write(to: url)
            #expect(try md4(fileURL: url) == md4(data))
        }
    }

    @Suite struct CodecTests {
        @Test func ints() async throws {
            #expect(try await wire(300) == [0x01, 0x02, 0x01, 0x2c])
            #expect(try await wire(0) == [0x01, 0x01, 0x00])
            #expect(try await wire(255) == [0x01, 0x01, 0xff])
            #expect(try await wire(256) == [0x01, 0x02, 0x01, 0x00])
            #expect(try await wire(.int(1 << 16)) == [0x01, 0x04, 0x00, 0x01, 0x00, 0x00])
            #expect(try await wire(.int(1 << 32)) == [0x01, 0x08, 0, 0, 0, 1, 0, 0, 0, 0])
            #expect(try await wire(true) == [0x01, 0x01, 0x01])
            #expect(try await wire(nil) == [0x00, 0x00])
            #expect(try await wire("é") == [0x10, 0x00, 0x02, 0xc3, 0xa9])
        }

        @Test func selftestSampleRoundTrips() async throws {
            let sample: PValue = ["_action": "list", "view_id": 1, "big": .int(1 << 40), "ok": true, "none": nil,
                                  "name": "Schéma", "arr": [1, "a", ["x": 2]], "blob": .bytes(Data([0, 1]))]
            let bytes = try await wire(sample)
            #expect(bytes.first == 0x42)
            #expect(Array(bytes[1..<10]) == [0x10, 0x00, 0x06] + Array("action".utf8))
            let back = try await PValue.decode(bytes)
            #expect(back == ["action": "list", "view_id": 1, "big": .int(1 << 40), "ok": 1, "none": nil,
                             "name": "Schéma", "arr": [1, "a", ["x": 2]], "blob": .bytes(Data([0, 1]))])
        }

        @Test func nested() async throws {
            let v: PValue = ["a": [["b": [1, 2, ["c": []]]], [:], "s"], "d": [:]]
            #expect(try await PValue.decode(try await wire(v)) == v)
        }

        @Test func dictTag43() async throws {
            let bytes: [UInt8] = [0x43, 0x10, 0x00, 0x01, 0x61, 0x01, 0x01, 0x05, 0x40]
            #expect(try await PValue.decode(bytes) == ["a": 5])
        }

        @Test func depthLimit() async throws {
            func nestedLists(_ n: Int) -> [UInt8] { Array(repeating: 0x41, count: n) + Array(repeating: 0x40, count: n) }
            #expect(try await PValue.decode(nestedLists(257)).list?.count == 1)
            await #expect(throws: SprotoError.protocolError("nesting too deep")) {
                try await PValue.decode(nestedLists(258))
            }
        }

        @Test func unknownTag() async throws {
            await #expect(throws: SprotoError.protocolError("unknown PStream tag 0x99")) {
                try await PValue.decode([0x99])
            }
        }

        @Test func truncatedStream() async throws {
            await #expect(throws: SprotoError.connectionClosed) { try await PValue.decode([0x10, 0x00, 0x05, 0x61]) }
        }

        @Test func binaryStreamsToSink() async throws {
            let dir = try tempDir()
            defer { try? FileManager.default.removeItem(at: dir) }
            let data = randomData(3 * 1024 * 1024 + 17)
            let back = try await PValue.decode(try await wire(["data": .bytes(data), "n": 1]), sink: dir)
            guard case .fileRef(let url)? = back["data"] else { Issue.record("expected a fileRef, got \(back)"); return }
            #expect(url.deletingLastPathComponent().standardizedFileURL == dir.standardizedFileURL)
            #expect(url.lastPathComponent.hasPrefix(".relais-"))
            #expect(try Data(contentsOf: url) == data)
            #expect(back["n"] == 1)
        }

        @Test func encoderStreamsFileRef() async throws {
            let dir = try tempDir()
            defer { try? FileManager.default.removeItem(at: dir) }
            let data = randomData(3 * 1024 * 1024 + 3)
            let url = dir.appendingPathComponent("src.bin")
            try data.write(to: url)
            var flushes: [Int] = []
            var sent: [UInt8] = []
            var out = ByteBuffer()
            try await PValue.dict([.init(key: "file", value: .fileRef(url))]).encode(into: &out) { buf in
                flushes.append(buf.readableBytes)
                sent += buf.readableBytesView
                buf.clear()
            }
            sent += out.readableBytesView
            #expect(flushes.count == 3)
            #expect(flushes.allSatisfy { $0 >= 1 << 20 && $0 < 2 << 20 })
            #expect(sent == (try await wire(["file": .bytes(data)])))
        }
    }

    @Suite struct EnvelopeTests {
        let cfg = SessionConfig(host: "nas", user: "u", session: "S", serverId: "srv", certSha256: "fp",
                                deviceUuid: "dev", restoreId: "r1")

        @Test func shapeMatchesSproto() throws {
            let msg = envelope("list", cfg, ["view_id": 4, "_action": "override"])
            guard case .dict(let fields) = msg else { Issue.record("not a dict"); return }
            #expect(fields.map(\.key) == ["@proto", "_action", "_agent", "session", "view_id"])
            let proto = try #require(msg["@proto"])
            guard case .dict(let pf) = proto else { Issue.record("@proto not a dict"); return }
            #expect(pf.map(\.key) == ["type", "date", "version", "body-continue"])
            #expect(proto["type"] == "header")
            #expect(proto["version"] == ["major": 7, "minor": 0])
            #expect(proto["body-continue"] == false)
            let date = try #require(proto["date"]?.int)
            #expect(abs(Double(date) - Date().timeIntervalSince1970) < 5)
            #expect(msg["_action"] == "override")
            #expect(msg["_agent"] == ["platform": "mac", "type": "drive", "device_uuid": "dev", "restore_id": "r1",
                                      "version": ["major": 4, "minor": 0, "mini": 3, "build": 17892]])
            #expect(msg["session"] == "S")
            #expect(clientVersionString == "4.0.3-17892")
        }

        @Test func withoutConfigOrSession() {
            guard case .dict(let bare) = envelope("query_server_info", nil, ["get_all": true]) else { return }
            #expect(bare.map(\.key) == ["@proto", "_action", "get_all"])
            var login = cfg
            login.session = nil
            guard case .dict(let auth) = envelope("auth", login) else { return }
            #expect(auth.map(\.key) == ["@proto", "_action", "_agent"])
        }

        @Test func underscoreKeysLoseUnderscoreOnWire() async throws {
            let back = try await PValue.decode(try await wire(envelope("connect", cfg)))
            #expect(back["action"] == "connect" && back["agent"]?["platform"] == "mac" && back["_action"] == nil)
            #expect(back["@proto"]?["body-continue"] == 0)
        }

        @Test func sessionConfigMatchesKeychainJSON() throws {
            let json = #"{"host": "192.0.2.10", "user": "u", "session": "S", "server_id": "srv", "cert_sha256": "fp", "device_uuid": "dev", "restore_id": "r1"}"#
            let decoded = try JSONDecoder().decode(SessionConfig.self, from: Data(json.utf8))
            #expect(decoded == SessionConfig(host: "192.0.2.10", user: "u", session: "S", serverId: "srv",
                                             certSha256: "fp", deviceUuid: "dev", restoreId: "r1"))
            let keys = try #require(try JSONSerialization.jsonObject(with: JSONEncoder().encode(decoded)) as? [String: String])
            #expect(Set(keys.keys) == ["host", "user", "session", "server_id", "cert_sha256", "device_uuid", "restore_id"])
        }

        @Test func nodeFields() throws {
            let n = Node(["name": "a.txt", "path": "/test/a.txt", "file_id": 42, "sync_id": 7, "max_id": 9,
                          "file_type": "dir", "file_size": 3, "file_hash": "h", "mtime": 100, "extra": "kept"])
            #expect(try n.fileId == "42" && n.syncId == 7 && n.maxId == 9 && n.isDir && n.fileSize == 3 && n.mtime == 100)
            #expect(n.raw["extra"] == "kept")
            #expect(Node(["mtime": ["mtime": 200]]).mtime == 200 && Node(["path": "/x"]).mtime == nil)
            #expect(throws: SprotoError.protocolError("node has no sync_id")) { try Node(["path": "/x"]).syncId }
        }
    }

    @Suite struct GuardTests {
        @Test func onlyView4UnderTest() throws {
            try testGuard(4, "/test/x")
            try testGuard(4, "/test/relais-lifecycle-1/sub/b.txt")
            for (view, path) in [(1, "/test/x"), (4, "/test"), (4, "/testing/x"), (4, "/other/x"), (4, "/test/../x"),
                                 (5, "/test/x"), (4, "test/x")] as [(UInt64, String)] {
                #expect(throws: GuardError.self) { try testGuard(view, path) }
            }
        }
    }
}

@Suite struct UploadSnapshotTests {
    // The upload hashes and sends a clone: a save during the upload cannot mix two versions.
    @Test func snapshotKeepsTheVersionItWasTakenFrom() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let f = dir.appendingPathComponent("a.bin")
        try Data("v1".utf8).write(to: f)
        let c = try #require(cloneForUpload(f))
        defer { try? FileManager.default.removeItem(at: c.deletingLastPathComponent()) }
        try Data("version 2".utf8).write(to: f)
        #expect(try Data(contentsOf: c) == Data("v1".utf8))
        #expect(!c.path.hasPrefix(dir.path))
    }
}
