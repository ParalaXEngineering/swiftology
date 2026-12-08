import Foundation
import NIOCore
import NIOPosix
import NIOSSL
import Synchronization
import Testing
@testable import SprotoKit
@testable import sproto_scenarios

typealias ServerReader = PReader<NIOAsyncChannelInboundStream<ByteBuffer>.AsyncIterator>
typealias Script<T> = @Sendable (ServerReader, any NIOCore.Channel) async throws -> T

/// Runs `client` against a one-connection fake Drive Server on 127.0.0.1 driven by `script`.
@discardableResult
func withFakeServer<T: Sendable>(_ script: @escaping Script<T>, client: (Int) async throws -> Void) async throws -> T {
    try await withFakeServer([script], client: client)
}

/// One script per accepted connection, in order; returns the last script's result.
@discardableResult
func withFakeServer<T: Sendable>(_ scripts: [Script<T>], client: (Int) async throws -> Void) async throws -> T {
    let server = try await ServerBootstrap(group: MultiThreadedEventLoopGroup.singleton)
        .bind(host: "127.0.0.1", port: 0) { child in
            child.eventLoop.makeCompletedFuture {
                try NIOAsyncChannel<ByteBuffer, ByteBuffer>(wrappingChannelSynchronously: child)
            }
        }
    let port = try #require(server.channel.localAddress?.port)
    async let result: T = server.executeThenClose { connections in
        var results: [T] = []
        for try await conn in connections {
            let script = scripts[results.count]
            results.append(try await conn.executeThenClose { inbound, _ in
                try await script(PReader(inbound.makeAsyncIterator()), conn.channel)
            })
            if results.count == scripts.count { return results[results.count - 1] }
        }
        throw SprotoError.connectionClosed
    }
    try await client(port)
    return try await result
}

func header(_ cmd: UInt8) -> [UInt8] { [0x25, 0x52, 0x18, 0x14, 0x46, cmd, 0x00, 0x00] }

/// Reads one request: the 8-byte header, then one PStream value.
func readRequest(_ r: ServerReader) async throws -> (header: [UInt8], body: PValue) {
    let h = Array(try await r.read(8).readableBytesView)
    return (h, try await r.value())
}

func send(_ ch: any NIOCore.Channel, _ bytes: [UInt8]) async throws {
    try await ch.writeAndFlush(ByteBuffer(bytes: bytes)).get()
}

/// A server that answers one request with `reply` (raw bytes).
func replying(_ reply: [UInt8]) -> @Sendable (ServerReader, any NIOCore.Channel) async throws -> PValue {
    { r, ch in
        let req = try await readRequest(r)
        try await send(ch, reply)
        return req.body
    }
}

extension All {
    @Suite struct ChannelTests {
        @Test func replyWithoutHeader() async throws {
            let ok = try await wire(["ok": 1])
            try await withFakeServer(replying(ok)) { port in
                let ch = try await Channel(host: "127.0.0.1", port: port)
                #expect(try await ch.call(SCMD.request, ["_action": "x"]) == ["ok": 1])
            }
        }

        @Test func replyWithHeader() async throws {
            let ok = try await header(SCMD.request) + wire(["ok": 2])
            try await withFakeServer(replying(ok)) { port in
                let ch = try await Channel(host: "127.0.0.1", port: port)
                #expect(try await ch.call(SCMD.request, ["_action": "x"]) == ["ok": 2])
            }
        }

        @Test func skipsKeepAlive() async throws {
            let reply = try await wire(["type": "keep_alive"]) + header(SCMD.request) + wire(["type": "keep_alive"])
                + wire(["ok": 3])
            try await withFakeServer(replying(reply)) { port in
                let ch = try await Channel(host: "127.0.0.1", port: port)
                #expect(try await ch.call(SCMD.request, ["_action": "x"]) == ["ok": 3])
            }
        }

