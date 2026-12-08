import Foundation
import Security
import SprotoKit

/// The NAS session in one generic password item (architecture section 3): service "ParalaX-Engineering.swiftology",
/// account = host, data = SessionConfig JSON, in the keychain-access-groups entitlement's group (shared with
/// SwiftologyFinder later). An unsigned build has no such entitlement: the item then goes to the login keychain
/// without an access group, so the app still works locally.
enum Keychain {
    static let service = "ParalaX-Engineering.swiftology"
    /// The DSM account (DSMCredentials JSON), saved by the restore window's DSM login.
    static let dsmService = "ParalaX-Engineering.swiftology.dsm"

    struct Failure: Error, LocalizedError {
        let status: OSStatus
        var errorDescription: String? {
            String(localized: "Trousseau : \(SecCopyErrorMessageString(status, nil) as String? ?? String(localized: "erreur")) (\(Int(status)))")
        }
    }

    /// The first keychain-access-groups value of this process' signature, nil when unsigned.
    static let accessGroup: String? = {
        guard let task = SecTaskCreateFromSelf(nil),
              let groups = SecTaskCopyValueForEntitlement(task, "keychain-access-groups" as CFString, nil) as? [String]
        else { return nil }
        return groups.first
    }()

    nonisolated private static func query(_ service: String, accessGroup: String?) -> [CFString: Any] {
        var q: [CFString: Any] = [kSecClass: kSecClassGenericPassword, kSecAttrService: service]
        if let accessGroup {
            q[kSecAttrAccessGroup] = accessGroup
            q[kSecUseDataProtectionKeychain] = true
        }
        return q
    }

    static func encode(_ session: SessionConfig) throws -> Data { try JSONEncoder().encode(session) }
    static func decode(_ data: Data) -> SessionConfig? { try? JSONDecoder().decode(SessionConfig.self, from: data) }

    static func load() -> SessionConfig? { data(service).flatMap(decode) }

    /// Replaces any saved session (one NAS per app in v1).
    static func save(_ session: SessionConfig) throws { try setData(encode(session), account: session.host, service: service) }

    static func delete() throws {
        try delete(service)
        try delete(dsmService)
    }

    static func loadDSM() -> DSMCredentials? { data(dsmService).flatMap { try? JSONDecoder().decode(DSMCredentials.self, from: $0) } }
    static func saveDSM(_ c: DSMCredentials) throws { try setData(JSONEncoder().encode(c), account: c.user, service: dsmService) }

    private static func data(_ service: String) -> Data? {
        var q = query(service, accessGroup: accessGroup)
        q[kSecReturnData] = true
        q[kSecMatchLimit] = kSecMatchLimitOne
        var out: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess else { return nil }
        return out as? Data
    }

    /// Updates in place, so a failed save keeps the previous item.
    private static func setData(_ data: Data, account: String, service: String) throws {
        let attrs: [CFString: Any] = [kSecAttrAccount: account, kSecValueData: data]
        var status = SecItemUpdate(query(service, accessGroup: accessGroup) as CFDictionary, attrs as CFDictionary)
        if status == errSecItemNotFound {
            var q = query(service, accessGroup: accessGroup).merging(attrs) { $1 }
            q[kSecAttrAccessible] = kSecAttrAccessibleAfterFirstUnlock
            status = SecItemAdd(q as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw Failure(status: status) }
    }

    private static func delete(_ service: String) throws {
        let status = SecItemDelete(query(service, accessGroup: accessGroup) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw Failure(status: status) }
    }
}
