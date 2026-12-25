import XCTest

@MainActor
final class MediaLibraryTests: XCTestCase {
    // Regression: one failed or slow transcription stopped the capture, and the rest of the
    // meeting was never recorded.
    func testModelErrorDuringAMeetingKeepsRecording() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let archive = MediaArchive(root: root)
        var document = MediaDocument(title: "Meeting", language: "en")
        try archive.save(document)
        let segment = MediaSegment(start: 0, duration: 1, source: "App audio")
        try archive.write([Float](repeating: 0.1, count: 16_000), segment: segment, documentID: document.id)
        document.segments.append(segment)
        try archive.save(document)
        let library = MediaLibrary(archive: archive)
        library.isRecording = true

        library.resume(document, engine: FailingTestEngine(), corrector: VocabularyCorrector(terms: []))
        for _ in 0..<500 where library.message == nil { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertNotNil(library.message)
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertTrue(library.isRecording)
        XCTAssertTrue(library.isBusy)

        await library.stopMeeting()
        for _ in 0..<500 where library.isBusy { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertFalse(library.isBusy)
        XCTAssertEqual(try archive.list()[0].status, "Interrupted — audio retained")

        library.resume(try archive.list()[0], engine: MinimumLengthTestEngine(), corrector: VocabularyCorrector(terms: []))
        for _ in 0..<500 where library.isBusy { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(try archive.list()[0].segments.compactMap(\.text), ["Heard"])
    }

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
private final class FailingTestEngine: TranscriptionEngine {
    func warmUp(progress: @escaping @Sendable (Double) -> Void) async throws { }
    func currentModelName() async -> String { "Failing" }
    func transcribe(samples: [Float], language: String) async throws -> String {
        throw TranscriptionError.inferenceFailed("Test failure")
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
