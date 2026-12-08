import Foundation
import NIOCore

/// A PStream value. Dict keys keep their order, as on the wire.
public enum PValue: Sendable, Equatable {
    case null
    case int(UInt64)
    case bool(Bool)            // sent as int 0/1; never decoded
    case string(String)
    case bytes(Data)
    case fileRef(URL)          // a local file sent or received as binary (0x30), streamed in chunks
    case list([PValue])
    case dict([Field])

    public struct Field: Sendable, Equatable {
        public var key: String
        public var value: PValue
        public init(key: String, value: PValue) {
            self.key = key
            self.value = value
        }
    }
}

extension PValue {
    /// Dict lookup; nil for a missing key or a non-dict. Setting replaces in place or appends, like a Python dict.
    public subscript(key: String) -> PValue? {
        get {
            guard case .dict(let fields) = self else { return nil }
            return fields.first { $0.key == key }?.value
        }
        set {
            guard case .dict(var fields) = self else { return }
            if let i = fields.firstIndex(where: { $0.key == key }) {
                if let newValue { fields[i].value = newValue } else { fields.remove(at: i) }
            } else if let newValue {
                fields.append(Field(key: key, value: newValue))
            }
            self = .dict(fields)
        }
    }

    public var int: UInt64? {
        switch self {
        case .int(let v): v
        case .bool(let b): b ? 1 : 0
        default: nil
        }
    }

    public var string: String? {
        if case .string(let s) = self { s } else { nil }
    }

    public var list: [PValue]? {
        if case .list(let l) = self { l } else { nil }
    }

    /// Python truthiness, used where sproto.py tests `if value`.
    public var isTruthy: Bool {
        switch self {
        case .null: false
        case .int(let v): v != 0
        case .bool(let b): b
        case .string(let s): !s.isEmpty
        case .bytes(let d): !d.isEmpty
        case .fileRef: true
        case .list(let l): !l.isEmpty
        case .dict(let d): !d.isEmpty
        }
    }
}

extension PValue: ExpressibleByNilLiteral, ExpressibleByIntegerLiteral, ExpressibleByBooleanLiteral,
    ExpressibleByStringLiteral, ExpressibleByArrayLiteral, ExpressibleByDictionaryLiteral
{
    public init(nilLiteral: ()) { self = .null }
    public init(integerLiteral value: UInt64) { self = .int(value) }
    public init(booleanLiteral value: Bool) { self = .bool(value) }
    public init(stringLiteral value: String) { self = .string(value) }
    public init(arrayLiteral elements: PValue...) { self = .list(elements) }
    public init(dictionaryLiteral elements: (String, PValue)...) {
        self = .dict(elements.map { Field(key: $0.0, value: $0.1) })
    }
}

// MARK: - Encoder

extension PValue {
    /// Appends the wire form to `out`. `flush` is called whenever `out` holds a chunk (1 MiB) or more, so
    /// large bytes and files go out in pieces; it must leave `out` empty (or keep it, to collect everything).
    public func encode(
        into out: inout ByteBuffer,
        isolation: isolated (any Actor)? = #isolation,
        flush: (inout ByteBuffer) async throws -> Void
    ) async throws {
        switch self {
        case .null:
            out.writeBytes([0x00, 0x00])
        case .bool(let b):
            try await PValue.int(b ? 1 : 0).encode(into: &out, flush: flush)
        case .int(let v):
            let size = v < 1 << 8 ? 1 : v < 1 << 16 ? 2 : v < 1 << 32 ? 4 : 8
            out.writeBytes([0x01, UInt8(size)])
            for i in (0..<size).reversed() { out.writeInteger(UInt8(truncatingIfNeeded: v >> (8 * i))) }
        case .string(let s):
            let bytes = Array(s.utf8)
            guard bytes.count <= UInt16.max else { throw SprotoError.protocolError("string too long for PStream") }
            out.writeInteger(UInt8(0x10))
            out.writeInteger(UInt16(bytes.count))
            out.writeBytes(bytes)
        case .bytes(let d):
            out.writeInteger(UInt8(0x30))
            out.writeInteger(UInt64(d.count))
            out.writeBytes(d)
            if out.readableBytes >= chunkSize { try await flush(&out) }
        case .fileRef(let url):
            let file = try FileHandle(forReadingFrom: url)
            defer { try? file.close() }
            let size = try file.seekToEnd()
            try file.seek(toOffset: 0)
            out.writeInteger(UInt8(0x30))
            out.writeInteger(size)
            // Send exactly the announced size: a file that grows while being sent must not corrupt the stream.
            var left = size
            while left > 0 {
                let want = Int(min(left, UInt64(chunkSize)))
                guard let chunk = try autoreleasepool(invoking: { try file.read(upToCount: want) }), !chunk.isEmpty
                else { throw SprotoError.protocolError("\(url.path) shrank while being sent") }
                out.writeBytes(chunk)
                left -= UInt64(chunk.count)
                if out.readableBytes >= chunkSize { try await flush(&out) }
            }
        case .list(let items):
            out.writeInteger(UInt8(0x41))
            for item in items { try await item.encode(into: &out, flush: flush) }
            out.writeInteger(UInt8(0x40))
        case .dict(let fields):
            out.writeInteger(UInt8(0x42))
            for f in fields {
                // Keys starting with "_" lose the underscore on the wire (gist 3.2).
                let key = f.key.hasPrefix("_") ? String(f.key.dropFirst()) : f.key
                try await PValue.string(key).encode(into: &out, flush: flush)
                try await f.value.encode(into: &out, flush: flush)
            }
            out.writeInteger(UInt8(0x40))
        }
    }

