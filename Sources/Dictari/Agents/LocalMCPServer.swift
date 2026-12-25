import Foundation
import Network
import os
import Security

/// Native, loopback-only MCP server owned by the Dictari process.
///
/// The listener exists only while the AI-agent switches grant some access (`shouldListen`); with
/// everything off Dictari opens no socket at all, which is what "no network" means to a user. The
/// coordinator owns that decision. While listening, every request must carry the per-install
/// bearer token: loopback is shared by every process and every user session on the Mac, so the
/// Host/Origin checks alone only stop browsers. Data access stays fail-closed on top of that:
/// every tool re-reads the persisted switches before touching user content. Keeping the transport
/// native avoids shipping an interpreter or executing mutable scripts from outside the signed app
/// bundle.
final class LocalMCPServer: @unchecked Sendable {
    static let defaultPort: UInt16 = 54_876
    static let endpoint = URL(string: "http://127.0.0.1:\(defaultPort)/mcp")!

    /// Listen only when the master switch is on and at least one data scope is granted. With the
    /// master off, or no scope granted, every tool would refuse anyway, so an open port would be
    /// pure attack surface. Scope values persist while the master is off, hence the master gate.
    static func shouldListen(_ settings: SettingsData) -> Bool {
        guard settings.mcpEnabled == true else { return false }
        return [
            settings.mcpHistoryAccess, settings.mcpStatisticsAccess, settings.mcpMediaAccess,
            settings.mcpVocabularyAccess, settings.mcpAllowProposals,
        ].contains { $0 == true }
    }

    private static let log = Logger(subsystem: "com.dictari.app", category: "mcp")
    private let queue = DispatchQueue(label: "com.dictari.mcp.listener", qos: .utility)
    private let service: LocalMCPService
    private let port: UInt16
    private var listener: NWListener?
    /// Only touched on `queue`, like `listener`, so connections always see a consistent value.
    private var token = ""
    /// Open connections and the moment each one is given up on. A caller is not authenticated
    /// until its whole request has arrived, so without these bounds any process on the Mac could
    /// park connections here for as long as Dictari runs.
    private var connections: [ObjectIdentifier: (connection: NWConnection, deadline: DispatchWorkItem)] = [:]
    private let requestDeadline: TimeInterval
    static let maximumConnections = 16

    /// Told, on the server's own queue, when the port is open (true) and when it could not be
    /// opened or was lost (false). Not after `stop()`. Set it before the first `start`.
    var onStateChange: (@Sendable (Bool) -> Void)?

    /// How long to leave a port another program holds before trying it again.
    static func retryDelay(afterFailures failures: Int) -> TimeInterval {
        min(2 * pow(2, Double(max(0, min(failures, 10) - 1))), 60)
    }

    init(root: URL = AppPaths.support, port: UInt16 = defaultPort, requestDeadline: TimeInterval = 10) {
        service = LocalMCPService(root: root)
        self.port = port
        self.requestDeadline = requestDeadline
    }

    /// Takes effect on the next call, whether or not settings.json has been saved.
    func setGrantedScopes(_ scopes: Set<String>) {
        service.setGrantedScopes(scopes)
    }

    func start(token: String) {
        queue.async { [self] in
            self.token = token
            guard listener == nil else { return }
            do {
                let tcp = NWProtocolTCP.Options()
                let parameters = NWParameters(tls: nil, tcp: tcp)
                // Toggling access off and straight back on rebinds the port just cancelled.
                parameters.allowLocalEndpointReuse = true
                parameters.requiredLocalEndpoint = .hostPort(
                    host: NWEndpoint.Host("127.0.0.1"),
                    port: NWEndpoint.Port(rawValue: port)!
                )
                let listener = try NWListener(using: parameters)
                listener.stateUpdateHandler = { [weak listener] state in
                    switch state {
                    case .ready:
                        Self.log.notice("local MCP ready port=\(self.port, privacy: .public)")
                        if let listener, self.listener === listener { self.onStateChange?(true) }
                    case let .failed(error):
                        Self.log.error("local MCP failed: \(error.localizedDescription, privacy: .public)")
                        // Drop the dead listener so the next start can retry the bind
                        // instead of being short-circuited by `listener == nil`. The handler
                        // already runs on `queue`, the only place `self.listener` is touched.
                        guard let listener, self.listener === listener else { return }
                        listener.cancel()
                        self.listener = nil
                        self.onStateChange?(false)
                    default:
                        break
                    }
                }
                listener.newConnectionHandler = { [weak self] connection in
                    self?.accept(connection)
                }
                self.listener = listener
                listener.start(queue: queue)
            } catch {
                Self.log.error("could not create local MCP listener: \(error.localizedDescription, privacy: .public)")
                onStateChange?(false)
            }
        }
    }

    func stop() {
        queue.async { [self] in
            listener?.cancel()
            listener = nil
            for open in connections.values { open.connection.cancel() }
            connections.removeAll()
        }
    }

