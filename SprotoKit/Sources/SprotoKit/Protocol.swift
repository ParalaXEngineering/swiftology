import Foundation

// Synology Drive native protocol constants, verified against Drive Server 4.0.3-17892 (see sproto.py).

let magic: UInt32 = 0x25521814
let protoVersion: UInt8 = 0x46
public let drivePort = 6690
let chunkSize = 1 << 20

/// SCMD bytes of the 8-byte request header.
public enum SCMD {
    public static let request: UInt8 = 0x01
    public static let requestConnect: UInt8 = 0x0E
    public static let auth: UInt8 = 0x12
    public static let ssl2: UInt8 = 0x16
    public static let serverInfo: UInt8 = 0x19
    public static let list: UInt8 = 0x1A
    public static let listVersion: UInt8 = 0x1C
}

/// Must equal the version of the installed client daemon, or auth fails with 0x5001 "client version too low".
public let clientVersion: PValue = ["major": 4, "minor": 0, "mini": 3, "build": 17892]
public let clientVersionString = "4.0.3-17892"

public enum SprotoError: Error, Equatable, CustomStringConvertible {
    /// The response carried an `error` dict. Known codes: 0x1008 / 0x100d OTP required, 0x6003 stale sync_id,
    /// 0x8004 repeated download request, 0x5001 client version too low.
    case server(code: UInt64, reason: String)
    case otpRequired
    case certificateChanged(expected: String, got: String)
    case connectionClosed
    /// sproto.py's 60 s socket timeout. Not a lost connection: Drive does not retry it.
    case timeout
    case refused
    case hashMismatch
    case protocolError(String)

    public var description: String {
        switch self {
        case .server(let code, let reason): "server error \(code) (0x\(String(code, radix: 16))): \(reason)"
        case .otpRequired: "server requires an OTP code"
        case .certificateChanged(let expected, let got): "certificate changed: expected \(expected), got \(got)"
        case .connectionClosed: "server closed the connection"
        case .timeout: "timed out after 60 s"
        case .refused: "server refused the connection (alive=0)"
        case .hashMismatch: "downloaded content does not match server hash"
        case .protocolError(let message): message
        }
    }
}