    /// The whole wire form in memory.
    public func encoded() async throws -> ByteBuffer {
        var out = ByteBuffer()
        try await encode(into: &out) { _ in }
        return out
    }

    /// Decodes one value held in memory.
    public static func decode(_ bytes: some Sequence<UInt8>, sink: URL? = nil) async throws -> PValue {
        let (stream, cont) = AsyncStream<ByteBuffer>.makeStream()
        cont.yield(ByteBuffer(bytes: bytes))
        cont.finish()
        return try await PReader(stream.makeAsyncIterator()).value(sink: sink)
    }
}

// MARK: - Decoder

/// Pull reader over an inbound byte stream: `read(n)` awaits exactly n bytes and buffers only what it needs.
public final class PReader<Source: AsyncIteratorProtocol> where Source.Element == ByteBuffer {
    var source: Source
    var buffer = ByteBuffer()
    /// Temp files created for binary values, so a failed reply can remove them (see Channel.call).
    var tempFiles: [URL] = []

    public init(_ source: Source) { self.source = source }

    public func read(_ n: Int, isolation: isolated (any Actor)? = #isolation) async throws -> ByteBuffer {
        while buffer.readableBytes < n {
            guard var chunk = try await source.next(isolation: isolation) else { throw SprotoError.connectionClosed }
            buffer.discardReadBytes()  // keeps memory bounded while streaming
            buffer.writeBuffer(&chunk)
        }
        return buffer.readSlice(length: n)!
    }

    func u8(isolation: isolated (any Actor)? = #isolation) async throws -> UInt8 {
        var b = try await read(1)
        return b.readInteger()!
    }

    /// Decodes one value. `tag` is the already-read tag byte, if any. With a `sink` directory, binary values
    /// are streamed to a temp file there and returned as `.fileRef`.
    public func value(
        tag: UInt8? = nil, depth: Int = 0, sink: URL? = nil, isolation: isolated (any Actor)? = #isolation
    ) async throws -> PValue {
        if depth > 256 { throw SprotoError.protocolError("nesting too deep") }
        let tag = if let tag { tag } else { try await u8() }
        switch tag {
        case 0x00:
            _ = try await read(1)
            return .null
        case 0x01:
            let size = Int(try await u8())
            var v: UInt64 = 0
            for b in try await read(size).readableBytesView {
                guard v >> 56 == 0 else { throw SprotoError.protocolError("integer wider than 64 bits") }
                v = v << 8 | UInt64(b)
            }
            return .int(v)
        case 0x10:
            var len = try await read(2)
            let s = try await read(Int(len.readInteger(as: UInt16.self)!))
            return .string(String(decoding: s.readableBytesView, as: UTF8.self))
        case 0x30:
            var len = try await read(8)
            guard let size = Int(exactly: len.readInteger(as: UInt64.self)!) else {
                throw SprotoError.protocolError("binary too large")
            }
            guard let sink else { return .bytes(Data(try await read(size).readableBytesView)) }
            let url = sink.appendingPathComponent(".relais-\(UUID().uuidString)")
            guard FileManager.default.createFile(atPath: url.path, contents: nil) else {
                throw CocoaError(.fileWriteUnknown, userInfo: [NSFilePathErrorKey: url.path])
            }
            tempFiles.append(url)
            let file = try FileHandle(forWritingTo: url)
            do {
                var left = size
                while left > 0 {
                    let chunk = try await read(min(left, chunkSize))
                    try chunk.withUnsafeReadableBytes { try file.write(contentsOf: $0) }
                    left -= chunk.readableBytes
                }
                try file.close()
            } catch {
                try? file.close()
                try? FileManager.default.removeItem(at: url)
                throw error
            }
            return .fileRef(url)
        case 0x41:
            var out: [PValue] = []
            while case let t = try await u8(), t != 0x40 {
                out.append(try await value(tag: t, depth: depth + 1, sink: sink))
            }
            return .list(out)
        case 0x42, 0x43:
            var out = PValue.dict([])
            while case let t = try await u8(), t != 0x40 {
                let key = try await value(tag: t, depth: depth + 1, sink: sink)
                let val = try await value(depth: depth + 1, sink: sink)
                switch key {
                case .string(let s): out[s] = val
                case .int(let i): out[String(i)] = val  // not seen in practice; keep the entry rather than fail
                default: throw SprotoError.protocolError("unsupported dict key \(key)")
                }
            }
            return out
        default:
            throw SprotoError.protocolError("unknown PStream tag 0x\(String(format: "%02x", tag))")
        }
    }
}
