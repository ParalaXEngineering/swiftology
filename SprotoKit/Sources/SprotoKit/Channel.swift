import CryptoKit
import Foundation
import NIOCore
import NIOPosix
import NIOSSL

/// One TCP connection to Drive Server (port 6690): 8-byte header + PStream requests, STARTTLS-style TLS.
/// Calls are serialized: one request/response at a time, like the socket in sproto.py.
public actor Channel {
    public nonisolated let host: String
    private let nio: any NIOCore.Channel
    private var reader: PReader<Inbound>
    private var busy = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    public init(host: String, port: Int = drivePort) async throws {
        let pull = Pull()
        let nio = try await ClientBootstrap(group: MultiThreadedEventLoopGroup.singleton)
            .connectTimeout(.seconds(60))
            .channelOption(ChannelOptions.autoRead, value: false)  // the socket is read only when PReader asks
            .channelInitializer { $0.pipeline.addHandler(pull) }
            .connect(host: host, port: port).get()
        self.host = host
        self.nio = nio
        reader = PReader(Inbound(pull: pull, channel: nio))
    }

    deinit {
        nio.close(promise: nil)
    }

    public func close() async {
        try? await nio.close()
    }

    /// Writes the header (magic, proto version, cmd, 0) and the PStream body, streaming large bodies.
    public func send(_ cmd: UInt8, _ value: PValue) async throws {
        var out = nio.allocator.buffer(capacity: 512)
        out.writeInteger(magic)
        out.writeInteger(protoVersion)
        out.writeInteger(cmd)
        out.writeInteger(UInt16(0))
        try await value.encode(into: &out) { buf in
            try await write(buf)
            buf.clear()
        }
        try await write(out)
    }

    private func write(_ buf: ByteBuffer) async throws {
        hexdump(">>", buf)
        try await withTimeout(nio) { try await nio.writeAndFlush(buf).get() }
    }

    /// Reads one response. `sink`: directory where binary values are streamed to temp files.
    public func recv(sink: URL? = nil) async throws -> PValue {
        var parts: [PValue] = []
        while true {
            // Responses may or may not carry the 8-byte header (gist 5.3); accept both.
            var first = try await reader.u8()
            if first == 0x25 {
                let rest = try await reader.read(3)
                guard rest.readableBytesView.elementsEqual([0x52, 0x18, 0x14]) else {
                    throw SprotoError.protocolError("bad magic")
                }
                _ = try await reader.read(4)
                first = try await reader.u8()
            }
            let obj = try await reader.value(tag: first, sink: sink)
            if obj["type"]?.string == "keep_alive" { continue }
            parts.append(obj)
            if !(obj["@proto"]?["body-continue"]?.isTruthy ?? false) {
                return parts.count == 1 ? parts[0] : .list(parts)
            }
        }
    }

    /// send + recv; a response with an `error` dict throws `SprotoError.server`.
    public func call(_ cmd: UInt8, _ value: PValue, sink: URL? = nil) async throws -> PValue {
        while busy { await withCheckedContinuation { waiters.append($0) } }
        busy = true
        defer {
            busy = false
            if !waiters.isEmpty { waiters.removeFirst().resume() }
        }
        reader.tempFiles = []
        let res: PValue
        do {
            try await send(cmd, value)
            res = try await recv(sink: sink)
        } catch {
            // The byte stream is out of sync: drop the connection (the next call sees a lost connection, which
            // Drive reopens) and any temp files this reply created.
            nio.close(promise: nil)
            for url in reader.tempFiles { try? FileManager.default.removeItem(at: url) }
            throw error
        }
        if let e = res["error"], e.isTruthy {
            throw SprotoError.server(code: e["code"]?.int ?? 0, reason: e["reason"]?.string ?? "")
        }
        return res
    }

    /// Asks the server to encrypt (SSL_2), then puts TLS in front of the pipeline. The NAS cert is self-signed,
    /// so the chain is not verified; the leaf's SHA-256 is returned and, when `expectedFingerprint` is given,
    /// must match. Trust on first use is the caller's job.
    public func startTLS(expectedFingerprint: String? = nil) async throws -> String {
        _ = try await call(SCMD.ssl2, ["_action": "encrypt_channel"])
        let fingerprint = nio.eventLoop.makePromise(of: String.self)
        nio.closeFuture.whenComplete { _ in fingerprint.fail(SprotoError.connectionClosed) }
        var tls = TLSConfiguration.makeClientConfiguration()
        tls.certificateVerification = .noHostnameVerification  // replaced by the callback below
        // SNI must not carry an IP address.
        let sni = (try? SocketAddress(ipAddress: host, port: 0)) == nil ? host : nil
        let context = try NIOSSLContext(configuration: tls)
        let channel = nio
        try await channel.eventLoop.submit {
            let handler = try NIOSSLClientHandler(context: context, serverHostname: sni) { certs, verdict in
                guard let leaf = certs.first, let der = try? leaf.toDERBytes() else {
                    fingerprint.fail(SprotoError.protocolError("server sent no certificate"))
                    return verdict.succeed(.failed)
                }
                let got = SHA256.hash(data: der).hex
                if let expected = expectedFingerprint, !expected.isEmpty, expected != got {
                    fingerprint.fail(SprotoError.certificateChanged(expected: expected, got: got))
                    verdict.succeed(.failed)
                } else {
                    fingerprint.succeed(got)
                    verdict.succeed(.certificateVerified)
                }
            }
            try channel.pipeline.syncOperations.addHandler(handler, position: .first)
            channel.read()  // autoRead is off: start the handshake reads; NIOSSL keeps reading until it has data
        }.get()
        return try await withTimeout(channel) { try await fingerprint.futureResult.get() }
    }
}

