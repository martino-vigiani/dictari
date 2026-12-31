// LocalServer.swift
// Dictari — where the user's own transcription server is, and the key it may ask for.

import Foundation
import Security

/// The address of a transcription server on this Mac. It can only be made by `init(parsing:)`,
/// so a value of this type never points anywhere else, whatever settings.json says.
///
/// The host is one of two literal addresses, never a name: a name goes through DNS or
/// /etc/hosts, and either could send the recording to another computer.
struct LocalServerEndpoint: Equatable, Sendable {
    private enum Host: String {
        case v4 = "127.0.0.1"
        case v6 = "[::1]"
    }

    /// `http://127.0.0.1:8765`: what the key belongs to.
    let origin: String
    let transcriptionsURL: URL

    /// Accepts what people copy from a server's documentation: with or without `http://`, `/v1` or
    /// the whole path. "localhost" is read as 127.0.0.1 and never looked up.
    init(parsing address: String) throws {
        let trimmed = address.trimmingCharacters(in: .whitespacesAndNewlines)
        let text = trimmed.contains("://") ? trimmed : "http://" + trimmed
        guard let parts = URLComponents(string: text), parts.scheme?.lowercased() == "http",
              parts.user == nil, parts.password == nil, parts.query == nil, parts.fragment == nil,
              let port = parts.port, (1...65_535).contains(port)
        else { throw LocalServerError.invalidAddress }

        let host: Host
        switch parts.host?.lowercased() {
        case "127.0.0.1", "localhost": host = .v4
        case "::1", "[::1]": host = .v6
        default: throw LocalServerError.invalidAddress
        }

        var path = parts.percentEncodedPath
        while path.hasSuffix("/") { path.removeLast() }
        if path.isEmpty { path = "/v1" }
        if !path.hasSuffix("/audio/transcriptions") { path += "/audio/transcriptions" }

        // Built from the checked pieces, not from the text that was typed.
        origin = "http://\(host.rawValue):\(port)"
        guard let url = URL(string: origin + path) else { throw LocalServerError.invalidAddress }
        transcriptionsURL = url
    }
}

/// Everything needed to talk to the server, except the key itself.
struct LocalServerConfiguration: Equatable, Sendable {
    /// As the user wrote it, for the settings field.
    let address: String
    let endpoint: LocalServerEndpoint
    let model: String
    /// Changes every time a key is saved, so that a new key counts as a new configuration. Nil
    /// means no key, and then the Keychain is never opened.
    let keyRevision: String?

    init(address: String, model: String, keyRevision: String? = nil) throws {
        endpoint = try LocalServerEndpoint(parsing: address)
        self.address = address.trimmingCharacters(in: .whitespacesAndNewlines)
        let name = model.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, name.count <= 200,
              !name.unicodeScalars.contains(where: LocalServerClient.isControl)
        else { throw LocalServerError.invalidModel }
        self.model = name
        self.keyRevision = keyRevision
    }
}

/// What the settings form holds before anything is tried or saved.
struct LocalServerDraft: Equatable, Sendable {
    var address = ""
    var model = ""
    /// Typed just now; empty leaves the saved key, if any, as it is.
    var newKey = ""
    var removesKey = false

    enum KeySource: Equatable, Sendable {
        case none
        case saved
        case new(String)
    }

    init(_ saved: LocalServerConfiguration? = nil) {
        address = saved?.address ?? ""
        model = saved?.model ?? ""
    }

    /// Whether the key saved for `saved` would be sent to the address in the form: only when it is
    /// the same address.
    func keepsKey(of saved: LocalServerConfiguration?) -> Bool {
        guard !removesKey, let saved, saved.keyRevision != nil,
              let endpoint = try? LocalServerEndpoint(parsing: address) else { return false }
        return endpoint.origin == saved.endpoint.origin
    }

