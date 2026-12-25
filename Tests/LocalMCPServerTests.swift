import XCTest
import Testing

final class LocalMCPServerTests: XCTestCase {
    static let token = String(repeating: "ab", count: 32)
    private var root: URL!
    private var service: LocalMCPService!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("dictari-native-mcp-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try writeSettings(enabled: true)
        try JSONEncoder().encode([
            HistoryEntry(
                id: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!,
                date: Date(timeIntervalSinceReferenceDate: 800_000_000),
                text: "Ship Dictari on Friday",
                durationSeconds: 5,
                wordCount: 4,
                latencyMs: 220,
                appName: "Slack",
                appBundleID: "com.tinyspeck.slackmacgap",
                language: "en"
            ),
            HistoryEntry(
                id: UUID(uuidString: "00000000-0000-0000-0000-000000000002")!,
                date: Date(timeIntervalSinceReferenceDate: 799_000_000),
                text: "Errore riconoscimento",
                durationSeconds: 3,
                wordCount: 2,
                latencyMs: 300,
                appName: "Notes",
                language: "it",
                tag: "failed"
            ),
        ]).write(to: root.appendingPathComponent("history.json"), options: .atomic)
        try JSONEncoder().encode([
            VocabularyTerm(text: "Dictari", alternatives: ["Kittari"]),
        ]).write(to: root.appendingPathComponent("vocabulary.json"), options: .atomic)
        service = LocalMCPService(root: root)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    func testInitializeAndToolListExposeNativeServer() throws {
        let initialized = try request(method: "initialize", parameters: ["protocolVersion": "2025-06-18"])
        let result = try XCTUnwrap(initialized["result"] as? [String: Any])
        let info = try XCTUnwrap(result["serverInfo"] as? [String: Any])
        XCTAssertEqual(info["name"] as? String, "dictari")
        XCTAssertEqual(result["protocolVersion"] as? String, "2025-06-18")

        let listed = try request(method: "tools/list")
        let tools = try XCTUnwrap((listed["result"] as? [String: Any])?["tools"] as? [[String: Any]])
        XCTAssertEqual(tools.count, MCPToolCatalog.tools.count)
        XCTAssertEqual(Set(tools.compactMap { $0["name"] as? String }).count, 10)
    }

    func testDisabledScopesFailClosedWhileCapabilitiesRemainReadable() throws {
        try writeSettings(enabled: false)
        let capabilities = try call("get_capabilities")
        XCTAssertEqual(capabilities["enabled"] as? Bool, false)

        let response = try request(method: "tools/call", parameters: [
            "name": "search_transcripts", "arguments": [:],
        ])
        let result = try XCTUnwrap(response["result"] as? [String: Any])
        XCTAssertEqual(result["isError"] as? Bool, true)
        let message = try XCTUnwrap(toolPayload(from: result)["error"] as? String)
        XCTAssertTrue(message.localizedCaseInsensitiveContains("disabled"))
    }

    func testSearchAndStatisticsStayCompact() throws {
        let search = try call("search_transcripts", arguments: [
            "app": "Slack", "limit": 1, "snippet_chars": 4,
        ])
        XCTAssertEqual(search["total"] as? Int, 1)
        let items = try XCTUnwrap(search["items"] as? [[String: Any]])
        XCTAssertEqual(items.first?["snippet"] as? String, "Ship…")

        let statistics = try call("get_statistics")
        XCTAssertEqual(statistics["words"] as? Int, 4)
        XCTAssertEqual(statistics["failed_sessions"] as? Int, 1)
        let encoded = try JSONSerialization.data(withJSONObject: statistics)
        XCTAssertFalse(String(decoding: encoded, as: UTF8.self).contains("Ship Dictari"))
    }

    func testVocabularyProposalIsDecodableAndIdempotent() throws {
        let arguments: [String: Any] = [
            "action": "add", "word": "Martino", "reason": "Repeated correction",
            "idempotency_key": "same-request",
        ]
        let first = try call("propose_vocabulary_change", arguments: arguments)
        let second = try call("propose_vocabulary_change", arguments: arguments)
        XCTAssertEqual(first["proposal_id"] as? String, second["proposal_id"] as? String)

        let files = try FileManager.default.contentsOfDirectory(at: root.appendingPathComponent("Agent Proposals"), includingPropertiesForKeys: nil)
        XCTAssertEqual(files.filter { $0.pathExtension == "json" }.count, 1)
        let proposal = try JSONDecoder().decode(AgentVocabularyProposal.self, from: Data(contentsOf: files[0]))
        XCTAssertEqual(proposal.word, "Martino")
        XCTAssertEqual(proposal.status, "pending")
    }

    func testHTTPRouteAllowsLoopbackClientsAndRejectsBrowserOrigins() throws {
        let body = try JSONSerialization.data(withJSONObject: [
            "jsonrpc": "2.0", "id": 1, "method": "ping",
        ])
        let allowed = MCPHTTPRequest(
            method: "POST", path: "/mcp",
            headers: [
                "host": "127.0.0.1:54876", "content-type": "application/json",
                "authorization": "Bearer \(Self.token)",
            ],
            body: body
        )
        XCTAssertEqual(LocalMCPHTTP.route(allowed, service: service, port: 54_876, token: Self.token).status, 200)

        let browser = MCPHTTPRequest(
            method: "POST", path: "/mcp",
            headers: [
                "host": "127.0.0.1:54876", "content-type": "application/json",
                "origin": "https://attacker.example", "authorization": "Bearer \(Self.token)",
            ],
            body: body
        )
        XCTAssertEqual(LocalMCPHTTP.route(browser, service: service, port: 54_876, token: Self.token).status, 403)
    }

    func testHTTPRequestParserWaitsForTheWholeBody() throws {
        let body = Data("{\"jsonrpc\":\"2.0\"}".utf8)
        let header = Data("POST /mcp HTTP/1.1\r\nHost: 127.0.0.1:54876\r\nContent-Type: application/json\r\nContent-Length: \(body.count)\r\n\r\n".utf8)
        if case .incomplete = MCPHTTPRequest.parse(header + Data(body.dropLast())) {} else {
            XCTFail("A partial body must not be dispatched")
        }
        guard case let .complete(request) = MCPHTTPRequest.parse(header + body) else {
            return XCTFail("A complete request should parse")
        }
        XCTAssertEqual(request.path, "/mcp")
        XCTAssertEqual(request.body, body)
    }

    private func writeSettings(enabled: Bool) throws {
        let value: [String: Any] = [
            "mcpEnabled": enabled,
            "mcpHistoryAccess": true,
            "mcpStatisticsAccess": true,
            "mcpMediaAccess": true,
            "mcpVocabularyAccess": true,
            "mcpAllowProposals": true,
        ]
        try JSONSerialization.data(withJSONObject: value, options: [.sortedKeys])
            .write(to: root.appendingPathComponent("settings.json"), options: .atomic)
    }

    // Regression: anything but a full internet date-time was silently ignored, so "since
    // 2026-05-09" returned the whole history as if no limit had been asked for.
    func testDateLimitsAcceptPlainDatesAndRejectUnreadableOnes() throws {
        // The two entries are on 2026-04-27 (a failure) and 2026-05-09 UTC.
        XCTAssertEqual(try call("search_transcripts", arguments: ["since": "2026-05-04"])["total"] as? Int, 1)
        XCTAssertEqual(try call("search_transcripts", arguments: ["until": "2026-05-04", "status": "all"])["total"] as? Int, 1)
        XCTAssertEqual(try call("get_statistics", arguments: ["since": "2026-05-20"])["sessions"] as? Int, 0)
        XCTAssertEqual(try call("search_transcripts", arguments: ["since": "", "status": "all"])["total"] as? Int, 2)

        for value in ["last week", "2026-13-40"] {
            let response = try request(method: "tools/call", parameters: [
                "name": "search_transcripts", "arguments": ["since": value],
            ])
            let result = try XCTUnwrap(response["result"] as? [String: Any])
            XCTAssertEqual(result["isError"] as? Bool, true, value)
        }
    }

    func testDateFormats() throws {
        let rome = try XCTUnwrap(TimeZone(identifier: "Europe/Rome"))
        func span(_ string: String, in timeZone: TimeZone) -> (start: Date, end: Date)? {
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = timeZone
            return MCPArguments.parse(string, calendar: calendar)
        }
        func seconds(_ string: String, endOfDay: Bool = false) -> TimeInterval? {
            let span = span(string, in: rome)
            return (endOfDay ? span?.end : span?.start)?.timeIntervalSince1970
        }
        let noonUTC: TimeInterval = 1_780_315_200 // 2026-06-01T12:00:00Z
        XCTAssertEqual(seconds("2026-06-01T12:00:00Z"), noonUTC)
        XCTAssertEqual(try XCTUnwrap(seconds("2026-06-01T12:00:00.250Z")), noonUTC + 0.25, accuracy: 0.001)
        XCTAssertEqual(seconds("2026-06-01T14:00:00"), noonUTC)
        XCTAssertEqual(seconds("2026-06-01 14:00"), noonUTC)
        XCTAssertEqual(seconds("2026-06-01"), noonUTC - 14 * 3_600)
        XCTAssertEqual(try XCTUnwrap(seconds("2026-06-01", endOfDay: true)), noonUTC + 10 * 3_600, accuracy: 0.01)
        XCTAssertEqual(seconds("2026-06-01T12:00Z"), noonUTC)
        XCTAssertEqual(seconds("2026-06-01T14:00+02:00"), noonUTC)
        XCTAssertNil(seconds("01/06/2026"))
        XCTAssertNil(seconds("26-06-01"))

        // Midnight does not exist on this day in Cairo: clocks go from 00:00 to 01:00.
        let cairo = try XCTUnwrap(TimeZone(identifier: "Africa/Cairo"))
        let start = span("2026-04-24", in: cairo)?.start
        XCTAssertEqual(start?.timeIntervalSince1970, 1_776_981_600) // 2026-04-23T22:00:00Z
    }

    private func request(method: String, parameters: [String: Any]? = nil) throws -> [String: Any] {
        var message: [String: Any] = ["jsonrpc": "2.0", "id": 1, "method": method]
        if let parameters { message["params"] = parameters }
        let response = try XCTUnwrap(service.handle(JSONSerialization.data(withJSONObject: message)))
        return try XCTUnwrap(JSONSerialization.jsonObject(with: response) as? [String: Any])
    }

    private func call(_ name: String, arguments: [String: Any] = [:]) throws -> [String: Any] {
        let response = try request(method: "tools/call", parameters: ["name": name, "arguments": arguments])
        let result = try XCTUnwrap(response["result"] as? [String: Any])
        return try toolPayload(from: result)
    }

    private func toolPayload(from result: [String: Any]) throws -> [String: Any] {
        let content = try XCTUnwrap(result["content"] as? [[String: Any]])
        let text = try XCTUnwrap(content.first?["text"] as? String)
        return try XCTUnwrap(JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])
    }
}

