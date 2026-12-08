import CryptoKit
import Foundation

// The DSM WebAPI, for what the Drive sync protocol refuses: restoring a removed item ("action must be invoked from
// local"). Calls are those of Drive Admin Console (docs/ai-reference/app.md, Ponytail cuts).

/// The DSM account, saved once with the device token DSM returns for it: later logins need no verification code.
nonisolated struct DSMCredentials: Codable, Equatable, Sendable {
    var user: String
    var password: String
    var deviceId: String?
}

nonisolated enum DSMError: Error, Equatable {
    /// No saved account, or DSM refused it (password changed, device token revoked): ask the user.
    case loginNeeded
    case otpRequired
    /// SYNO.API.Auth error code (400 wrong password, 404 wrong code, ...).
    case authFailed(Int)
    case api(Int)
    /// The removed item is not in the NAS listing (recycle bin emptied, or kept no longer).
    case notFound
}

/// Accepts only the certificate whose DER SHA-256 is `fingerprint`: the one the Drive login trusted (DSM serves the
/// same certificate on 5001 and 6690).
private nonisolated final class Pin: NSObject, URLSessionDelegate, Sendable {
    let fingerprint: String
    init(fingerprint: String) { self.fingerprint = fingerprint }

    func urlSession(_ session: URLSession, didReceive challenge: URLAuthenticationChallenge)
        async -> (URLSession.AuthChallengeDisposition, URLCredential?)
    {
        guard challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
              let trust = challenge.protectionSpace.serverTrust,
              let leaf = (SecTrustCopyCertificateChain(trust) as? [SecCertificate])?.first,
              SHA256.hash(data: SecCertificateCopyData(leaf) as Data).map({ String(format: "%02x", $0) }).joined()
                == fingerprint
        else { return (.cancelAuthenticationChallenge, nil) }
        return (.useCredential, URLCredential(trust: trust))
    }
}

/// One DSM session (entry.cgi, HTTPS 5001).
/// ponytail: port 5001 fixed; a DSM on another HTTPS port needs a setting.
nonisolated struct DSM: Sendable {
    let url: URL
    let http: URLSession
    private(set) var sid: String?

    init(host: String, fingerprint: String) {
        url = URL(string: "https://\(host):5001/webapi/entry.cgi")!
        http = URLSession(configuration: .ephemeral, delegate: Pin(fingerprint: fingerprint), delegateQueue: nil)
    }

    /// `params` values: strings as is, anything else JSON-encoded (as the DSM web UI sends them).
    func call(_ api: String, _ method: String, version: Int = 1, _ params: [String: Any] = [:]) async throws
        -> [String: Any]
    {
        var form = params.mapValues { v in
            v as? String ?? (try? JSONSerialization.data(withJSONObject: v, options: .fragmentsAllowed))
                .map { String(decoding: $0, as: UTF8.self) } ?? ""
        }
        (form["api"], form["method"], form["version"]) = (api, method, String(version))
        if let sid { form["_sid"] = sid }
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        var req = URLRequest(url: url, timeoutInterval: 60)
        req.httpMethod = "POST"
        req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        req.httpBody = Data(form.map { k, v in
            "\(k)=\(v.addingPercentEncoding(withAllowedCharacters: allowed) ?? "")"
        }.joined(separator: "&").utf8)
        let (data, _) = try await http.data(for: req)
        guard let res = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { throw DSMError.api(-1) }
        guard res["success"] as? Bool == true else {
            throw DSMError.api((res["error"] as? [String: Any])?["code"] as? Int ?? -1)
        }
        return res["data"] as? [String: Any] ?? [:]
    }

    /// Logs in as Drive Admin Console does. `otp`: the verification code, and DSM returns a device token for this
    /// Mac; a saved `deviceId` stands in for the code. Returns the device token, if DSM gave one.
    mutating func login(_ c: DSMCredentials, otp: String? = nil) async throws -> String? {
        var p: [String: Any] = ["account": c.user, "passwd": c.password, "session": "SynologyDrive", "format": "sid",
                                "enable_device_token": "yes", "device_name": "Swiftology"]
        if let otp { p["otp_code"] = otp }
        if let d = c.deviceId { p["device_id"] = d }
        do {
            let data = try await call("SYNO.API.Auth", "login", version: 6, p)
            sid = data["sid"] as? String
            return data["did"] as? String
        } catch DSMError.api(let code) {
            throw code == 403 ? DSMError.otpRequired : DSMError.authFailed(code)
        }
    }

    /// Ends the session and the URLSession (it keeps its delegate until invalidated).
    func logout() async {
        _ = try? await call("SYNO.API.Auth", "logout", version: 6, ["session": "SynologyDrive"])
        http.finishTasksAndInvalidate()
    }

    /// The items of the folder `nodeId` (its view path `path`), removed ones included.
    /// ponytail: one page of 5000; a bigger folder needs paging.
    func list(target: String, nodeId: Int, path: String, user: String) async throws -> [[String: Any]] {
        try await call("SYNO.SynologyDrive.Node", "list", [
            "target": target, "node_id": nodeId, "path": path, "list_removed": true,
            "ver_ctime_upper_bound": Int(Date().timeIntervalSince1970), "view_role": user,
            "sort_by": "name", "sort_direction": "ASC", "offset": 0, "limit": 5000,
        ])["items"] as? [[String: Any]] ?? []
    }

    /// Restores the removed item at `path` (view path, "/a/b.pdf") in place, from the view root down. `fileId` (the
    /// sync protocol's file_id, DSM's permanent_id) picks it among removed items of the same name. Waits for the
    /// task to end. The restored item gets a new file_id.
    func restoreRemoved(path: String, fileId: String, target: String, user: String) async throws {
        var nodeId = 1, folder = "", item: [String: Any]?
        let parts = path.split(separator: "/").map(String.init)
        for (i, name) in parts.enumerated() {
            let items = try await list(target: target, nodeId: nodeId, path: folder.isEmpty ? "/" : folder, user: user)
            let named = items.filter { $0["name"] as? String == name }
            let removed = { (i: [String: Any]) in i["is_removed"] as? Bool == true }
            item = i == parts.count - 1
                ? named.first { removed($0) && $0["permanent_id"] as? String == fileId } ?? named.first(where: removed)
                : named.first { !removed($0) } ?? named.first
            guard let item, let id = (item["node_id"] as? String).flatMap(Int.init) else { throw DSMError.notFound }
            (nodeId, folder) = (id, folder + "/" + name)
        }
        guard let item else { throw DSMError.notFound }
        let now = Int(Date().timeIntervalSince1970)
        var node: [String: Any] = ["ver_ctime_upper_bound": now]
        for k in ["node_id", "sync_id", "permanent_id", "name", "path", "file_type", "is_removed"] { node[k] = item[k] }
        _ = try await call("SYNO.SynologyDrive.Node.Restore", "start", [
            "target": target, "nodes": [node], "copy_to": "", "override": true, "decrypt": [String](),
            "include_removed": true, "view_role": user,
        ])
        do {
            while true {
                let s = try await call("SYNO.SynologyDrive.Node.Restore", "status")
                if let total = s["total"], "\(s["current"] ?? "")" == "\(total)" { break }
                try await Task.sleep(for: .seconds(1))
            }
        } catch {
            _ = try? await call("SYNO.SynologyDrive.Node.Restore", "finish")
            throw error
        }
        _ = try await call("SYNO.SynologyDrive.Node.Restore", "finish")
    }
}
