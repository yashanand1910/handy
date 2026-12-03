import Foundation

/// A machine running agentd. The token lives in the Keychain under the host's id.
struct Host: Codable, Identifiable, Hashable {
    var id = UUID()
    var name: String
    var url: String // e.g. https://handy-beam.yashanand.dev

    var token: String {
        get { Keychain.get(id.uuidString) }
        nonmutating set { Keychain.set(newValue, for: id.uuidString) }
    }
}

struct Agent: Codable, Identifiable, Hashable {
    let id: String
    let cwd: String
    let target: String?
    let title: String?
    let attach: String?
    let status: String // working | waiting | idle
    let prompt: String?
    let activity: String?
    let done: Int
    let total: Int

    var repo: String { (cwd as NSString).lastPathComponent }
    var name: String { title ?? prompt ?? repo }
}

struct Window: Codable, Hashable {
    let target, session, name, path, command: String
}

struct HostState: Codable {
    let host: String
    let sessions: [Agent]
    let windows: [Window]
    let repos: [String]
}

struct Message: Codable, Hashable {
    let role: String // user | assistant | tool
    let text: String
}

struct APIError: LocalizedError {
    let errorDescription: String?
}

struct API {
    let host: Host

    func state() async throws -> HostState { try JSONDecoder().decode(HostState.self, from: await call("/state")) }

    func messages(_ id: String) async throws -> [Message] {
        try JSONDecoder().decode([Message].self, from: await call("/sessions/\(id)/messages"))
    }

    func send(_ id: String, _ prompt: String) async throws { _ = try await call("/send", ["ID": id, "Prompt": prompt]) }

    func start(repo: String, prompt: String) async throws { _ = try await call("/new", ["Repo": repo, "Prompt": prompt]) }

    /// The app was opened: finished sessions no longer need the Live Activity.
    func seen() async throws { _ = try await call("/seen", [:]) }

    func registerPush(kind: String, token: String, label: String) async throws {
        _ = try await call("/push", ["Kind": kind, "Token": token, "Label": label])
    }

    private func call(_ path: String, _ body: [String: String]? = nil) async throws -> Data {
        guard let url = URL(string: host.url + path) else { throw APIError(errorDescription: "Bad URL \(host.url)") }
        var req = URLRequest(url: url, timeoutInterval: 60) // /new waits for nvim + avante to start
        req.setValue("Bearer \(host.token)", forHTTPHeaderField: "Authorization")
        if let body {
            req.httpMethod = "POST"
            req.httpBody = try JSONEncoder().encode(body)
        }
        let (data, resp) = try await URLSession.shared.data(for: req)
        if let http = resp as? HTTPURLResponse, http.statusCode != 200 {
            throw APIError(errorDescription: String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines))
        }
        return data
    }
}

enum Keychain {
    static func set(_ value: String, for key: String) {
        let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrAccount as String: key]
        SecItemDelete(query as CFDictionary)
        var add = query
        add[kSecValueData as String] = Data(value.utf8)
        SecItemAdd(add as CFDictionary, nil)
    }

    static func get(_ key: String) -> String {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrAccount as String: key,
            kSecReturnData as String: true,
        ]
        var out: AnyObject?
        SecItemCopyMatching(query as CFDictionary, &out)
        return (out as? Data).map { String(decoding: $0, as: UTF8.self) } ?? ""
    }
}