/// Opens a real loopback port, one the system hands out and never Dictari's own.
final class LocalMCPListenerTests: XCTestCase {
    /// Regression: Settings said "Listening" while another program held the port, and Dictari
    /// never tried again.
    func testATakenPortIsReportedAndOpensOnceItIsFree() async throws {
        let (port, socket) = try occupiedLoopbackPort()
        let unavailable = expectation(description: "the taken port is reported")
        let listening = expectation(description: "the freed port opens")
        let server = LocalMCPServer(root: FileManager.default.temporaryDirectory, port: port)
        server.onStateChange = { $0 ? listening.fulfill() : unavailable.fulfill() }
        defer { server.stop() }

        server.start(token: "token")
        await fulfillment(of: [unavailable], timeout: 10)

        close(socket)
        server.start(token: "token")
        await fulfillment(of: [listening], timeout: 10)
    }

    /// Giving up on a connection makes its pending read fail, and that must not put it back among
    /// the open ones: after sixteen, Dictari would refuse every agent until it was restarted.
    func testAbandonedConnectionsFreeTheirPlaces() async throws {
        let (port, socket) = try occupiedLoopbackPort()
        close(socket)
        let listening = expectation(description: "listening")
        let server = LocalMCPServer(root: FileManager.default.temporaryDirectory, port: port, requestDeadline: 0.5)
        server.onStateChange = { if $0 { listening.fulfill() } }
        defer { server.stop() }
        server.start(token: "token")
        await fulfillment(of: [listening], timeout: 10)

        for _ in 0..<2 {
            // An incomplete request each, then silence.
            let idle = (0..<LocalMCPServer.maximumConnections).map { _ in connectedSocket(to: port, sending: "POST /mcp HTTP/1.1\r\n") }
            defer { idle.forEach { close($0) } }
            for descriptor in idle { XCTAssertEqual(reply(from: descriptor), "", "Given up on without an answer") }
        }
        try await Task.sleep(for: .milliseconds(300))
        let last = connectedSocket(to: port, sending: "GET /health HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\nAuthorization: Bearer token\r\n\r\n")
        defer { close(last) }
        XCTAssertTrue(reply(from: last).hasPrefix("HTTP/1.1 200"))
    }

