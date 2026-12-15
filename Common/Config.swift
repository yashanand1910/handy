import Foundation
import Security

/// The machines you've paired, each with its agentd token, kept in the keychain the app
/// shares with its widgets and notification extension. A pairing also vouches for its
/// siblings: when it's a tunnel (handy-<name>.<domain>), every handy-*.<domain> gets its token,
/// which is how one pairing finds all your machines. The token goes nowhere else, whatever a
/// machine list or a notification says.
enum Config {
    struct Pairing: Codable, Hashable {
        var url: String // https://…, where the app reached agentd
        var token: String
    }

    static var pairings: [Pairing] {
        if let cached { return cached }
        var list = (try? JSONDecoder().decode([Pairing].self, from: Keychain.read() ?? Data())) ?? []
        // Builds before pairing had the token and machines built in: keep them
        if list.isEmpty, let token = Bundle.main.object(forInfoDictionaryKey: "HandyToken") as? String, !token.isEmpty {
            let seeds = (Bundle.main.object(forInfoDictionaryKey: "HandySeeds") as? String ?? "").split(separator: " ")
            list = seeds.map { Pairing(url: String($0), token: token) }
            save(list)
        }
        persisted = Keychain.read() != nil
        // Pairings from before they synced: once, so the iPad gets the iPhone's (and back)
        if persisted, !list.isEmpty, !UserDefaults.standard.bool(forKey: "pairingsSynced") {
            save(list)
            UserDefaults.standard.set(true, forKey: "pairingsSynced")
        }
        cached = list
        return list
    }
    nonisolated(unsafe) private static var cached: [Pairing]?
    /// The pairings are in the keychain (agentd logs it in the User-Agent: the check that the
    /// built-in token can leave the app)
    nonisolated(unsafe) private(set) static var persisted = false

    static var seeds: [String] { pairings.map(\.url) }

    /// The app transaction Apple signed for this install (AppProof sets it): sent with push
    /// registrations, so the push relay knows agentd's pushes are for the real app.
    nonisolated(unsafe) static var proof: String?

    static func pair(url: String, token: String) {
        let url = url.trimmingCharacters(in: CharacterSet(charactersIn: "/ "))
        save(pairings.filter { $0.url != url } + [Pairing(url: url, token: token)])
    }

    static func unpair(url: String) { save(pairings.filter { $0.url != url }) }

    private static func save(_ list: [Pairing]) {
        cached = list
        Keychain.write(try! JSONEncoder().encode(list))
    }

    /// The token for a URL: its pairing's, or a tunnel sibling's. nil: not one of your machines.
    static func token(for url: URL) -> String? {
        guard url.scheme == "https", let host = url.host() else { return nil }
        for p in pairings {
            guard let ph = URL(string: p.url)?.host() else { continue }
            if ph == host { return p.token }
            if ph.hasPrefix("handy-"), host.hasPrefix("handy-"), parent(ph) == parent(host) { return p.token }
        }
        return nil
    }

    private static func parent(_ host: String) -> Substring? { host.split(separator: ".", maxSplits: 1).last }
}

/// One keychain item, in the access group the app and its extensions share.
enum Keychain {
    private static let base: [String: Any] = {
        var q: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                kSecAttrService as String: "dev.yashanand.handy",
                                kSecAttrAccount as String: "pairings"]
        // <team>.dev.yashanand.handy.shared, signed into the app and both extensions. Builds
        // without a team (the simulator's) keep it to the app.
        if let team = Bundle.main.object(forInfoDictionaryKey: "HandyTeam") as? String, !team.isEmpty {
            q[kSecAttrAccessGroup as String] = team + ".dev.yashanand.handy.shared"
        }
        return q
    }()

    static func read() -> Data? {
        var q = base
        q[kSecAttrSynchronizable as String] = kSecAttrSynchronizableAny
        q[kSecReturnData as String] = true
        var out: AnyObject?
        return SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess ? out as? Data : nil
    }

    /// Synced through iCloud Keychain: pair on one device, and your others have it too
    static func write(_ data: Data) {
        SecItemDelete(base.merging([kSecAttrSynchronizable as String: kSecAttrSynchronizableAny]) { $1 } as CFDictionary)
        SecItemAdd(base.merging([kSecValueData as String: data,
                                 kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlock,
                                 kSecAttrSynchronizable as String: true]) { $1 } as CFDictionary, nil)
    }
}
