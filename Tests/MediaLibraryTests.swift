import AVFoundation
import XCTest

@MainActor
final class MediaLibraryTests: XCTestCase {
    func testResumeProcessesSequentiallyAndPersistsResultsWithoutLaunchingModel() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let archive = MediaArchive(root: root)
        var document = MediaDocument(title: "Resume", language: "it")
        try archive.save(document)
        for offset in [0.0, 5.0] {
            let segment = MediaSegment(start: offset, duration: 0.01, source: "File")
            try archive.write([Float](repeating: 0.1, count: 160), segment: segment, documentID: document.id)
            document.segments.append(segment)
        }
        try archive.save(document)
        let library = MediaLibrary(archive: archive)
        let engine = MediaTestEngine()
        library.resume(document, engine: engine, corrector: VocabularyCorrector(terms: []))
        XCTAssertTrue(library.isBusy)
        // A second request must not run against the same engine.
        library.resume(document, engine: engine, corrector: VocabularyCorrector(terms: []))
        for _ in 0..<500 where library.isBusy { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertFalse(library.isBusy)
        XCTAssertEqual(engine.calls, 2)
        XCTAssertEqual(engine.languages, ["it", "it"])
        XCTAssertEqual(try archive.list()[0].segments.compactMap(\.text), ["Test 1", "Test 2"])
        XCTAssertEqual(try archive.list()[0].status, "Completed")
    }
}

@MainActor
private final class MediaTestEngine: TranscriptionEngine {
    var calls = 0
    var languages: [String] = []
    func warmUp(progress: @escaping @Sendable (Double) -> Void) async throws { }
    func currentModelName() async -> String { "Test" }
    func transcribe(samples: [Float], language: String) async throws -> String {
        calls += 1
        languages.append(language)
        return "Test \(calls)"
    }
}