    private func connectedSocket(to port: UInt16, sending text: String) -> Int32 {
        let descriptor = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        var on: Int32 = 1, patience = timeval(tv_sec: 10, tv_usec: 0)
        setsockopt(descriptor, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        setsockopt(descriptor, SOL_SOCKET, SO_RCVTIMEO, &patience, socklen_t(MemoryLayout<timeval>.size))
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        address.sin_port = port.bigEndian
        let result = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        XCTAssertEqual(result, 0)
        _ = text.withCString { send(descriptor, $0, strlen($0), 0) }
        return descriptor
    }

    /// Everything the server sends until it closes.
    private func reply(from descriptor: Int32) -> String {
        var bytes: [UInt8] = [], buffer = [UInt8](repeating: 0, count: 4_096)
        while case let count = recv(descriptor, &buffer, buffer.count, 0), count > 0 { bytes += buffer.prefix(count) }
        return String(decoding: bytes, as: UTF8.self)
    }

    func testRetriesSlowDownButNeverStop() {
        XCTAssertEqual((1...7).map(LocalMCPServer.retryDelay(afterFailures:)), [2, 4, 8, 16, 32, 60, 60])
        XCTAssertEqual(LocalMCPServer.retryDelay(afterFailures: 100_000), 60)
    }

    private func occupiedLoopbackPort() throws -> (port: UInt16, socket: Int32) {
        let descriptor = socket(AF_INET, SOCK_STREAM, 0)
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let bound = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(descriptor, $0, length) == 0 && listen(descriptor, 1) == 0
                    && getsockname(descriptor, $0, &length) == 0
            }
        }
        try XCTSkipUnless(bound, "no loopback port available")
        return (UInt16(bigEndian: address.sin_port), descriptor)
    }
}

