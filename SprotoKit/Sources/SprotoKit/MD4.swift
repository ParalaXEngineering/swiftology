import CMD4
import Foundation

/// Incremental MD4, the content hash Synology Drive uses (`file_hash`).
public struct MD4: Sendable {
    private var ctx = md4_ctx()

    public init() { md4_init(&ctx) }

    public mutating func update(_ bytes: UnsafeRawBufferPointer) {
        md4_update(&ctx, bytes.baseAddress, bytes.count)
    }

    public mutating func update(_ data: Data) {
        data.withUnsafeBytes { update($0) }
    }

    /// Lowercase hex digest. Does not change the running state.
    public func finalize() -> String {
        var copy = ctx
        var digest = [UInt8](repeating: 0, count: 16)
        md4_final(&copy, &digest)
        return digest.hex
    }
}

public func md4(_ data: Data) -> String {
    var h = MD4()
    h.update(data)
    return h.finalize()
}

/// Hashes a file in 1 MiB chunks without loading it.
public func md4(fileURL: URL) throws -> String {
    let file = try FileHandle(forReadingFrom: fileURL)
    defer { try? file.close() }
    var h = MD4()
    while let chunk = try autoreleasepool(invoking: { try file.read(upToCount: chunkSize) }), !chunk.isEmpty {
        h.update(chunk)
    }
    return h.finalize()
}

extension Sequence<UInt8> {
    var hex: String { map { String(format: "%02x", $0) }.joined() }
}