        @Test func concatenatesBodyContinue() async throws {
            let part1: PValue = ["@proto": ["body-continue": true], "a": 1]
            let part2: PValue = ["@proto": ["body-continue": false], "b": 2]
            let reply = try await wire(part1) + header(SCMD.request) + wire(part2)
            try await withFakeServer(replying(reply)) { port in
                let ch = try await Channel(host: "127.0.0.1", port: port)
                #expect(try await ch.call(SCMD.request, ["_action": "x"]) == .list([
                    ["@proto": ["body-continue": 1], "a": 1], ["@proto": ["body-continue": 0], "b": 2],
                ]))
            }
        }

        @Test func errorDictThrowsServerError() async throws {
            let reply = try await wire(["error": ["code": 0x6003, "reason": "stale"]])
            try await withFakeServer(replying(reply)) { port in
                let ch = try await Channel(host: "127.0.0.1", port: port)
                do {
                    _ = try await ch.call(SCMD.request, ["_action": "upload"])
                    Issue.record("expected a server error")
                } catch let e as SprotoError {
                    #expect(e == .server(code: 0x6003, reason: "stale"))
                    #expect(e.description == "server error 24579 (0x6003): stale")
                }
            }
        }

        @Test func requestBytesOnTheWire() async throws {
            let body: PValue = ["_action": "list", "view_id": 4, "blob": .bytes(Data(repeating: 7, count: 3 << 20))]
            let expected = try await header(SCMD.list) + wire(body)
            let count = expected.count
            let got = try await withFakeServer({ r, ch in
                let bytes = Array(try await r.read(count).readableBytesView)
                try await send(ch, try await wire(["ok": 1]))
                return bytes
            }) { port in
                let ch = try await Channel(host: "127.0.0.1", port: port)
                _ = try await ch.call(SCMD.list, body)
            }
            #expect(got == expected)
        }

        @Test func binaryReplyStreamsToSink() async throws {
            let dir = try tempDir()
            defer { try? FileManager.default.removeItem(at: dir) }
            let data = randomData(5 << 20)
            let reply = try await header(SCMD.request) + wire(["file": ["data": .bytes(data), "hash": .string(md4(data))]])
            try await withFakeServer(replying(reply)) { port in
                let ch = try await Channel(host: "127.0.0.1", port: port)
                let res = try await ch.call(SCMD.request, ["_action": "download"], sink: dir)
                guard case .fileRef(let url)? = res["file"]?["data"] else { Issue.record("no fileRef in \(res)"); return }
                #expect(try md4(fileURL: url) == md4(data))
            }
        }

        /// sc_stream offline: a 64 MiB file goes up and comes back down with peak memory growth < 32 MiB.
        @Test func streams64MiBWithBoundedMemory() async throws {
            let dir = try tempDir()
            defer { try? FileManager.default.removeItem(at: dir) }
            let chunk = randomData(1 << 20), count = 64
            var h = MD4()
            for _ in 0..<count { h.update(chunk) }
            let expectedHash = h.finalize()
            let src = dir.appendingPathComponent("src.bin")
            FileManager.default.createFile(atPath: src.path, contents: nil)
            let f = try FileHandle(forWritingTo: src)
            for _ in 0..<count { try f.write(contentsOf: chunk) }
            try f.close()
            let serverDir = dir.appendingPathComponent("server")
            try FileManager.default.createDirectory(at: serverDir, withIntermediateDirectories: true)

            let rss0 = peakMemory()
            let uploaded = try await withFakeServer({ r, ch in
                _ = try await r.read(8)
                let up = (header: [UInt8](), body: try await r.value(sink: serverDir))  // streamed to disk here too
                try await send(ch, try await wire(["ok": 1]))
                _ = try await readRequest(r)  // download
                try await send(ch, try await header(SCMD.request) + [0x42] + wire("data") + [0x30])
                var size = ByteBuffer()
                size.writeInteger(UInt64(chunk.count * count))
                try await ch.writeAndFlush(size).get()
                for _ in 0..<count { try await ch.writeAndFlush(ByteBuffer(bytes: chunk)).get() }
                try await send(ch, [0x40])
                guard case .fileRef(let url)? = up.body["data"] else { return "" }
                return try md4(fileURL: url)
            }) { port in
                let ch = try await Channel(host: "127.0.0.1", port: port)
                _ = try await ch.call(SCMD.request, ["data": .fileRef(src)])
                let res = try await ch.call(SCMD.request, ["_action": "download"], sink: dir)
                guard case .fileRef(let url)? = res["data"] else { Issue.record("no fileRef in \(res)"); return }
                #expect(try md4(fileURL: url) == expectedHash)
            }
            let grew = (peakMemory() - rss0) >> 20
            #expect(uploaded == expectedHash)
            #expect(grew < 32, "peak memory grew \(grew) MiB")
        }

        /// Backpressure: while the client does not read, the server cannot push the 64 MiB reply into client
        /// memory; its writes stall once the kernel socket buffers are full.
        @Test func slowReaderHoldsBackServer() async throws {
            let dir = try tempDir()
            defer { try? FileManager.default.removeItem(at: dir) }
            let chunk = ByteBuffer(bytes: randomData(1 << 20)), count = 64
            let sent = Mutex(0)
            try await withFakeServer({ r, ch in
                _ = try await readRequest(r)
                var head = ByteBuffer(bytes: [0x42] + (try await wire("data")) + [0x30])
                head.writeInteger(UInt64(chunk.readableBytes * count))
                try await ch.writeAndFlush(head).get()
                for _ in 0..<count {
                    try await ch.writeAndFlush(chunk).get()
                    sent.withLock { $0 += 1 }
                }
                try await send(ch, [0x40])
                return 0
            }) { port in
                let ch = try await Channel(host: "127.0.0.1", port: port)
                try await ch.send(SCMD.request, ["_action": "download"])
                try await Task.sleep(for: .milliseconds(500))  // the reader is stalled
                let early = sent.withLock { $0 }
                #expect(early < 32, "server pushed \(early) MiB to a reader that read nothing")
                let res = try await ch.recv(sink: dir)
                guard case .fileRef(let url)? = res["data"] else { Issue.record("no fileRef in \(res)"); return }
                let size = try FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int
                #expect(size == chunk.readableBytes * count)
                #expect(sent.withLock { $0 } == count)
            }
        }

        @Test func startTLSPinsLeafFingerprint() async throws {
            let fp = try await withFakeServer({ r, ch in
                let req = try await readRequest(r)
                #expect(req.header == header(SCMD.ssl2))
                #expect(req.body == ["action": "encrypt_channel"])
                try await switchToTLS(ch, reply: try await wire(["ok": 1]))
                let second = try await readRequest(r)  // now over TLS
                try await send(ch, try await wire(["echo": second.body["action"] ?? nil]))
                return "done"
            }) { port in
                let ch = try await Channel(host: "127.0.0.1", port: port)
                let got = try await ch.startTLS()
                #expect(got == testCertSHA256)
                #expect(try await ch.call(SCMD.request, ["_action": "ping"]) == ["echo": "ping"])
            }
            #expect(fp == "done")
        }

        @Test func startTLSRejectsChangedCertificate() async throws {
            _ = try await withFakeServer({ r, ch in
                _ = try await readRequest(r)
                try await switchToTLS(ch, reply: try await wire(["ok": 1]))
                _ = try? await readRequest(r)
                return 0
            }) { port in
                let ch = try await Channel(host: "127.0.0.1", port: port)
                await #expect(throws: SprotoError.certificateChanged(expected: "00", got: testCertSHA256)) {
                    try await ch.startTLS(expectedFingerprint: "00")
                }
                await ch.close()
            }
        }

        @Test func failedCallDropsConnection() async throws {
            let reply = try await wire(["data": .bytes(Data(count: 1000))]) + wire(["ok": 1])
            try await withFakeServer({ r, ch in
                _ = try await readRequest(r)
                try await send(ch, reply)
                _ = try? await readRequest(r)
                return 0
            }) { port in
                let ch = try await Channel(host: "127.0.0.1", port: port)
                let missing = URL(fileURLWithPath: "/nonexistent-\(UUID().uuidString)")
                await #expect(throws: CocoaError.self) { try await ch.call(SCMD.request, ["_action": "x"], sink: missing) }
                // The rest of the binary is still unread: the next call must not read it as a reply.
                do {
                    _ = try await ch.call(SCMD.request, ["_action": "y"])
                    Issue.record("call after a failed call succeeded")
                } catch {
                    #expect(isConnectionLoss(error), "\(error)")
                }
            }
        }

        @Test func cancelStalledCall() async throws {
            try await withFakeServer({ r, ch in
                _ = try await readRequest(r)
                try await send(ch, [0x42])  // a reply that never ends
                try await Task.sleep(for: .seconds(5))
                return 0
            }) { port in
                let ch = try await Channel(host: "127.0.0.1", port: port)
                let task = Task { try await ch.call(SCMD.request, ["_action": "x"]) }
                try await Task.sleep(for: .milliseconds(200))
                let start = ContinuousClock.now
                task.cancel()
                await #expect(throws: CancellationError.self) { try await task.value }
                #expect(ContinuousClock.now - start < .seconds(1))
            }
        }

        @Test func cutReplyLeavesNoTempFile() async throws {
            let dir = try tempDir()
            defer { try? FileManager.default.removeItem(at: dir) }
            let full = try await wire(["data": .bytes(Data(count: 1000)), "hash": "0123456789abcdef"])
            try await withFakeServer(replying(Array(full.dropLast(10)))) { port in
                let ch = try await Channel(host: "127.0.0.1", port: port)
                await #expect(throws: SprotoError.connectionClosed) {
                    try await ch.call(SCMD.request, ["_action": "download"], sink: dir)
                }
                #expect(try FileManager.default.contentsOfDirectory(atPath: dir.path) == [])
            }
        }
    }

    @Suite struct DriveTests {
        @Test func listAndNodeReadPastTheFirstThousandEntries() async throws {
            try await withFakeServer({ r, ch in
                try await acceptSession(r, ch)
                for offset in [0, 1000, 0, 1000] {
                    let req = try await readRequest(r)
                    #expect(req.body["search_criteria"]?["offset"]?.int == UInt64(offset))
                    let nodes: [PValue] = (offset..<min(offset + 1000, 1001)).map { i in
                        ["name": .string("f\(i)"), "path": .string("/test/f\(i)"), "file_id": .int(UInt64(i)),
                         "sync_id": 1, "max_id": 1, "file_type": "file"]
                    }
                    try await send(ch, try await wire(["node_list": .list(nodes)]))
                }
            }) { port in
                let d = try await Drive(cfg: testSession, viewId: 4, port: port)
                #expect(try await d.list(path: "/test").count == 1001)
                #expect(try await d.node("/test/f1000")?.name == "f1000")
            }
        }

        /// Takes 5 s: Drive waits before retrying.
        @Test func retriesOnLostConnection() async throws {
            let actions = try await withFakeServer([
                { @Sendable r, ch in
                    try await acceptSession(r, ch)
                    let req = try await readRequest(r)
                    try await send(ch, Array(try await wire(["ok": 1]).prefix(3)))  // then the server drops the connection
                    return req.body["action"]
                },
                { @Sendable r, ch in
                    try await acceptSession(r, ch)
                    let req = try await readRequest(r)
                    try await send(ch, try await wire(["ok": 2]))
                    return req.body["action"]
                },
            ]) { port in
                let d = try await Drive(cfg: testSession, viewId: 4, port: port)
                #expect(try await d.call("get_max_sync_id") == ["ok": 2])
            }
            #expect(actions == "get_max_sync_id")
        }

        @Test func refusesAliveZero() async throws {
            _ = try await withFakeServer({ r, ch in try await acceptSession(r, ch, alive: 0) }) { port in
                await #expect(throws: SprotoError.refused) { try await Drive(cfg: testSession, viewId: 4, port: port) }
            }
        }

        @Test func downloadChecksHashAndRenames() async throws {
            let dir = try tempDir()
            defer { try? FileManager.default.removeItem(at: dir) }
            let data = randomData(100_000)
            let dest = dir.appendingPathComponent("out.bin")
            _ = try await withFakeServer({ r, ch in
                try await acceptSession(r, ch)
                for hash in ["bad", md4(data)] {
                    _ = try await readRequest(r)
                    try await send(ch, try await header(SCMD.request)
                        + wire(["file": ["data": .bytes(data), "hash": .string(hash)]]))
                }
            }) { port in
                let d = try await Drive(cfg: testSession, viewId: 4, port: port)
                await #expect(throws: SprotoError.hashMismatch) { try await d.download(fileId: "1", maxId: 2, dest: dest) }
                #expect(try FileManager.default.contentsOfDirectory(atPath: dir.path) == [])
                #expect(try await d.download(fileId: "1", maxId: 2, dest: dest) == .fileRef(dest))
                #expect(try FileManager.default.contentsOfDirectory(atPath: dir.path) == ["out.bin"])
                #expect(try Data(contentsOf: dest) == data)
            }
        }
    }
}