struct LocalMCPHTTPRegressionTests {
    private let fixture: LocalMCPHTTPFixture

    init() throws {
        fixture = try LocalMCPHTTPFixture()
    }

    @Test("Unsupported MCP methods return 405 and advertise POST", arguments: ["GET", "DELETE", "PUT"])
    func unsupportedMCPMethodsReturn405AndAdvertisePOST(method: String) throws {
        // Regression: GET /mcp reported 404 when no notification stream was available.
        // https://modelcontextprotocol.io/specification/2025-11-25/basic/transports#listening-for-messages-from-the-server
        let request = try fixture.request(method: method, headers: ["accept": "text/event-stream"])

        let response = LocalMCPHTTP.route(request, service: fixture.service, port: fixture.port, token: fixture.token)

        #expect(response.status == 405)
        let header = String(decoding: response.encoded, as: UTF8.self).components(separatedBy: "\r\n\r\n")[0]
        let lines = header.components(separatedBy: "\r\n")
        #expect(lines.first == "HTTP/1.1 405 Method Not Allowed")
        let allow = lines.first { $0.lowercased().hasPrefix("allow:") }
        #expect(allow?.dropFirst("Allow:".count).trimmingCharacters(in: .whitespaces) == "POST")
    }

    @Test("Explicit invalid or unsupported protocol versions return 400", arguments: ["", "not-a-version", "2099-01-01"])
    func invalidProtocolVersionsAreRejected(version: String) throws {
        // Regression: the transport ignored explicit version headers and dispatched these requests.
        // https://modelcontextprotocol.io/specification/2025-11-25/basic/transports#protocol-version-header
        let request = try fixture.request(headers: ["mcp-protocol-version": version])

        let response = LocalMCPHTTP.route(request, service: fixture.service, port: fixture.port, token: fixture.token)

        #expect(response.status == 400, "An explicit invalid header must not behave like an omitted header")
    }