/// sproto.py's 60 s socket timeout: closes the channel when `body` takes longer, and reports it as `.timeout`.
/// Task cancellation also closes the channel (futures ignore it), and is reported as `CancellationError`.
func withTimeout<T>(
    _ channel: any NIOCore.Channel, isolation: isolated (any Actor)? = #isolation, _ body: () async throws -> T
) async throws -> T {
    let start = NIODeadline.now()
    let timer = channel.eventLoop.scheduleTask(in: .seconds(60)) { channel.close(promise: nil) }
    defer { timer.cancel() }
    do {
        return try await withTaskCancellationHandler { try await body() } onCancel: { channel.close(promise: nil) }
    } catch where Task.isCancelled {
        throw CancellationError()
    } catch where NIODeadline.now() - start >= .seconds(60) {
        throw SprotoError.timeout
    }
}

/// Inbound bytes on demand. autoRead is off and the socket is read only while a `next()` waits, so a slow
/// reader leaves the bytes in the kernel and TCP holds back the server: memory stays bounded by one read
/// (a few receive buffers), whatever the body size.
final class Pull: ChannelInboundHandler, @unchecked Sendable {  // ponytail: state touched on its event loop only
    typealias InboundIn = ByteBuffer
    private var chunks = CircularBuffer<ByteBuffer>()
    private var waiter: EventLoopPromise<ByteBuffer>?
    private var end: (any Error)?

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        let chunk = unwrapInboundIn(data)
        if let w = waiter {
            waiter = nil
            w.succeed(chunk)
        } else {
            chunks.append(chunk)
        }
    }

    func channelReadComplete(context: ChannelHandlerContext) {
        if waiter != nil { context.read() }
    }

    func errorCaught(context: ChannelHandlerContext, error: any Error) {
        finish(error)
        context.close(promise: nil)
    }

    func channelInactive(context: ChannelHandlerContext) {
        finish(SprotoError.connectionClosed)
    }

    private func finish(_ error: any Error) {
        if end == nil { end = error }
        waiter?.fail(error)
        waiter = nil
    }

    /// The next chunk; call on the event loop. EOF and errors fail it, after the buffered chunks.
    /// Takes the channel rather than storing the context, which would be a retain cycle (Pull is the tail handler,
    /// so `channel.read()` is `context.read()`).
    func next(_ channel: any NIOCore.Channel) -> EventLoopFuture<ByteBuffer> {
        if let chunk = chunks.popFirst() { return channel.eventLoop.makeSucceededFuture(chunk) }
        if let end { return channel.eventLoop.makeFailedFuture(end) }
        let promise = channel.eventLoop.makePromise(of: ByteBuffer.self)
        waiter = promise
        channel.read()
        return promise.futureResult
    }
}

/// Inbound chunks, with sproto.py's 60 s socket timeout: a silent server throws `.timeout` instead of hanging.
struct Inbound: AsyncIteratorProtocol {
    let pull: Pull
    let channel: any NIOCore.Channel

    mutating func next() async throws -> ByteBuffer? {
        try await next(isolation: nil)
    }

    mutating func next(isolation actor: isolated (any Actor)?) async throws -> ByteBuffer? {
        let (pull, channel) = (pull, channel)
        let chunk = try await withTimeout(channel, isolation: actor) {
            try await channel.eventLoop.flatSubmit { pull.next(channel) }.get()
        }
        hexdump("<<", chunk)
        return chunk
    }
}

private let debug = ProcessInfo.processInfo.environment["SPROTO_DEBUG"] == "1"

/// SPROTO_DEBUG=1 dumps the first 512 bytes of each chunk to stderr.
private func hexdump(_ prefix: String, _ buf: ByteBuffer) {
    guard debug else { return }
    let bytes = Array(buf.readableBytesView.prefix(512))
    for i in stride(from: 0, to: bytes.count, by: 32) {
        let line = bytes[i..<min(i + 32, bytes.count)].map { String(format: "%02x", $0) }.joined(separator: " ")
        FileHandle.standardError.write(Data("\(prefix) \(line)\n".utf8))
    }
}