    private func accept(_ connection: NWConnection) {
        guard connections.count < Self.maximumConnections else {
            connection.cancel()
            return
        }
        connection.stateUpdateHandler = { [weak self, weak connection] state in
            guard let self, let connection else { return }
            switch state {
            case .failed, .cancelled:
                self.connections.removeValue(forKey: ObjectIdentifier(connection))?.deadline.cancel()
                connection.cancel()
            default:
                break
            }
        }
        giveUp(on: connection, after: requestDeadline)
        connection.start(queue: queue)
        receive(on: connection, buffer: Data())
    }

    private func giveUp(on connection: NWConnection, after seconds: TimeInterval) {
        let key = ObjectIdentifier(connection)
        connections[key]?.deadline.cancel()
        let deadline = DispatchWorkItem { [weak connection] in connection?.cancel() }
        connections[key] = (connection, deadline)
        queue.asyncAfter(deadline: .now() + seconds, execute: deadline)
    }

    private func receive(on connection: NWConnection, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) {
            [weak self] data, _, isComplete, error in
            guard let self else {
                connection.cancel()
                return
            }
            var next = buffer
            if let data { next.append(data) }
            if next.count > MCPHTTPRequest.maximumBytes {
                self.send(.payloadTooLarge, on: connection)
                return
            }
            switch MCPHTTPRequest.parse(next) {
            case .incomplete where !isComplete && error == nil:
                self.receive(on: connection, buffer: next)
            case let .complete(request):
                self.send(
                    LocalMCPHTTP.route(request, service: self.service, port: self.port, token: self.token),
                    on: connection
                )
            case .incomplete, .invalid:
                self.send(.badRequest, on: connection)
            }
        }
    }

    private func send(_ response: MCPHTTPResponse, on connection: NWConnection) {
        // The same bound again for a client that never reads its answer.
        giveUp(on: connection, after: requestDeadline)
        connection.send(content: response.encoded, completion: .contentProcessed { _ in
            connection.cancel()
        })
    }
}

struct MCPHTTPRequest: Sendable {
    static let maximumBytes = 1_048_576

    enum ParseResult {
        case incomplete
        case invalid
        case complete(MCPHTTPRequest)
    }

    let method: String
    let path: String
    let headers: [String: String]
    let body: Data

    static func parse(_ data: Data) -> ParseResult {
        let marker = Data("\r\n\r\n".utf8)
        guard let headerRange = data.range(of: marker) else { return .incomplete }
        guard let head = String(data: data[..<headerRange.lowerBound], encoding: .utf8) else {
            return .invalid
        }
        let lines = head.components(separatedBy: "\r\n")
        guard let requestLine = lines.first else { return .invalid }
        let parts = requestLine.split(separator: " ")
        guard parts.count == 3, parts[2].hasPrefix("HTTP/1.") else { return .invalid }

        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { return .invalid }
            let name = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            guard !name.isEmpty else { return .invalid }
            headers[name] = value
        }
        let contentLength: Int
        if let raw = headers["content-length"] {
            guard let parsed = Int(raw), parsed >= 0, parsed <= maximumBytes else { return .invalid }
            contentLength = parsed
        } else {
            contentLength = 0
        }
        let bodyStart = headerRange.upperBound
        guard data.count >= bodyStart + contentLength else { return .incomplete }
        return .complete(MCPHTTPRequest(
            method: String(parts[0]),
            path: String(parts[1]),
            headers: headers,
            body: data.subdata(in: bodyStart..<(bodyStart + contentLength))
        ))
    }
}

struct MCPHTTPResponse: Sendable {
    let status: Int
    let reason: String
    let body: Data
    var contentType = "application/json"
    var allow: String? = nil
    var wwwAuthenticate: String? = nil

    static let badRequest = MCPHTTPResponse(status: 400, reason: "Bad Request", body: Data())
    static let unauthorized = MCPHTTPResponse(
        status: 401, reason: "Unauthorized", body: Data(), wwwAuthenticate: "Bearer realm=\"dictari\""
    )
    static let forbidden = MCPHTTPResponse(status: 403, reason: "Forbidden", body: Data())
    static let notFound = MCPHTTPResponse(status: 404, reason: "Not Found", body: Data())
    static let methodNotAllowed = MCPHTTPResponse(
        status: 405, reason: "Method Not Allowed", body: Data(), allow: "POST"
    )
    static let payloadTooLarge = MCPHTTPResponse(status: 413, reason: "Payload Too Large", body: Data())
    static let unsupportedMedia = MCPHTTPResponse(status: 415, reason: "Unsupported Media Type", body: Data())
    static let accepted = MCPHTTPResponse(status: 202, reason: "Accepted", body: Data())

    var encoded: Data {
        var head = "HTTP/1.1 \(status) \(reason)\r\n"
        head += "Content-Type: \(contentType)\r\n"
        head += "Content-Length: \(body.count)\r\n"
        if let allow { head += "Allow: \(allow)\r\n" }
        if let wwwAuthenticate { head += "WWW-Authenticate: \(wwwAuthenticate)\r\n" }
        head += "Cache-Control: no-store\r\n"
        head += "Connection: close\r\n\r\n"
        return Data(head.utf8) + body
    }
}