    @Test("An invalid protocol version cannot create a vocabulary proposal")
    func invalidProtocolVersionCannotCreateVocabularyProposal() throws {
        // Regression: rejecting a version after service dispatch would still persist a proposal.
        let folder = fixture.root.appendingPathComponent("Agent Proposals", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let request = try fixture.request(
            headers: ["mcp-protocol-version": "not-a-version"],
            rpcMethod: "tools/call",
            parameters: [
                "name": "propose_vocabulary_change",
                "arguments": [
                    "action": "add", "word": "Martino", "reason": "Repeated correction",
                    "idempotency_key": "invalid-protocol-proposal",
                ],
            ]
        )

        let response = LocalMCPHTTP.route(request, service: fixture.service, port: fixture.port, token: fixture.token)

        #expect(response.status == 400)
        let files = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
        #expect(files.filter { $0.pathExtension == "json" }.count == 0, "Protocol rejection must happen before proposal persistence")
    }

    @Test("Supported and omitted protocol versions preserve successful RPC dispatch", arguments: [
        nil, "2025-11-25", "2025-06-18", "2025-03-26", "2024-11-05",
    ] as [String?])
    func supportedOrOmittedProtocolVersionsAreAccepted(version: String?) throws {
        var headers: [String: String] = [:]
        headers["mcp-protocol-version"] = version
        let request = try fixture.request(headers: headers)

        let response = LocalMCPHTTP.route(request, service: fixture.service, port: fixture.port, token: fixture.token)

        #expect(response.status == 200)
        let message = try #require(JSONSerialization.jsonObject(with: response.body) as? [String: Any])
        #expect(message["id"] as? Int == 1)
        let result = try #require(message["result"] as? [String: Any])
        #expect(result.count == 0)
    }

    @Test("Headerless initialization negotiates compatibility and fallback versions", arguments: [
        ("2025-03-26", "2025-03-26"),
        ("2099-01-01", "2025-11-25"),
    ])
    func initializationWithoutVersionHeaderNegotiatesSupportedVersion(requested: String, expected: String) throws {
        // Regression: the HTTP compatibility version must also be accepted during initialization.
        let request = try fixture.request(rpcMethod: "initialize", parameters: ["protocolVersion": requested])

        let response = LocalMCPHTTP.route(request, service: fixture.service, port: fixture.port, token: fixture.token)

        #expect(response.status == 200)
        let message = try #require(JSONSerialization.jsonObject(with: response.body) as? [String: Any])
        let result = try #require(message["result"] as? [String: Any])
        #expect(result["protocolVersion"] as? String == expected)
    }

    @Test("Health remains available independently of the MCP version header")
    func healthRemainsAvailableWithUnrecognizedProtocolVersion() throws {
        let request = try fixture.request(method: "GET", path: "/health", headers: ["mcp-protocol-version": "not-a-version"])

        let response = LocalMCPHTTP.route(request, service: fixture.service, port: fixture.port, token: fixture.token)

        #expect(response.status == 200)
        let payload = try #require(JSONSerialization.jsonObject(with: response.body) as? [String: String])
        #expect(payload == ["status": "ok", "transport": "local-http"])
    }

    @Test("Unknown paths remain 404 independently of the MCP version header")
    func unknownPathRemainsNotFoundWithUnrecognizedProtocolVersion() throws {
        let request = try fixture.request(path: "/missing", headers: ["mcp-protocol-version": "not-a-version"])

        let response = LocalMCPHTTP.route(request, service: fixture.service, port: fixture.port, token: fixture.token)

        #expect(response.status == 404)
    }

    @Test("Missing or untrusted hosts are rejected before route selection", arguments: [
        ("POST", "/mcp", nil as String?),
        ("POST", "/mcp", "attacker.example"),
        ("GET", "/mcp", "attacker.example"),
        ("GET", "/health", "attacker.example"),
        ("GET", "/missing", "attacker.example"),
    ])
    func hostValidationPrecedesRouting(method: String, path: String, host: String?) throws {
        let request = try fixture.request(method: method, path: path, host: host, headers: ["mcp-protocol-version": "not-a-version"])

        let response = LocalMCPHTTP.route(request, service: fixture.service, port: fixture.port, token: fixture.token)

        #expect(response.status == 403)
    }

    @Test("Browser origins are rejected before route selection", arguments: [
        ("POST", "/mcp"), ("GET", "/mcp"), ("GET", "/health"), ("GET", "/missing"),
    ])
    func originValidationPrecedesRouting(method: String, path: String) throws {
        let request = try fixture.request(method: method, path: path, headers: [
            "origin": "https://attacker.example", "mcp-protocol-version": "not-a-version",
        ])

        let response = LocalMCPHTTP.route(request, service: fixture.service, port: fixture.port, token: fixture.token)

        #expect(response.status == 403)
    }

    @Test("A supported protocol version does not bypass the JSON content-type requirement")
    func supportedProtocolVersionStillRequiresJSONContentType() throws {
        let request = try fixture.request(headers: [
            "content-type": "text/plain", "mcp-protocol-version": "2025-11-25",
        ])

        let response = LocalMCPHTTP.route(request, service: fixture.service, port: fixture.port, token: fixture.token)

        #expect(response.status == 415)
    }
}

private final class LocalMCPHTTPFixture {
    // Requests are routed directly; this documented port is never opened by the tests.
    let port: UInt16 = 54_876
    let token = String(repeating: "cd", count: 32)
    let root: URL
    let service: LocalMCPService

