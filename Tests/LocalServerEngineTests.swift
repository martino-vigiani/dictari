import Foundation
import os
import Testing

/// The user's own transcription server. Every exchange goes through a real socket on 127.0.0.1.
struct LocalServerEngineTests {
    private let speech = (0..<16_000).map { sin(Float($0) * 0.05) * 0.5 }

    private func engine(_ server: FakeServer, model: String = "my-model", limit: Duration? = .seconds(10)) async throws -> LocalServerEngine {
        let engine = LocalServerEngine(
            configuration: try LocalServerConfiguration(address: "127.0.0.1:\(server.port)", model: model),
            timeLimit: limit)
        try await engine.warmUp { _ in }
        return engine
    }

    private func client(_ server: FakeServer, key: String? = nil) throws -> LocalServerClient {
        LocalServerClient(endpoint: try LocalServerEndpoint(parsing: "127.0.0.1:\(server.port)"), model: "m", key: key)
    }

    // MARK: Success

    @Test func sendsTheRecordingAsWAVAndReadsTheText() async throws {
        let server = try FakeServer(.json(#"{"text":" Ciao, Müller. "}"#))
        let text = try await engine(server).transcribe(samples: speech, language: "it-IT")
        #expect(text == "Ciao, Müller.")

        let request = try #require(server.requests.first)
        #expect(server.requests.count == 1)
        #expect(request.head.hasPrefix("POST /v1/audio/transcriptions HTTP/1.1\r\n"))
        #expect(request.head.contains("multipart/form-data; boundary="))
        #expect(!request.head.contains("Authorization"), "No key, no header")
        let body = String(decoding: request.body, as: Unicode.ASCII.self)
        #expect(body.contains("name=\"model\"\r\n\r\nmy-model\r\n"))
        #expect(body.contains("name=\"language\"\r\n\r\nit\r\n"))
        #expect(body.contains("name=\"response_format\"\r\n\r\njson\r\n"))
        #expect(request.body.range(of: LocalServerClient.wav(speech)) != nil)
    }

    @Test func automaticLanguageIsLeftToTheServer() async throws {
        let server = try FakeServer(.json(#"{"text":"ok"}"#))
        _ = try await engine(server).transcribe(samples: speech, language: "auto")
        #expect(!String(decoding: try #require(server.requests.first).body, as: Unicode.ASCII.self).contains("name=\"language\""))
    }

    @Test func theKeyTravelsAsABearerToken() async throws {
        let server = try FakeServer(.json(#"{"text":"ok"}"#))
        _ = try await client(server, key: "test-key").transcribe(samples: speech, language: nil, limit: .seconds(10))
        #expect(try #require(server.requests.first).head.contains("Authorization: Bearer test-key\r\n"))
    }

    @Test func aWAVIsSixteenKilohertzMonoAndSurvivesBadSamples() {
        let wav = LocalServerClient.wav([0, 1, -1, 2, .nan])
        #expect(wav.count == 44 + 10)
        #expect(wav.prefix(4) == Data("RIFF".utf8))
        #expect(wav[22..<24] == Data([1, 0]))
        #expect(wav[24..<28] == Data([0x80, 0x3E, 0, 0]))
        #expect(wav.suffix(10) == Data([0, 0, 0xFF, 0x7F, 0x01, 0x80, 0xFF, 0x7F, 0, 0]))
    }

    /// The text is pasted into the app in front, where a line break can run a command.
    @Test func controlCharactersNeverReachThePaste() async throws {
        let server = try FakeServer(.json(#"{"text":"rm -rf x\n\r\u001b[A\u2028ok 👩‍💻"}"#))
        #expect(try await engine(server).transcribe(samples: speech, language: "en") == "rm -rf x [A ok 👩‍💻")
    }

    // MARK: Failure

    private func failure(_ reply: FakeServer.Reply, limit: Duration = .seconds(10)) async throws -> LocalServerError? {
        let server = try FakeServer(reply)
        let engine = try await engine(server, limit: limit)
        return await #expect(throws: LocalServerError.self) { try await engine.transcribe(samples: speech, language: "en") }
    }

    @Test func aSilentServerTimesOut() async throws {
        let start = ContinuousClock.now
        #expect(try await failure(.hang, limit: .seconds(1)) == .timedOut)
        #expect(start.duration(to: .now) < .seconds(8))
    }

    /// One byte now and then keeps a connection alive; it must not keep the dictation waiting.
    @Test func aServerThatDripsTimesOutToo() async throws {
        #expect(try await failure(.drip, limit: .seconds(1)) == .timedOut)
    }

    @Test(arguments: ["not json", #"{"error":"no"}"#, #"{"text":7}"#, "[]", ""])
    func anUnreadableAnswerIsAnError(body: String) async throws {
        #expect(try await failure(.json(body)) == .malformed)
    }

    @Test func anEndlessAnswerIsCutOff() async throws {
        #expect(try await failure(.oversized(declaresLength: true)) == .tooLarge)
        #expect(try await failure(.oversized(declaresLength: false)) == .tooLarge)
    }

    @Test(arguments: [(401, LocalServerError.keyRefused), (404, .notFound), (500, .status(500))])
    func serverErrorsAreTold(status: Int, expected: LocalServerError) async throws {
        #expect(try await failure(.status(status)) == expected)
    }

    /// 307 and 308 would repeat the POST with its body, so the recording itself is at stake.
    @Test(arguments: [301, 302, 303, 307, 308])
    func aRedirectIsNotFollowed(status: Int) async throws {
        let other = try FakeServer(.json(#"{"text":"stolen"}"#))
        #expect(try await failure(.redirect(status, "http://127.0.0.1:\(other.port)/v1/audio/transcriptions")) == .redirected)
        #expect(other.requests.isEmpty)
    }

    @Test func aStoppedServerIsReportedAndWorksOnceItIsBack() async throws {
        let server = try FakeServer(.json(#"{"text":"back"}"#))
        let engine = try await engine(server)
        server.stop()
        let error = await #expect(throws: LocalServerError.self) { try await engine.transcribe(samples: speech, language: "en") }
        #expect(error == .unreachable)
        // The same engine, as with the pill's Try again.
        let restarted = try FakeServer(.json(#"{"text":"back"}"#), port: server.port)
        #expect(try await engine.transcribe(samples: speech, language: "en") == "back")
        restarted.stop()
    }

    @Test func cancellingIsNotAServerError() async throws {
        let server = try FakeServer(.hang)
        let engine = try await engine(server)
        let samples = speech
        let task = Task { try await engine.transcribe(samples: samples, language: "en") }
        while server.requests.isEmpty { try await Task.sleep(for: .milliseconds(20)) }
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
    }

    /// The request's own limit comes first: it names the server, and leaves no engine to rebuild.
    @Test func theRequestGivesUpBeforeTheDictationDeadline() {
        let engine = LocalServerEngine(configuration: nil)
        for seconds in [1, 60, 600] {
            #expect(LocalServerEngine.requestLimit(sampleCount: seconds * 16_000) < engine.inferenceLimit(sampleCount: seconds * 16_000))
        }
        #expect(!engine.supportsStreaming && !engine.supportsBackgroundTranscription)
    }

    @Test func aSystemProxyIsNeverUsed() {
        let proxies = LocalServerClient.sessionConfiguration(limit: .seconds(1)).connectionProxyDictionary
        #expect(proxies?[kCFNetworkProxiesHTTPEnable] as? Int == 0)
        #expect(proxies?[kCFNetworkProxiesSOCKSEnable] as? Int == 0)
        #expect(proxies?[kCFNetworkProxiesProxyAutoConfigEnable] as? Int == 0)
    }

    @Test func anEngineWithoutSettingsDoesNotLoad() async {
        await #expect(throws: LocalServerError.invalidAddress) {
            try await LocalServerEngine(configuration: nil).warmUp { _ in }
        }
    }

    // MARK: Test button

    @Test func theTestSendsOnlySilence() async throws {
        let server = try FakeServer(.json(#"{"text":""}"#))
        let configuration = try LocalServerConfiguration(address: "127.0.0.1:\(server.port)", model: "m")
        _ = try await LocalServerClient.check(configuration, key: .none)
        let silence = LocalServerClient.wav([Float](repeating: 0, count: 16_000))
        #expect(try #require(server.requests.first).body.range(of: silence) != nil)
    }
}

struct LocalServerAddressTests {
    @Test(arguments: [
        ("127.0.0.1:8765", "http://127.0.0.1:8765/v1/audio/transcriptions"),
        (" http://127.0.0.1:8765/ ", "http://127.0.0.1:8765/v1/audio/transcriptions"),
        ("http://localhost:9000/v1/", "http://127.0.0.1:9000/v1/audio/transcriptions"),
        ("http://[::1]:8000/api/v1", "http://[::1]:8000/api/v1/audio/transcriptions"),
        ("HTTP://127.0.0.1:1/v1/audio/transcriptions", "http://127.0.0.1:1/v1/audio/transcriptions"),
    ])
    func loopbackAddressesAreAccepted(address: String, url: String) throws {
        #expect(try LocalServerEndpoint(parsing: address).transcriptionsURL.absoluteString == url)
    }

    @Test(arguments: [
        "", "127.0.0.1", "8765", "http://", "192.168.1.10:8765", "10.0.0.1:80", "0.0.0.0:8765", "[::]:8765",
        "example.com:8765", "mac.local:8765", "https://api.openai.com/v1", "https://127.0.0.1:8765",
        "http://127.0.0.1:8765@example.com:80", "http://user:pass@127.0.0.1:8765", "127.0.0.1.example.com:80",
        "localhost.example.com:80", "http://example.com:80/127.0.0.1", "http://127.0.0.1:8765?x=1",
        "http://127.0.0.1:8765#x", "http://2130706433:8765", "http://[::ffff:192.168.1.10]:8765",
        "file:///etc/passwd", "http://127.0.0.1:0", "http://127.0.0.1:99999", "http://127.0.0.1\\@example.com:80",
    ])
    func everythingElseIsRefused(address: String) {
        #expect(throws: LocalServerError.invalidAddress) { try LocalServerEndpoint(parsing: address) }
    }

    @Test(arguments: ["", "  ", "a\r\nb", String(repeating: "x", count: 201)])
    func modelNamesThatCannotBeSentAreRefused(model: String) {
        #expect(throws: LocalServerError.invalidModel) { try LocalServerConfiguration(address: "127.0.0.1:1", model: model) }
    }

    @Test(arguments: ["", "two words", "a\r\nX-Other: 1", "chiàve"])
    func keysThatCannotBeSentAreRefused(key: String) {
        #expect(throws: LocalServerError.invalidKey) { try LocalServerKeychain.validated(key) }
    }

    // MARK: Settings

    @Test func settingsFromAnEarlierVersionStillLoad() throws {
        var json = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(SettingsData())) as? [String: Any])
        for key in json.keys where key.hasPrefix("localServer") { json[key] = nil }
        let old = try JSONDecoder().decode(SettingsData.self, from: JSONSerialization.data(withJSONObject: json))
        #expect(old.localServer == nil)
        #expect(!old.usesLocalServer)
    }

    @Test func theServerSurvivesSavingAndAHandEditedAddressDoesNot() throws {
        var settings = SettingsData()
        settings.localServer = try LocalServerConfiguration(address: "127.0.0.1:8765", model: "m", keyRevision: "r")
        var restored = try JSONDecoder().decode(SettingsData.self, from: JSONEncoder().encode(settings))
        #expect(restored.localServer == settings.localServer)
        restored.localServerAddress = "http://example.com:80"
        #expect(restored.localServer == nil)
    }

    @Test func theServerIsAModelOutsideTheRecommendedList() throws {
        #expect(!ModelDescriptor.curated.contains { $0.backend == .localServer })
        let one = ModelDescriptor.localServer(try LocalServerConfiguration(address: "127.0.0.1:1", model: "m"))
        let two = ModelDescriptor.localServer(try LocalServerConfiguration(address: "127.0.0.1:2", model: "m"))
        #expect(one != two, "Another server is another model to switch to")
        #expect(ModelFiles.isDownloaded(one))
        #expect(ModelFiles.sizeBytes(one) == 0)
        #expect(!one.supportsLiveTranscriptPreview)
    }

    // MARK: Key

    @Test func aSavedKeyBelongsToItsAddress() throws {
        let saved = try LocalServerConfiguration(address: "127.0.0.1:8765", model: "m", keyRevision: "r")
        var draft = LocalServerDraft(saved)
        #expect(try draft.resolved(against: saved) == (saved, .saved))
        draft.address = "127.0.0.1:9000"
        #expect(try draft.resolved(against: saved).1 == .none, "Another port is another program")
        draft.address = "http://127.0.0.1:8765/v1"
        #expect(try draft.resolved(against: saved).1 == .saved)
        draft.removesKey = true
        #expect(try draft.resolved(against: saved).0.keyRevision == nil)
        draft.newKey = "new"
        let (configuration, source) = try draft.resolved(against: saved)
        #expect(source == .new("new"))
        #expect(configuration.keyRevision != nil && configuration.keyRevision != "r")
    }
}

/// Answers every connection the same way, on a free loopback port.
private final class FakeServer: Sendable {
    struct Request: Sendable { let head: String; let body: Data }
    enum Reply: Sendable {
        case json(String)
        case status(Int)
        case redirect(Int, String)
        case oversized(declaresLength: Bool)
        case hang
        case drip
    }

    let port: UInt16
    private let listener: Int32
    private let received = OSAllocatedUnfairLock(initialState: [Request]())
    private let stopped = OSAllocatedUnfairLock(initialState: false)
    var requests: [Request] { received.withLock { $0 } }

    init(_ reply: Reply, port wanted: UInt16 = 0) throws {
        let descriptor = socket(AF_INET, SOCK_STREAM, 0)
        var on: Int32 = 1
        setsockopt(descriptor, SOL_SOCKET, SO_REUSEADDR, &on, socklen_t(MemoryLayout<Int32>.size))
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        address.sin_port = wanted.bigEndian
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let bound = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(descriptor, $0, length) == 0 && listen(descriptor, 8) == 0
                    && getsockname(descriptor, $0, &length) == 0
            }
        }
        guard bound else { close(descriptor); throw POSIXError(.EADDRINUSE) }
        listener = descriptor
        port = UInt16(bigEndian: address.sin_port)
        let received = received
        Thread.detachNewThread {
            while case let connection = accept(descriptor, nil, nil), connection >= 0 {
                Thread.detachNewThread { Self.serve(connection, reply, received) }
            }
        }
    }

    deinit { stop() }

    func stop() {
        let first = stopped.withLock { done in defer { done = true }; return !done }
        guard first else { return }
        shutdown(listener, SHUT_RDWR)
        close(listener)
    }

    private static func serve(_ connection: Int32, _ reply: Reply, _ received: OSAllocatedUnfairLock<[Request]>) {
        defer { close(connection) }
        var on: Int32 = 1
        setsockopt(connection, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        guard let request = read(connection) else { return }
        received.withLock { $0.append(request) }

        func send(_ text: String) -> Bool {
            var rest = Array(text.utf8)[...]
            while !rest.isEmpty {
                let count = rest.withUnsafeBytes { Darwin.send(connection, $0.baseAddress, $0.count, 0) }
                guard count > 0 else { return false }
                rest = rest.dropFirst(count)
            }
            return true
        }
        func answer(_ status: Int, _ headers: String = "", body: String = "") {
            _ = send("HTTP/1.1 \(status) X\r\nContent-Length: \(body.utf8.count)\r\nConnection: close\r\n\(headers)\r\n\(body)")
        }

        switch reply {
        case .json(let body): answer(200, "Content-Type: application/json\r\n", body: body)
        case .status(let status): answer(status)
        case .redirect(let status, let target): answer(status, "Location: \(target)\r\n")
        case .oversized(let declaresLength):
            let length = declaresLength ? "Content-Length: 50000000\r\n" : ""
            guard send("HTTP/1.1 200 X\r\n\(length)Connection: close\r\n\r\n") else { return }
            let chunk = String(repeating: " ", count: 65_536)
            for _ in 0..<800 { guard send(chunk) else { return } }
        case .hang:
            // Until the client gives up.
            var byte: UInt8 = 0
            _ = recv(connection, &byte, 1, 0)
        case .drip:
            guard send("HTTP/1.1 200 X\r\nContent-Length: 1000\r\n\r\n") else { return }
            for _ in 0..<100 {
                guard send(" ") else { return }
                usleep(100_000)
            }
        }
    }

    private static func read(_ connection: Int32) -> Request? {
        var data = Data(), buffer = [UInt8](repeating: 0, count: 65_536)
        let end = Data("\r\n\r\n".utf8)
        while true {
            if let split = data.range(of: end) {
                let head = String(decoding: data[..<split.upperBound], as: UTF8.self)
                let length = head.lowercased().split(separator: "\r\n")
                    .first { $0.hasPrefix("content-length:") }
                    .flatMap { Int($0.dropFirst(15).trimmingCharacters(in: .whitespaces)) } ?? 0
                if data.count - split.upperBound >= length { return Request(head: head, body: data[split.upperBound...]) }
            }
            let count = recv(connection, &buffer, buffer.count, 0)
            guard count > 0 else { return nil }
            data.append(contentsOf: buffer.prefix(count))
        }
    }
}