extension MediaLibraryTests {
    func testCancellationKeepsEngineBusyUntilInferenceActuallyReturns() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let archive = MediaArchive(root: root)
        var document = MediaDocument(title: "Cancel", language: "en")
        try archive.save(document)
        let segment = MediaSegment(start: 0, duration: 0.01, source: "File")
        try archive.write([Float](repeating: 0.1, count: 160), segment: segment, documentID: document.id)
        document.segments = [segment]
        try archive.save(document)
        let library = MediaLibrary(archive: archive)
        let engine = PendingMediaTestEngine()
        library.resume(document, engine: engine, corrector: VocabularyCorrector(terms: []))
        for _ in 0..<500 where engine.pending == nil { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertNotNil(engine.pending)
        library.cancel()
        XCTAssertTrue(library.isBusy)
        engine.pending?.resume(returning: "Finished after cancellation")
        engine.pending = nil
        for _ in 0..<500 where library.isBusy { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertFalse(library.isBusy)
        let saved = try archive.list()[0]
        XCTAssertNil(saved.segments[0].text)
        XCTAssertTrue(saved.status.contains("Interrupted"))
        XCTAssertEqual(try archive.samples(segment, documentID: document.id).count, 160)
    }
}

@MainActor
private final class PendingMediaTestEngine: TranscriptionEngine {
    var pending: CheckedContinuation<String, Never>?
    func warmUp(progress: @escaping @Sendable (Double) -> Void) async throws { }
    func currentModelName() async -> String { "Pending test" }
    func transcribe(samples: [Float], language: String) async throws -> String {
        await withCheckedContinuation { pending = $0 }
    }
}

extension MediaLibraryTests {
    func testDeadlineRetainsAudioAndQuarantinesUntilBackendReturns() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let archive = MediaArchive(root: root)
        var document = MediaDocument(title: "Timeout", language: "en")
        try archive.save(document)
        let segment = MediaSegment(start: 0, duration: 0.01, source: "File")
        try archive.write([Float](repeating: 0.1, count: 160), segment: segment, documentID: document.id)
        document.segments = [segment]
        try archive.save(document)
        let library = MediaLibrary(archive: archive, inferenceTimeout: .milliseconds(40))
        let engine = PendingMediaTestEngine()
        defer { engine.pending?.resume(returning: "cleanup"); engine.pending = nil }
        library.resume(document, engine: engine, corrector: VocabularyCorrector(terms: []))
        for _ in 0..<500 where !library.waitingForEngine { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(library.waitingForEngine)
        XCTAssertTrue(library.isBusy)
        XCTAssertTrue(library.message?.contains("timed out") == true)
        XCTAssertTrue(try archive.list()[0].status.contains("Interrupted"))
        XCTAssertEqual(try archive.samples(segment, documentID: document.id).count, 160)
        library.resume(document, engine: engine, corrector: VocabularyCorrector(terms: []))
        engine.pending?.resume(returning: "late result must not be saved")
        engine.pending = nil
        for _ in 0..<500 where library.isBusy { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertFalse(library.isBusy)
        XCTAssertFalse(library.waitingForEngine)
        XCTAssertNil(try archive.list()[0].segments[0].text)
    }
}

// MARK: - One bad chunk, one interrupted import, one overdue inference

extension MediaLibraryTests {
    private func savedDocument(_ chunks: [[Float]], source: String = "File") throws -> (MediaArchive, MediaDocument) {
        let archive = MediaArchive(root: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
        var document = MediaDocument(title: "Chunks", language: "en")
        try archive.save(document)
        for (index, samples) in chunks.enumerated() {
            let segment = MediaSegment(start: Double(index) * 5, duration: Double(samples.count) / 16_000, source: source)
            try archive.write(samples, segment: segment, documentID: document.id)
            document.segments.append(segment)
        }
        try archive.save(document)
        return (archive, document)
    }

    private func waitUntilIdle(_ library: MediaLibrary) async throws {
        for _ in 0..<500 where library.isBusy { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertFalse(library.isBusy)
    }

    /// Regression: a chunk under 0.3 s, which any pause or file length can produce, was refused by
    /// the engine and stopped the job at the same place on every Resume.
    func testChunkShorterThanTheEngineMinimumIsTranscribed() async throws {
        let (archive, document) = try savedDocument([16_000, 1_600, 16_000].map { [Float](repeating: 0.1, count: $0) })
        defer { try? FileManager.default.removeItem(at: archive.root) }
        let engine = StrictMediaTestEngine()
        let library = MediaLibrary(archive: archive)
        library.resume(document, engine: engine, corrector: VocabularyCorrector(terms: []))
        try await waitUntilIdle(library)
        let saved = try archive.list()[0]
        XCTAssertEqual(saved.status, "Completed")
        XCTAssertEqual(saved.segments.map(\.text), ["Heard", "Heard", "Heard"])
        XCTAssertEqual(try archive.samples(document.segments[1], documentID: document.id).count, 1_600, "Saved audio stays as recorded")
        XCTAssertEqual(saved.segments[1].duration, 0.1)
    }

    func testMissingAudioFileOrRefusedChunkDoesNotHideTheOnesAfterIt() async throws {
        let loud = [Float](repeating: 0.1, count: 16_000)
        let refused = [Float](repeating: StrictMediaTestEngine.refusedSample, count: 16_000)
        let (archive, document) = try savedDocument([loud, refused, loud, loud])
        defer { try? FileManager.default.removeItem(at: archive.root) }
        let missing = archive.directory(document.id).appendingPathComponent(document.segments[2].audioFile)
        try FileManager.default.removeItem(at: missing)
        let library = MediaLibrary(archive: archive)
        library.resume(document, engine: StrictMediaTestEngine(), corrector: VocabularyCorrector(terms: []))
        try await waitUntilIdle(library)
        var saved = try archive.list()[0]
        XCTAssertEqual(saved.segments.map(\.text), ["Heard", nil, nil, "Heard"])
        XCTAssertEqual(saved.segments.map { $0.error != nil }, [false, true, true, false])
        XCTAssertEqual(saved.status, "Interrupted — audio retained", "A transcript with holes is never complete")
        XCTAssertNotNil(library.message)

        // Resume goes back to the failed chunks only, and finishes once they can be read.
        try archive.write(loud, segment: document.segments[1], documentID: document.id)
        try archive.write(loud, segment: document.segments[2], documentID: document.id)
        let engine = StrictMediaTestEngine()
        library.resume(saved, engine: engine, corrector: VocabularyCorrector(terms: []))
        try await waitUntilIdle(library)
        saved = try archive.list()[0]
        XCTAssertEqual(engine.calls, 2)
        XCTAssertEqual(saved.status, "Completed")
    }

    /// Regression: the chunks written before an interrupted decode were transcribed and the
    /// document marked "Completed", with nothing saying the rest was never read.
    func testInterruptedImportIsNeverPresentedAsTheWholeFile() async throws {
        let (archive, _) = try savedDocument([])
        defer { try? FileManager.default.removeItem(at: archive.root) }
        try archive.delete(archive.list()[0].id)
        // What a quit during "Preparing audio" leaves: chunks on disk, none in document.json.
        var document = MediaDocument(title: "Import", language: "en")
        document.isPartial = true
        try archive.save(document)
        for start in [0.0, 20.0] {
            try archive.write([Float](repeating: 0.1, count: 16_000),
                              segment: MediaSegment(start: start, duration: 1, source: "File"), documentID: document.id)
        }
        let library = MediaLibrary(archive: archive)
        library.load()
        for _ in 0..<500 where library.documents.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        let recovered = try XCTUnwrap(library.documents.first)
        XCTAssertEqual(recovered.segments.count, 2)
        library.resume(recovered, engine: StrictMediaTestEngine(), corrector: VocabularyCorrector(terms: []))
        try await waitUntilIdle(library)
        let saved = try archive.list()[0]
        XCTAssertEqual(saved.segments.map(\.text), ["Heard", "Heard"])
        XCTAssertNotEqual(saved.status, "Completed")
        XCTAssertEqual(saved.displayStatus, String(localized: "Only part of the file was read"))
        XCTAssertNotNil(library.message)
    }

    func testCompleteImportIsNotMarkedPartialAndABrokenOneIs() async throws {
        let (archive, seed) = try savedDocument([])
        defer { try? FileManager.default.removeItem(at: archive.root) }
        try archive.delete(seed.id)
        let wav = archive.root.appendingPathComponent("import.wav")
        try Self.writeWAV(seconds: 1, to: wav)
        let library = MediaLibrary(archive: archive)
        library.startFile(wav, engine: StrictMediaTestEngine(), language: "en", corrector: VocabularyCorrector(terms: []))
        XCTAssertEqual(library.documents[0].isPartial, true)
        try await waitUntilIdle(library)
        XCTAssertEqual(try archive.list()[0].status, "Completed")
        XCTAssertNil(try archive.list()[0].isPartial)

        let broken = archive.root.appendingPathComponent("broken.wav")
        try Data("invalid".utf8).write(to: broken)
        library.startFile(broken, engine: StrictMediaTestEngine(), language: "en", corrector: VocabularyCorrector(terms: []))
        try await waitUntilIdle(library)
        XCTAssertEqual(try archive.list().first { $0.title == "broken" }?.isPartial, true)
    }

    /// Regression: one inference over its deadline also stopped the capture, and the rest of the
    /// call was never recorded.
    func testOverdueInferenceDoesNotEndALiveRecording() async throws {
        let archive = MediaArchive(root: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
        defer { try? FileManager.default.removeItem(at: archive.root) }
        let library = MediaLibrary(archive: archive, inferenceTimeout: .milliseconds(40))
        let engine = FirstCallHangsEngine()
        defer { engine.pending?.resume(returning: "cleanup"); engine.pending = nil }
        var recorder: FakeMeetingRecorder?
        library.record(title: "Meeting — Test", engine: engine, language: "en", corrector: VocabularyCorrector(terms: []),
                       makeRecorder: { id, onSegment, _ in
                           let made = FakeMeetingRecorder(archive: archive, documentID: id, onSegment: onSegment)
                           recorder = made
                           return made
                       }, start: { _ in })
        for _ in 0..<500 where !library.isRecording { try await Task.sleep(for: .milliseconds(10)) }
        let fake = try XCTUnwrap(recorder)
        try fake.deliverChunk(at: 0)
        for _ in 0..<500 where library.documents[0].segments.first?.error == nil { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertNotNil(library.documents[0].segments.first?.error)
        XCTAssertTrue(library.isRecording)
        XCTAssertFalse(fake.stopped)

        // The engine is still inside the first inference: chunks are kept, not sent to it.
        try fake.deliverChunk(at: 5)
        for _ in 0..<500 where library.documents[0].segments.count < 2 { try await Task.sleep(for: .milliseconds(10)) }
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(engine.calls, 1)

        // Once it returns, the recording is transcribed again without waiting for its end.
        engine.pending?.resume(returning: "late result must not be saved")
        engine.pending = nil
        for _ in 0..<500 where library.documents[0].segments[1].text == nil { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(library.documents[0].segments.map(\.text), [nil, "Heard"])
        XCTAssertTrue(library.isRecording)

        await library.stopMeeting()
        try await waitUntilIdle(library)
        XCTAssertTrue(fake.stopped)
        XCTAssertEqual(try archive.list()[0].status, "Interrupted — audio retained")
        library.resume(try archive.list()[0], engine: engine, corrector: VocabularyCorrector(terms: []))
        try await waitUntilIdle(library)
        XCTAssertEqual(try archive.list()[0].status, "Completed")
    }

    func testRecordingStoppedWhileTheEngineIsStuckKeepsEveryChunkForResume() async throws {
        let archive = MediaArchive(root: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
        defer { try? FileManager.default.removeItem(at: archive.root) }
        let library = MediaLibrary(archive: archive, inferenceTimeout: .milliseconds(40))
        let engine = FirstCallHangsEngine()
        defer { engine.pending?.resume(returning: "cleanup"); engine.pending = nil }
        var recorder: FakeMeetingRecorder?
        library.record(title: "Meeting — Test", engine: engine, language: "en", corrector: VocabularyCorrector(terms: []),
                       makeRecorder: { id, onSegment, _ in
                           let made = FakeMeetingRecorder(archive: archive, documentID: id, onSegment: onSegment)
                           recorder = made
                           return made
                       }, start: { _ in })
        for _ in 0..<500 where !library.isRecording { try await Task.sleep(for: .milliseconds(10)) }
        let fake = try XCTUnwrap(recorder)
        try fake.deliverChunk(at: 0)
        for _ in 0..<500 where library.documents[0].segments.first?.error == nil { try await Task.sleep(for: .milliseconds(10)) }
        try fake.deliverChunk(at: 5)
        await library.stopMeeting()
        for _ in 0..<500 where !library.waitingForEngine { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(library.waitingForEngine, "The engine stays reserved until the old inference returns")
        XCTAssertTrue(library.isBusy)
        XCTAssertEqual(engine.calls, 1)
        XCTAssertEqual(try archive.list()[0].segments.count, 2)

        engine.pending?.resume(returning: "late")
        engine.pending = nil
        try await waitUntilIdle(library)
        library.resume(try archive.list()[0], engine: engine, corrector: VocabularyCorrector(terms: []))
        try await waitUntilIdle(library)
        XCTAssertEqual(try archive.list()[0].segments.map(\.text), ["Heard", "Heard"])
        XCTAssertEqual(try archive.list()[0].status, "Completed")
    }

    private static func writeWAV(seconds: Int, to url: URL) throws {
        let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false)!
        let file = try AVAudioFile(forWriting: url, settings: format.settings)
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 16_000)!
        buffer.frameLength = 16_000
        for index in 0..<16_000 { buffer.floatChannelData![0][index] = Float(sin(Double(index) * 0.03)) * 0.25 }
        for _ in 0..<seconds { try file.write(from: buffer) }
    }
}

/// Refuses what Parakeet refuses: anything under 0.3 s.
@MainActor
private final class StrictMediaTestEngine: TranscriptionEngine {
    static let refusedSample: Float = 0.9
    var calls = 0
    func warmUp(progress: @escaping @Sendable (Double) -> Void) async throws { }
    func currentModelName() async -> String { "Strict test" }
    func transcribe(samples: [Float], language: String) async throws -> String {
        calls += 1
        guard samples.count >= 4_800, samples.first != Self.refusedSample else {
            throw TranscriptionError.inferenceFailed("Invalid audio data")
        }
        return "Heard"
    }
}

@MainActor
private final class FirstCallHangsEngine: TranscriptionEngine {
    var calls = 0
    var pending: CheckedContinuation<String, Never>?
    func warmUp(progress: @escaping @Sendable (Double) -> Void) async throws { }
    func currentModelName() async -> String { "Hanging test" }
    func transcribe(samples: [Float], language: String) async throws -> String {
        calls += 1
        guard calls == 1 else { return "Heard" }
        return await withCheckedContinuation { pending = $0 }
    }
}

@MainActor
private final class FakeMeetingRecorder: MeetingRecorder {
    private let archive: MediaArchive
    private let documentID: UUID
    private let onSegment: @Sendable (MediaSegment) -> Void
    private var sealed: [MediaSegment] = []
    private(set) var stopped = false
    var stopTakes: Duration = .zero

    init(archive: MediaArchive, documentID: UUID, onSegment: @escaping @Sendable (MediaSegment) -> Void) {
        self.archive = archive
        self.documentID = documentID
        self.onSegment = onSegment
    }

    func deliverChunk(at start: Double, sample: Float = 0.1) throws {
        let segment = MediaSegment(start: start, duration: 1, source: "App audio")
        try archive.write([Float](repeating: sample, count: 16_000), segment: segment, documentID: documentID)
        sealed.append(segment)
        onSegment(segment)
    }

    func stop() async -> [MediaSegment] {
        try? await Task.sleep(for: stopTakes)
        stopped = true
        return sealed
    }
}

extension MediaLibraryTests {
    // Regression: a model error stopped the capture, and the rest of the meeting was never recorded.
    func testModelErrorDuringAMeetingKeepsRecording() async throws {
        let archive = MediaArchive(root: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
        defer { try? FileManager.default.removeItem(at: archive.root) }
        let library = MediaLibrary(archive: archive)
        var recorder: FakeMeetingRecorder?
        library.record(title: "Meeting — Test", engine: FailingTestEngine(), language: "en", corrector: VocabularyCorrector(terms: []),
                       makeRecorder: { id, onSegment, _ in
                           let made = FakeMeetingRecorder(archive: archive, documentID: id, onSegment: onSegment)
                           recorder = made
                           return made
                       }, start: { _ in })
        for _ in 0..<500 where !library.isRecording { try await Task.sleep(for: .milliseconds(10)) }
        let fake = try XCTUnwrap(recorder)
        try fake.deliverChunk(at: 0)
        for _ in 0..<500 where library.message == nil { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertNotNil(library.message, "The error shows while the meeting goes on")
        try fake.deliverChunk(at: 5)
        for _ in 0..<500 where library.documents[0].segments.last?.error == nil { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(library.isRecording)
        XCTAssertFalse(fake.stopped)

        await library.stopMeeting()
        try await waitUntilIdle(library)
        XCTAssertEqual(try archive.list()[0].status, "Interrupted — audio retained")

        library.resume(try archive.list()[0], engine: StrictMediaTestEngine(), corrector: VocabularyCorrector(terms: []))
        try await waitUntilIdle(library)
        XCTAssertEqual(try archive.list()[0].segments.map(\.text), ["Heard", "Heard"])
        XCTAssertEqual(try archive.list()[0].status, "Completed")
    }

    // One chunk the model refuses, and a transcript file that cannot be written, are both passing
    // troubles: the recording goes on and the message leaves once things work again.
    func testMeetingSurvivesARefusedChunkAndAFailedSave() async throws {
        let archive = MediaArchive(root: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
        defer { try? FileManager.default.removeItem(at: archive.root) }
        let library = MediaLibrary(archive: archive, saveInterval: .zero)
        var recorder: FakeMeetingRecorder?
        library.record(title: "Meeting — Test", engine: StrictMediaTestEngine(), language: "en", corrector: VocabularyCorrector(terms: []),
                       makeRecorder: { id, onSegment, _ in
                           let made = FakeMeetingRecorder(archive: archive, documentID: id, onSegment: onSegment)
                           recorder = made
                           return made
                       }, start: { _ in })
        for _ in 0..<500 where !library.isRecording { try await Task.sleep(for: .milliseconds(10)) }
        let fake = try XCTUnwrap(recorder)
        try fake.deliverChunk(at: 0, sample: StrictMediaTestEngine.refusedSample)
        for _ in 0..<500 where library.message == nil { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertNotNil(library.message)
        try fake.deliverChunk(at: 5)
        for _ in 0..<500 where library.message != nil { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertNil(library.message, "Transcription works again")

        // A folder with something in it cannot be replaced by the file.
        let file = archive.directory(library.documents[0].id).appendingPathComponent("document.json")
        try FileManager.default.removeItem(at: file)
        try FileManager.default.createDirectory(at: file.appendingPathComponent("blocked"), withIntermediateDirectories: true)
        try fake.deliverChunk(at: 10)
        for _ in 0..<500 where library.message == nil { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertNotNil(library.message)
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertTrue(library.isRecording)
        XCTAssertFalse(fake.stopped)

        try FileManager.default.removeItem(at: file)
        try fake.deliverChunk(at: 15)
        for _ in 0..<500 where library.documents[0].segments.last?.text == nil { try await Task.sleep(for: .milliseconds(10)) }
        await library.stopMeeting()
        try await waitUntilIdle(library)
        XCTAssertEqual(try archive.list()[0].segments.map(\.text), [nil, "Heard", "Heard", "Heard"])
    }

    // The capture's own error says the recording ended early; a later model error must not hide it.
    func testCaptureErrorIsNotReplacedByAModelError() async throws {
        let archive = MediaArchive(root: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
        defer { try? FileManager.default.removeItem(at: archive.root) }
        let library = MediaLibrary(archive: archive, inferenceTimeout: .milliseconds(200))
        let engine = FirstCallHangsEngine()
        defer { engine.pending?.resume(returning: "cleanup"); engine.pending = nil }
        var recorder: FakeMeetingRecorder?
        var reportError: (@Sendable (String) -> Void)?
        library.record(title: "Meeting — Test", engine: engine, language: "en", corrector: VocabularyCorrector(terms: []),
                       makeRecorder: { id, onSegment, onError in
                           let made = FakeMeetingRecorder(archive: archive, documentID: id, onSegment: onSegment)
                           recorder = made
                           reportError = onError
                           return made
                       }, start: { _ in })
        for _ in 0..<500 where !library.isRecording { try await Task.sleep(for: .milliseconds(10)) }
        // The inference goes overdue while the capture is still flushing its last chunks.
        try XCTUnwrap(recorder).stopTakes = .milliseconds(600)
        try XCTUnwrap(recorder).deliverChunk(at: 0)
        for _ in 0..<500 where engine.pending == nil { try await Task.sleep(for: .milliseconds(5)) }
        try XCTUnwrap(reportError)("Capture stopped")
        for _ in 0..<500 where !library.waitingForEngine { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(library.message?.contains("Capture stopped"), true, library.message ?? "nil")
        XCTAssertEqual(try archive.list()[0].status, "Interrupted — capture error")
        engine.pending?.resume(returning: "late")
        engine.pending = nil
        try await waitUntilIdle(library)
    }
}

@MainActor
private final class FailingTestEngine: TranscriptionEngine {
    func warmUp(progress: @escaping @Sendable (Double) -> Void) async throws { }
    func currentModelName() async -> String { "Failing" }
    func transcribe(samples: [Float], language: String) async throws -> String {
        throw TranscriptionError.inferenceFailed("Test failure")
    }
}

extension MediaLibraryTests {
    // Regression: a file whose last chunk is shorter than Parakeet's 300 ms minimum, or a
    // meeting stopped just after a chunk closed, ended "Interrupted", and Resume hit the same
    // segment again, so the rest of the audio was never transcribed.
    func testSegmentShorterThanTheEngineMinimumDoesNotInterruptTheDocument() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let archive = MediaArchive(root: root)
        var document = MediaDocument(title: "Short segment", language: "en")
        try archive.save(document)
        for (offset, count) in [(0.0, 160), (1.0, 16_000)] {
            let segment = MediaSegment(start: offset, duration: Double(count) / 16_000, source: "File")
            try archive.write([Float](repeating: 0.1, count: count), segment: segment, documentID: document.id)
            document.segments.append(segment)
        }
        try archive.save(document)
        let library = MediaLibrary(archive: archive)
        let engine = MinimumLengthTestEngine()

        library.resume(document, engine: engine, corrector: VocabularyCorrector(terms: []))
        for _ in 0..<500 where library.isBusy { try await Task.sleep(for: .milliseconds(10)) }

        let saved = try archive.list()[0]
        XCTAssertEqual(saved.status, "Completed")
        XCTAssertEqual(saved.segments.compactMap(\.text), ["Heard", "Heard"])
        // The real audio reaches the engine, followed only by silence.
        XCTAssertEqual(engine.received.first?.prefix(160), ArraySlice([Float](repeating: 0.1, count: 160)))
        XCTAssertEqual(engine.received.first?.dropFirst(160).contains { $0 != 0 }, false)
        XCTAssertEqual(engine.received.last?.count, 16_000)
        XCTAssertEqual(try archive.samples(document.segments[0], documentID: document.id).count, 160)
    }
}

/// Refuses short audio the way FluidAudio's `AsrManager` does.
@MainActor
private final class MinimumLengthTestEngine: TranscriptionEngine {
    struct TooShort: Error {}
    var received: [[Float]] = []
    func warmUp(progress: @escaping @Sendable (Double) -> Void) async throws { }
    func currentModelName() async -> String { "Minimum length test" }
    func transcribe(samples: [Float], language: String) async throws -> String {
        guard samples.count >= 4_800 else { throw TooShort() }
        received.append(samples)
        return "Heard"
    }
}

extension MediaLibraryTests {
    // The document is rewritten whole on every save, so a long meeting must not save it after
    // every segment.
    func testTranscriptIsSavedOnAnIntervalAndAlwaysAtTheEnd() async throws {
        let (archive, document) = try archiveWithSegments(4)
        defer { try? FileManager.default.removeItem(at: archive.root) }
        let library = MediaLibrary(archive: archive, saveInterval: .seconds(3_600))
        let engine = SavedTextProbeEngine(archive: archive)

        library.resume(document, engine: engine, corrector: VocabularyCorrector(terms: []))
        for _ in 0..<1_000 where library.isBusy { try await Task.sleep(for: .milliseconds(10)) }

        // Texts on disk when each call starts: the first result is saved at once, the others wait.
        XCTAssertEqual(engine.savedTexts, [0, 1, 1, 1])
        let saved = try archive.list()[0]
        XCTAssertEqual(saved.status, "Completed")
        XCTAssertEqual(saved.segments.compactMap(\.text), ["Text 1", "Text 2", "Text 3", "Text 4"])
    }

    func testStoppingSavesTheTextNotYetWritten() async throws {
        let (archive, document) = try archiveWithSegments(4)
        defer { try? FileManager.default.removeItem(at: archive.root) }
        let library = MediaLibrary(archive: archive, saveInterval: .seconds(3_600))
        let engine = SavedTextProbeEngine(archive: archive)
        engine.onCall = { [weak library] call in if call == 4 { library?.cancel() } }

        library.resume(document, engine: engine, corrector: VocabularyCorrector(terms: []))
        for _ in 0..<1_000 where library.isBusy { try await Task.sleep(for: .milliseconds(10)) }

        let saved = try archive.list()[0]
        XCTAssertTrue(saved.status.contains("Interrupted"))
        XCTAssertEqual(saved.segments.compactMap(\.text), ["Text 1", "Text 2", "Text 3"])
    }

    // During a silent stretch of a meeting no further segment comes along to trigger the save.
    func testTextIsSavedWithinTheIntervalEvenWhenNothingElseHappens() async throws {
        try await withStalledTranscription(saveInterval: .milliseconds(200)) { archive, _ in
            for _ in 0..<1_000 where try self.savedTexts(archive) < 2 { try await Task.sleep(for: .milliseconds(10)) }
            XCTAssertEqual(try self.savedTexts(archive), 2)
        }
    }

    func testFlushSavesWaitingText() async throws {
        try await withStalledTranscription(saveInterval: .seconds(3_600)) { archive, library in
            XCTAssertEqual(try self.savedTexts(archive), 1)
            try await library.flush()
            XCTAssertEqual(try self.savedTexts(archive), 2)
        }
    }

    func testFlushTriesAgainAfterAFailedSave() async throws {
        try await withStalledTranscription(saveInterval: .seconds(3_600)) { archive, library in
            let folder = try XCTUnwrap(FileManager.default.contentsOfDirectory(at: archive.root, includingPropertiesForKeys: nil).first)
            try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: folder.path)
            do { try await library.flush(); XCTFail("the folder is read-only") } catch { }
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path)
            XCTAssertEqual(try self.savedTexts(archive), 1)
            try await library.flush()
            XCTAssertEqual(try self.savedTexts(archive), 2)
        }
    }

    private func savedTexts(_ archive: MediaArchive) throws -> Int {
        try archive.list()[0].segments.compactMap(\.text).count
    }

    /// Runs `body` while the third of three segments is being transcribed.
    private func withStalledTranscription(
        saveInterval: Duration, _ body: (MediaArchive, MediaLibrary) async throws -> Void
    ) async throws {
        let (archive, document) = try archiveWithSegments(3)
        defer { try? FileManager.default.removeItem(at: archive.root) }
        let library = MediaLibrary(archive: archive, saveInterval: saveInterval)
        let engine = StallingTestEngine(stallAt: 3)
        library.resume(document, engine: engine, corrector: VocabularyCorrector(terms: []))
        for _ in 0..<1_000 where engine.stalled == nil { try await Task.sleep(for: .milliseconds(10)) }
        try await body(archive, library)
        engine.stalled?.resume(returning: "Last")
        engine.stalled = nil
        for _ in 0..<1_000 where library.isBusy { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(try savedTexts(archive), 3)
        XCTAssertEqual(try archive.list()[0].status, "Completed")
    }

    private func archiveWithSegments(_ count: Int) throws -> (MediaArchive, MediaDocument) {
        let archive = MediaArchive(root: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
        var document = MediaDocument(title: "Long meeting", language: "en")
        try archive.save(document)
        for index in 0..<count {
            let segment = MediaSegment(start: Double(index), duration: 0.5, source: "File")
            try archive.write([Float](repeating: 0.1, count: 8_000), segment: segment, documentID: document.id)
            document.segments.append(segment)
        }
        try archive.save(document)
        return (archive, document)
    }
}

/// Records how many segment texts are on disk each time a segment is transcribed.
@MainActor
private final class SavedTextProbeEngine: TranscriptionEngine {
    let archive: MediaArchive
    var savedTexts: [Int] = []
    var onCall: ((Int) -> Void)?
    init(archive: MediaArchive) { self.archive = archive }
    func warmUp(progress: @escaping @Sendable (Double) -> Void) async throws { }
    func currentModelName() async -> String { "Probe" }
    func transcribe(samples: [Float], language: String) async throws -> String {
        savedTexts.append(try archive.list()[0].segments.compactMap(\.text).count)
        onCall?(savedTexts.count)
        return "Text \(savedTexts.count)"
    }
}

@MainActor
private final class StallingTestEngine: TranscriptionEngine {
    private let stallAt: Int
    private var calls = 0
    var stalled: CheckedContinuation<String, Never>?
    init(stallAt: Int) { self.stallAt = stallAt }
    func warmUp(progress: @escaping @Sendable (Double) -> Void) async throws { }
    func currentModelName() async -> String { "Stalling" }
    func transcribe(samples: [Float], language: String) async throws -> String {
        calls += 1
        guard calls == stallAt else { return "Text \(calls)" }
        return await withCheckedContinuation { stalled = $0 }
    }
}
