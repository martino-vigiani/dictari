// LocalServerEngine.swift
// Dictari — TranscriptionEngine backed by a server the user runs on this Mac.
//
// The other engines load only files pinned in ModelIntegrityManifest.json. This is the way to use
// any other model without weakening that: the model's files and format stay in the server's
// process, and Dictari only sends audio to a loopback address and reads text back, with the
// request OpenAI's `POST /v1/audio/transcriptions` defined and most local servers copy.
//
// The server is not trusted. It cannot send the audio elsewhere through Dictari (literal loopback
// address, no redirects, no proxy), hang it (deadline), fill its memory (size limit), or press
// Return in the app in front (`plainText`). What it does with the audio is out of Dictari's hands,
// and Settings says so.

import Foundation

final actor LocalServerEngine: TranscriptionEngine {
    private let configuration: LocalServerConfiguration?
    private let timeLimit: Duration?

    /// Set once in `warmUp`, under the same invariant as `WhisperKitEngine.pipe`: the coordinator
    /// calls `transcribe` only after the warm-up, and builds a new engine for every change.
    private nonisolated(unsafe) var client: LocalServerClient?

    /// `timeLimit` replaces the limit that grows with the recording; only tests pass it.
    init(configuration: LocalServerConfiguration?, timeLimit: Duration? = nil) {
        self.configuration = configuration
        self.timeLimit = timeLimit
    }

    /// Reads the settings and the key, and does not contact the server. It may well start after
    /// Dictari does; an engine that failed here would refuse dictations until the user pressed
    /// Retry. A server that is down is reported by the dictation, whose recording is kept.
    func warmUp(progress: @escaping @Sendable (Double) -> Void) async throws {
        guard client == nil else { return }
        guard let configuration else { throw LocalServerError.invalidAddress }
        let key = try configuration.keyRevision.map { _ in try LocalServerKeychain.read(for: configuration.endpoint) }
        client = LocalServerClient(endpoint: configuration.endpoint, model: configuration.model, key: key)
        progress(1)
    }

    nonisolated func transcribe(samples: [Float], language: String) async throws -> String {
        guard let client else { throw TranscriptionError.notReady }
        guard !samples.isEmpty else { return "" }
        return try await client.transcribe(
            samples: samples,
            language: SpokenLanguages.isAuto(language) ? nil : SpokenLanguages.baseCode(language),
            limit: timeLimit ?? Self.requestLimit(sampleCount: samples.count)
        )
    }

    func currentModelName() async -> String { configuration?.model ?? "" }

    /// The same floor as the other engines, so a mis-tap is treated alike with every model.
    nonisolated var minimumSamples: Int { BackgroundTranscriptionSession.minimumDecodeSamples }

    /// Generous, because the first request often makes the server load its model, and because
    /// the model may run on the CPU, about as slowly as the user spoke.
    static func requestLimit(sampleCount: Int) -> Duration { .seconds(60 + sampleCount / 16_000) }

    /// A little after the request's own limit: that one says it was the server, and it leaves
    /// nothing running that would need a new engine.
    nonisolated func inferenceLimit(sampleCount: Int) -> Duration {
        Self.requestLimit(sampleCount: sampleCount) + .seconds(5)
    }
}

/// One request per call, each in a session of its own: nothing is cached, stored or shared.
struct LocalServerClient: Sendable {
    let endpoint: LocalServerEndpoint
    let model: String
    let key: String?

    /// Ten minutes of speech are about 10 KB of text.
    static let maximumResponseBytes = 1 << 20