enum LocalMCPHTTP {
    static func route(
        _ request: MCPHTTPRequest, service: LocalMCPService, port: UInt16, token: String
    ) -> MCPHTTPResponse {
        let allowedHosts = ["127.0.0.1:\(port)", "localhost:\(port)", "[::1]:\(port)"]
        guard request.headers["origin"] == nil,
              let host = request.headers["host"], allowedHosts.contains(host.lowercased()) else {
            return .forbidden
        }
        // Before any route, /health included: an unauthenticated caller should not even learn
        // which paths exist.
        guard LocalMCPToken.authorizes(request.headers["authorization"], token: token) else {
            return .unauthorized
        }
        if request.method == "GET", request.path == "/health" {
            return MCPHTTPResponse(
                status: 200,
                reason: "OK",
                body: Data("{\"status\":\"ok\",\"transport\":\"local-http\"}".utf8)
            )
        }
        guard request.path == "/mcp" else { return .notFound }
        if let version = request.headers["mcp-protocol-version"],
           !LocalMCPService.supportedProtocolVersions.contains(version) {
            return .badRequest
        }
        // Clients probe GET for an optional SSE stream; 405 means POST-only, not a missing endpoint.
        guard request.method == "POST" else { return .methodNotAllowed }
        guard request.headers["content-type"]?.lowercased().hasPrefix("application/json") == true else {
            return .unsupportedMedia
        }
        guard let body = service.handle(request.body) else { return .accepted }
        return MCPHTTPResponse(status: 200, reason: "OK", body: body)
    }
}

/// Per-install bearer token for the local MCP listener.
///
/// Stored as a 0600 file next to settings.json rather than in the Keychain. The token has to be
/// pasted in plaintext into client configs (~/.claude.json, Cursor, VS Code…), and the transcripts
/// it guards already sit as plain JSON in this same folder, so the Keychain would add nothing
/// against a same-user process — while its ACL is keyed to the code signature and would prompt
/// after unsigned or re-signed Debug builds. What the token has to stop is other user accounts
/// and sandboxed apps reaching the shared loopback port, and neither can read this file.
enum LocalMCPToken {
    static let fileName = "mcp-token"
    static let byteCount = 32

    static func loadOrCreate(in root: URL = AppPaths.support) throws -> String {
        let url = root.appendingPathComponent(fileName)
        let fm = FileManager.default
        if let data = try? Data(contentsOf: url),
           let stored = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
           isWellFormed(stored) {
            // Repair permissions a restore or a copy may have widened.
            try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
            return stored
        }
        var bytes = [UInt8](repeating: 0, count: byteCount)
        guard SecRandomCopyBytes(kSecRandomDefault, byteCount, &bytes) == errSecSuccess else {
            throw CocoaError(.fileWriteUnknown)
        }
        // Hex keeps the token inert in shells, JSON and TOML snippets alike.
        let token = bytes.map { String(format: "%02x", $0) }.joined()
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        // Created 0600 from the first byte, then swapped in, so the token is never readable by
        // anyone else, not even between a write and a later chmod.
        let temp = root.appendingPathComponent(".\(fileName)-\(UUID().uuidString)")
        guard fm.createFile(atPath: temp.path, contents: Data(token.utf8),
                            attributes: [.posixPermissions: 0o600]) else {
            throw CocoaError(.fileWriteUnknown)
        }
        do {
            if fm.fileExists(atPath: url.path) {
                // New metadata only: the default would carry a corrupt file's wider mode over.
                _ = try fm.replaceItemAt(url, withItemAt: temp, options: .usingNewMetadataOnly)
            } else {
                try fm.moveItem(at: temp, to: url)
            }
        } catch {
            try? fm.removeItem(at: temp)
            throw error
        }
        return token
    }

    static func isWellFormed(_ token: String) -> Bool {
        token.utf8.count == byteCount * 2
            && token.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    /// Accepts only `Authorization: Bearer <token>`. The comparison visits every byte whatever
    /// the mismatch position, so response timing cannot be used to recover the token piecewise.
    static func authorizes(_ header: String?, token: String) -> Bool {
        guard !token.isEmpty, let header else { return false }
        let parts = header.split(separator: " ", maxSplits: 1)
        guard parts.count == 2, parts[0].lowercased() == "bearer" else { return false }
        let presented = parts[1].trimmingCharacters(in: .whitespaces)
        return constantTimeEquals(Array(presented.utf8), Array(token.utf8))
    }

    static func constantTimeEquals(_ lhs: [UInt8], _ rhs: [UInt8]) -> Bool {
        // The length is not secret (always 64 hex characters), so exiting early on it leaks nothing.
        guard lhs.count == rhs.count else { return false }
        var difference: UInt8 = 0
        for index in lhs.indices { difference |= lhs[index] ^ rhs[index] }
        return difference == 0
    }
}