let testSession = SessionConfig(host: "127.0.0.1", user: "u", session: "s", serverId: "sid",
                                certSha256: testCertSHA256, deviceUuid: "dev", restoreId: "r1")

/// The server side of openSession: SSL_2 -> TLS -> connect, answered with `alive`.
func acceptSession(_ r: ServerReader, _ ch: any NIOCore.Channel, alive: UInt64 = 1) async throws {
    _ = try await readRequest(r)
    try await switchToTLS(ch, reply: try await wire(["ok": 1]))
    let connect = try await readRequest(r)
    #expect(connect.header == header(SCMD.requestConnect))
    try await send(ch, try await wire(["alive": .int(alive)]))
}

/// Answers SSL_2 in plaintext, then puts TLS in front in the same event loop tick, like the NAS.
func switchToTLS(_ ch: any NIOCore.Channel, reply: [UInt8]) async throws {
    let context = try NIOSSLContext(configuration: .makeServerConfiguration(
        certificateChain: [.certificate(try NIOSSLCertificate(bytes: Array(testCertPEM.utf8), format: .pem))],
        privateKey: .privateKey(try NIOSSLPrivateKey(bytes: Array(testKeyPEM.utf8), format: .pem))))
    try await ch.eventLoop.submit {
        ch.writeAndFlush(ByteBuffer(bytes: reply), promise: nil)
        try ch.pipeline.syncOperations.addHandler(NIOSSLServerHandler(context: context), position: .first)
    }.get()
}

