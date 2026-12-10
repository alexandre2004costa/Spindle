import CryptoKit
import Foundation
import Security

/// Server settings. The password lives in the Keychain, everything else in UserDefaults.
struct NavidromeConfig: Sendable {
    var serverURL: String
    var username: String
    var password: String

    var isComplete: Bool { !serverURL.isEmpty && !username.isEmpty && !password.isEmpty }

    static func load() -> NavidromeConfig {
        let d = UserDefaults.standard
        return NavidromeConfig(serverURL: d.string(forKey: "navidromeURL") ?? "",
                               username: d.string(forKey: "navidromeUser") ?? "",
                               password: Keychain.read() ?? "")
    }

    func save() {
        let d = UserDefaults.standard
        d.set(serverURL, forKey: "navidromeURL")
        d.set(username, forKey: "navidromeUser")
        Keychain.write(password)
    }
}

enum Keychain {
    private static let base: [String: Any] = [
        kSecClass as String: kSecClassGenericPassword,
        kSecAttrService as String: "Spindle.Navidrome",
        kSecAttrAccount as String: "password",
    ]

    static func read() -> String? {
        var q = base
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var out: AnyObject?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess, let d = out as? Data else { return nil }
        return String(data: d, encoding: .utf8)
    }

    static func write(_ value: String) {
        SecItemDelete(base as CFDictionary)
        guard !value.isEmpty else { return }
        var q = base
        q[kSecValueData as String] = Data(value.utf8)
        SecItemAdd(q as CFDictionary, nil)
    }
}

/// Minimal Subsonic API client (Navidrome implements it).
struct NavidromeClient: Sendable {
    struct NowPlaying: Sendable {
        var id: String
        var title: String
        var artist: String
        var album: String
        var duration: Double
        var minutesAgo: Int
        var coverURL: URL?
        /// Newer Navidrome versions report these; older ones don't.
        var state: String?
        var positionMs: Double?
    }

    enum Failure: LocalizedError {
        case badURL, server(String), unreadable
        var errorDescription: String? {
            switch self {
            case .badURL: "The server address isn't a valid URL."
            case .server(let m): m
            case .unreadable: "The server's reply couldn't be read. Is this a Navidrome / Subsonic server?"
            }
        }
    }

    let config: NavidromeConfig

    private func url(_ endpoint: String, _ extra: [URLQueryItem] = []) -> URL? {
        var base = config.serverURL.trimmingCharacters(in: .whitespacesAndNewlines)
        if !base.lowercased().hasPrefix("http") { base = "http://" + base }
        while base.hasSuffix("/") { base.removeLast() }
        guard var c = URLComponents(string: base + "/rest/" + endpoint) else { return nil }
        let salt = UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(12)
        let token = Insecure.MD5.hash(data: Data((config.password + salt).utf8)).map { String(format: "%02x", $0) }.joined()
        c.queryItems = [
            .init(name: "u", value: config.username),
            .init(name: "t", value: token),
            .init(name: "s", value: String(salt)),
            .init(name: "v", value: "1.16.1"),
            .init(name: "c", value: "Spindle"),
            .init(name: "f", value: "json"),
        ] + extra
        return c.url
    }

    private func call(_ endpoint: String) async throws -> [String: Any] {
        guard let u = url(endpoint) else { throw Failure.badURL }
        var req = URLRequest(url: u)
        req.timeoutInterval = 6
        let (data, _) = try await URLSession.shared.data(for: req)
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let resp = json["subsonic-response"] as? [String: Any] else { throw Failure.unreadable }
        if resp["status"] as? String != "ok" {
            let msg = (resp["error"] as? [String: Any])?["message"] as? String ?? "The server returned an error."
            throw Failure.server(msg)
        }
        return resp
    }

    func ping() async throws { _ = try await call("ping.view") }

    /// The most recent track this user is playing, if any.
    func nowPlaying() async throws -> NowPlaying? {
        let resp = try await call("getNowPlaying.view")
        let entries = ((resp["nowPlaying"] as? [String: Any])?["entry"] as? [[String: Any]]) ?? []
        let mine = entries
            .filter { ($0["username"] as? String)?.lowercased() == config.username.lowercased() }
            .min { (($0["minutesAgo"] as? NSNumber)?.intValue ?? 0) < (($1["minutesAgo"] as? NSNumber)?.intValue ?? 0) }
        guard let e = mine, let id = e["id"] as? String else { return nil }
        let cover = (e["coverArt"] as? String).flatMap { url("getCoverArt.view", [.init(name: "id", value: $0), .init(name: "size", value: "600")]) }
        return NowPlaying(id: id,
                          title: e["title"] as? String ?? "Unknown",
                          artist: e["artist"] as? String ?? "",
                          album: e["album"] as? String ?? "",
                          duration: (e["duration"] as? NSNumber)?.doubleValue ?? 0,
                          minutesAgo: (e["minutesAgo"] as? NSNumber)?.intValue ?? 0,
                          coverURL: cover,
                          state: e["state"] as? String,
                          positionMs: (e["positionMs"] as? NSNumber)?.doubleValue)
    }
}