    func transcribe(samples: [Float], language: String?, limit: Duration) async throws -> String {
        let boundary = "dictari-" + UUID().uuidString
        var request = URLRequest(url: endpoint.transcriptionsURL)
        request.httpMethod = "POST"
        request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if let key { request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization") }
        request.httpBody = Self.body(samples: samples, model: model, language: language, boundary: boundary)

        let session = URLSession(configuration: Self.sessionConfiguration(limit: limit),
                                 delegate: RefuseRedirects(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        do {
            let (bytes, response) = try await session.bytes(for: request)
            guard let response = response as? HTTPURLResponse else { throw LocalServerError.malformed }
            switch response.statusCode {
            case 200..<300: break
            case 300..<400: throw LocalServerError.redirected
            case 401, 403: throw LocalServerError.keyRefused
            case 404: throw LocalServerError.notFound
            default: throw LocalServerError.status(response.statusCode)
            }
            guard response.expectedContentLength <= Self.maximumResponseBytes else { throw LocalServerError.tooLarge }
            var data = Data()
            for try await byte in bytes {
                guard data.count < Self.maximumResponseBytes else { throw LocalServerError.tooLarge }
                data.append(byte)
            }
            guard let answer = try? JSONDecoder().decode(Answer.self, from: data) else { throw LocalServerError.malformed }
            return Self.plainText(answer.text)
        } catch let error as LocalServerError {
            throw error
        } catch {
            if Task.isCancelled || error is CancellationError { throw CancellationError() }
            throw (error as? URLError)?.code == .timedOut ? LocalServerError.timedOut : LocalServerError.unreachable
        }
    }

    private struct Answer: Decodable { let text: String }

    static func sessionConfiguration(limit: Duration) -> URLSessionConfiguration {
        let configuration = URLSessionConfiguration.ephemeral
        let seconds = Double(limit.components.seconds) + Double(limit.components.attoseconds) / 1e18
        // The first counts silence between two packets, the second the whole exchange: a server
        // that sends a byte now and then never trips the first.
        configuration.timeoutIntervalForRequest = seconds
        configuration.timeoutIntervalForResource = seconds
        // Without this a proxy set for the whole Mac could receive the recording, even though the
        // address is a loopback one.
        configuration.connectionProxyDictionary = [
            kCFNetworkProxiesHTTPEnable: 0, kCFNetworkProxiesHTTPSEnable: 0, kCFNetworkProxiesSOCKSEnable: 0,
            kCFNetworkProxiesProxyAutoConfigEnable: 0, kCFNetworkProxiesProxyAutoDiscoveryEnable: 0,
        ]
        configuration.urlCache = nil
        configuration.httpCookieStorage = nil
        configuration.urlCredentialStorage = nil
        configuration.waitsForConnectivity = false
        return configuration
    }

    /// Dictari pastes this into whatever is in front. A line break would run a command in a
    /// terminal or send a chat message, and no speech model needs one: control characters and
    /// line separators become spaces. Spoken punctuation, when the user turned it on, still makes a
    /// line break out of the words for one (docs/THREAT_MODEL.md).
    static func plainText(_ text: String) -> String {
        text.unicodeScalars.split(whereSeparator: { $0 == " " || isControl($0) })
            .map { String($0) }.joined(separator: " ")
    }

    static func isControl(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.properties.generalCategory {
        case .control, .lineSeparator, .paragraphSeparator: true
        default: false
        }
    }

    /// One second of silence through the real request: address, model name, key and answer are
    /// all checked, and nothing the user said is sent. Returns how long it took.
    static func check(_ configuration: LocalServerConfiguration, key source: LocalServerDraft.KeySource) async throws -> Duration {
        let key: String? = switch source {
        case .none: nil
        case .new(let key): key
        case .saved: try LocalServerKeychain.read(for: configuration.endpoint)
        }
        let client = LocalServerClient(endpoint: configuration.endpoint, model: configuration.model, key: key)
        let start = ContinuousClock.now
        _ = try await client.transcribe(samples: [Float](repeating: 0, count: 16_000), language: nil,
                                        limit: LocalServerEngine.requestLimit(sampleCount: 16_000))
        return start.duration(to: .now)
    }

    // MARK: - Request body

    static func body(samples: [Float], model: String, language: String?, boundary: String) -> Data {
        var fields = [("model", model), ("response_format", "json")]
        if let language { fields.append(("language", language)) }
        var body = Data()
        for (name, value) in fields {
            body.append(Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"\(name)\"\r\n\r\n\(value)\r\n".utf8))
        }
        body.append(Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"file\"; filename=\"dictation.wav\"\r\nContent-Type: audio/wav\r\n\r\n".utf8))
        body.append(wav(samples))
        body.append(Data("\r\n--\(boundary)--\r\n".utf8))
        return body
    }

    /// 16 kHz mono 16-bit PCM, the format every speech server reads.
    static func wav(_ samples: [Float]) -> Data {
        let pcm = samples.map { sample -> Int16 in
            // NaN would trap in the conversion.
            sample.isFinite ? Int16((min(max(sample, -1), 1) * 32_767).rounded()).littleEndian : 0
        }
        let byteCount = UInt32(pcm.count * 2)
        var data = Data(capacity: 44 + pcm.count * 2)
        func append(_ value: UInt32) { withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) } }
        func append(_ value: UInt16) { withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) } }
        data.append(contentsOf: "RIFF".utf8)
        append(36 + byteCount)
        data.append(contentsOf: "WAVEfmt ".utf8)
        append(UInt32(16))
        append(UInt16(1))        // PCM
        append(UInt16(1))        // mono
        append(UInt32(16_000))
        append(UInt32(32_000))   // bytes per second
        append(UInt16(2))        // bytes per frame
        append(UInt16(16))       // bits per sample
        data.append(contentsOf: "data".utf8)
        append(byteCount)
        pcm.withUnsafeBytes { data.append(contentsOf: $0) }
        return data
    }
}

/// The recording goes to the address the user chose or nowhere. Without a new request the task
/// ends with the 3xx answer itself, which `transcribe` reports.
private final class RefuseRedirects: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest) async -> URLRequest? { nil }
}