    func resolved(against saved: LocalServerConfiguration?) throws -> (LocalServerConfiguration, KeySource) {
        if !newKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let key = try LocalServerKeychain.validated(newKey)
            return (try LocalServerConfiguration(address: address, model: model, keyRevision: UUID().uuidString), .new(key))
        }
        let keeps = keepsKey(of: saved)
        return (try LocalServerConfiguration(address: address, model: model, keyRevision: keeps ? saved?.keyRevision : nil),
                keeps ? .saved : .none)
    }
}

/// Shown in the pill, in History and in Settings. No case carries text from the server: it is
/// another program's text, and could be anything.
enum LocalServerError: LocalizedError, Equatable {
    case invalidAddress
    case invalidModel
    case invalidKey
    case keychain
    case unreachable
    case timedOut
    case redirected
    case keyRefused
    case notFound
    case status(Int)
    case tooLarge
    case malformed

    var errorDescription: String? {
        switch self {
        case .invalidAddress:
            return String(localized: "Use an address on this Mac with its port, such as 127.0.0.1:8765", comment: "Local server error")
        case .invalidModel:
            return String(localized: "Enter the model name the server expects", comment: "Local server error")
        case .invalidKey:
            return String(localized: "The key contains characters that cannot be sent", comment: "Local server error")
        case .keychain:
            return String(localized: "The Keychain did not give access to the server key", comment: "Local server error")
        case .unreachable:
            return String(localized: "The local server is not answering", comment: "Local server error; also shown in the pill, keep it short")
        case .timedOut:
            return String(localized: "The local server took too long", comment: "Local server error; also shown in the pill, keep it short")
        case .redirected:
            return String(localized: "The local server pointed to another address. Dictari did not follow it.", comment: "Local server error: an HTTP redirect was refused")
        case .keyRefused:
            return String(localized: "The local server refused the key", comment: "Local server error; also shown in the pill, keep it short")
        case .notFound:
            return String(localized: "The local server does not know this path or model", comment: "Local server error; path is the end of the web address")
        case .status(let code):
            return String(localized: "The local server answered with error \(String(code))", comment: "Local server error; the argument is an HTTP status code")
        case .tooLarge:
            return String(localized: "The local server sent too much data", comment: "Local server error")
        case .malformed:
            return String(localized: "The local server sent an answer Dictari cannot read", comment: "Local server error")
        }
    }
}

/// The optional key, in the login Keychain. One item per address: a key saved for one program is
/// never sent to another that listens on a different port.
enum LocalServerKeychain {
    static let service = "com.subralabs.Dictari.local-server"

    static func validated(_ key: String) throws -> String {
        let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
        // It travels in a header: a line break in it could add another one.
        guard !trimmed.isEmpty, trimmed.utf8.count <= 4_096, trimmed.utf8.allSatisfy({ (33...126).contains($0) })
        else { throw LocalServerError.invalidKey }
        return trimmed
    }

    static func save(_ key: String, for endpoint: LocalServerEndpoint, service: String = service) throws {
        let query = item(endpoint, service)
        let data = [kSecValueData: Data(key.utf8)] as [CFString: Any]
        var status = SecItemUpdate(query as CFDictionary, data as CFDictionary)
        if status == errSecItemNotFound {
            status = SecItemAdd(query.merging(data) { $1 } as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw LocalServerError.keychain }
    }

    static func read(for endpoint: LocalServerEndpoint, service: String = service) throws -> String {
        var query = item(endpoint, service)
        query[kSecReturnData] = true
        var result: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data, let key = String(data: data, encoding: .utf8)
        else { throw LocalServerError.keychain }
        return try validated(key)
    }

    static func delete(for endpoint: LocalServerEndpoint, service: String = service) {
        SecItemDelete(item(endpoint, service) as CFDictionary)
    }

    private static func item(_ endpoint: LocalServerEndpoint, _ service: String) -> [CFString: Any] {
        [kSecClass: kSecClassGenericPassword, kSecAttrService: service, kSecAttrAccount: endpoint.origin]
    }
}