    init() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("dictari-mcp-http-regression-" + UUID().uuidString, isDirectory: true)
        service = LocalMCPService(root: root)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let settings: [String: Bool] = [
            "mcpEnabled": true,
            "mcpHistoryAccess": true,
            "mcpStatisticsAccess": true,
            "mcpMediaAccess": true,
            "mcpVocabularyAccess": true,
            "mcpAllowProposals": true,
        ]
        try JSONEncoder().encode(settings).write(to: root.appendingPathComponent("settings.json"), options: .atomic)
    }

    deinit {
        try? FileManager.default.removeItem(at: root)
    }

    func request(
        method: String = "POST",
        path: String = "/mcp",
        host: String? = "127.0.0.1:54876",
        headers: [String: String] = [:],
        rpcMethod: String = "ping",
        parameters: [String: Any]? = nil
    ) throws -> MCPHTTPRequest {
        var requestHeaders = ["content-type": "application/json", "authorization": "Bearer \(token)"]
        requestHeaders["host"] = host
        requestHeaders.merge(headers) { _, supplied in supplied }
        var message: [String: Any] = ["jsonrpc": "2.0", "id": 1, "method": rpcMethod]
        if let parameters { message["params"] = parameters }
        return MCPHTTPRequest(
            method: method,
            path: path,
            headers: requestHeaders,
            body: method == "POST" ? try JSONSerialization.data(withJSONObject: message) : Data()
        )
    }
}