// Self-signed P-256 test certificate (CN=sprotokit-test), generated with /usr/bin/openssl for these tests only.
let testCertSHA256 = "72bb040e0fa19441ace3c9a40554b8a0569189c0a8df5da869349633920a8987"
let testCertPEM = """
    -----BEGIN CERTIFICATE-----
    MIIBIjCBygIJALOTXISE0cPSMAoGCCqGSM49BAMCMBkxFzAVBgNVBAMMDnNwcm90
    b2tpdC10ZXN0MCAXDTI2MTAwOTEyMzk1MFoYDzIxMjYwOTE1MTIzOTUwWjAZMRcw
    FQYDVQQDDA5zcHJvdG9raXQtdGVzdDBZMBMGByqGSM49AgEGCCqGSM49AwEHA0IA
    BF4X42zBei6RO0uYBFAwNddj+vyIg/sOwHCOXdDgO6UsQjSc7pE/gPs7IQaFyp8z
    R9BMu2EN+nllb8ZqSQH5w1wwCgYIKoZIzj0EAwIDRwAwRAIgB0+KTXs/MWxljSAQ
    vFFiVNB7+PWWvwf3CLAf+xvx+WoCIEEsyxHXC9zmcv4Wm5b4kyJh7eJFAHEVGuqZ
    EINBzCC+
    -----END CERTIFICATE-----
    """
let testKeyPEM = """
    -----BEGIN PRIVATE KEY-----
    MIGHAgEAMBMGByqGSM49AgEGCCqGSM49AwEHBG0wawIBAQQgtLZxkuKPWCyo8l3O
    mkiTeRgJd/rYWriBhyi2Naepb52hRANCAAReF+NswXoukTtLmARQMDXXY/r8iIP7
    DsBwjl3Q4DulLEI0nO6RP4D7OyEGhcqfM0fQTLthDfp5ZW/GakkB+cNc
    -----END PRIVATE KEY-----
    """
