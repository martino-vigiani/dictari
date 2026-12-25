import Foundation
import Observation
import ScreenCaptureKit

/// The one call the library makes on a running capture. `MeetingCapture` in the app; tests
/// inject one that delivers chunks without a stream or a screen-recording grant.
protocol MeetingRecorder: AnyObject, Sendable {
    /// Flush what is still open and return every sealed chunk.
    @MainActor func stop() async -> [MediaSegment]
}

extension MeetingCapture: MeetingRecorder {}

/// The decisions around one chunk's inference, kept apart from the loop that runs it.
enum MediaChunkPolicy {
    /// Parakeet refuses anything under 0.3 s, and both engines pad to their own window anyway.
    static let minimumInferenceSamples = 16_000

    /// What the engine hears for a short chunk: the same audio followed by silence. The saved
    /// PCM and the segment's timing never change.
    static func inferenceInput(_ samples: [Float]) -> [Float] {
        guard samples.count < minimumInferenceSamples else { return samples }
        return samples + [Float](repeating: 0, count: minimumInferenceSamples - samples.count)
    }

    /// One unreadable or refused chunk must not hide the ones after it, so only errors about the
    /// whole job end it. An engine that hangs or is not loaded ends a file job, but never a live
    /// recording: the call cannot be repeated, while its saved chunks can be resumed.
    static func endsJob(_ error: any Error, isRecording: Bool) -> Bool {
        if error is CancellationError { return true }
        switch error as? TranscriptionError {
        case .timedOut, .notReady: return !isRecording
        default: return false
        }
    }

    /// Whether the engine may still be running after `error` reached the caller. The deadline and
    /// a cancellation answer before the inference returns; any other error comes from its end.
    static func mayStillRun(after error: any Error) -> Bool {
        if error is CancellationError { return true }
        if case .timedOut? = error as? TranscriptionError { return true }
        return false
    }
}

@MainActor @Observable
final class MediaLibrary {
    private(set) var documents: [MediaDocument] = []
    private(set) var isBusy = false
    private(set) var isRecording = false
    private(set) var isAnalyzingSpeakers = false
    private(set) var speakerAnalysisProgress: Double?
    @ObservationIgnored private let speakerAnalyzer: any MeetingSpeakerAnalyzing
    @ObservationIgnored private var segmentWaiter: CheckedContinuation<Void, Never>?
    private(set) var activeID: UUID?
    private var captureFailed = false
    private(set) var message: String?
    /// The message about the last failed chunk or save, cleared once a later chunk goes through.
    @ObservationIgnored private var chunkMessage: String?
    @ObservationIgnored private let archive: MediaArchive
    @ObservationIgnored private var worker: Task<Void, Never>?
    @ObservationIgnored private var capture: (any MeetingRecorder)?
    @ObservationIgnored private var stopTask: Task<[MediaSegment], Never>?
    private(set) var waitingForEngine = false
    @ObservationIgnored private var pendingOperations = Set<UUID>()
    @ObservationIgnored private let inferenceTimeout: Duration
    @ObservationIgnored private let saveInterval: Duration
    @ObservationIgnored private var lastSave: ContinuousClock.Instant?
    @ObservationIgnored private var deferredSave: Task<Void, Never>?
    @ObservationIgnored private var saving: Task<Void, any Error>?
    @ObservationIgnored private var loadGeneration = UUID()
    @ObservationIgnored var onFinished: (() -> Void)?

    init(archive: MediaArchive = MediaArchive(), inferenceTimeout: Duration = .seconds(60),
         saveInterval: Duration = .seconds(30),
         speakerAnalyzer: any MeetingSpeakerAnalyzing = FluidMeetingSpeakerAnalyzer()) {
        self.speakerAnalyzer = speakerAnalyzer
        self.archive = archive
        self.inferenceTimeout = inferenceTimeout
        self.saveInterval = saveInterval
    }

    func load() {
        guard !isBusy else { return }
        let archive = archive
        let token = UUID()
        loadGeneration = token
        Task {
            do {
                let values = try await Task.detached { try archive.list().map { try archive.recoverSegments($0) } }.value
                guard !isBusy, loadGeneration == token else { return }
                documents = values.map { document in
                    var recovered = document
                    if recovered.status != "Completed" && recovered.status != "No audio" {
                        recovered.status = "Interrupted — saved audio available"
                    }
                    return recovered
                }
            } catch { message = error.localizedDescription }
        }
    }

    func startFile(_ url: URL, engine: any TranscriptionEngine, language: String, corrector: VocabularyCorrector) {
        guard !isBusy else { return }
        var created = MediaDocument(title: url.deletingPathExtension().lastPathComponent, language: language)
        // On disk before the first chunk: an interrupted decode leaves chunks that look like a
        // whole recording, and only this flag tells them apart.
        created.isPartial = true
        let document = created
        begin(document)
        worker = Task { [self] in
            do {
                try await persist()
                let archive = archive
                let decoder = Task.detached(priority: .utility) { try await MediaFileDecoder.decode(url: url, document: document, archive: archive) }
                var decoded = try await withTaskCancellationHandler { try await decoder.value } onCancel: { decoder.cancel() }
                decoded.isPartial = nil
                replace(decoded)
                // Before any inference: a crash from here on must not call a whole file partial.
                try await persist()
                try await process(engine: engine, corrector: corrector)
            } catch { await fail(error) }
            finish()
        }
    }

    func startMeeting(application: SCRunningApplication, microphone: Bool, engine: any TranscriptionEngine, language: String, corrector: VocabularyCorrector) {
        let archive = archive
        // Stored in English on purpose (see `MediaDocument.displayTitle`): the title is saved
        // data, and the interface language can change after the meeting.
        record(title: "Meeting — " + application.applicationName, engine: engine, language: language, corrector: corrector,
               makeRecorder: { MeetingCapture(archive: archive, documentID: $0, onSegment: $1, onError: $2) },
               start: { try await $0.start(application: application, microphone: microphone) })
    }

    /// A live recording from any recorder. It has to be stored before it starts: an error during
    /// the start stops it through `stopMeeting()`.
    func record<Recorder: MeetingRecorder>(
        title: String, engine: any TranscriptionEngine, language: String, corrector: VocabularyCorrector,
        makeRecorder: @escaping @MainActor (UUID, @escaping @Sendable (MediaSegment) -> Void, @escaping @Sendable (String) -> Void) -> Recorder,
        start: @escaping @MainActor (Recorder) async throws -> Void
    ) {
        guard !isBusy else { return }
        let document = MediaDocument(title: title, language: language)
        begin(document)
        worker = Task { [self] in
            do {
                try await persist()
                let recorder = makeRecorder(document.id, { [weak self] segment in
                    Task { @MainActor [weak self] in self?.append(segment, documentID: document.id) }
                }, { [weak self] error in
                    Task { @MainActor [weak self] in
                        guard let self, self.activeID == document.id else { return }
                        self.message = error
                        self.captureFailed = true
                        await self.stopMeeting()
                    }
                })
                capture = recorder
                try await start(recorder)
                try Task.checkCancellation()
                guard !captureFailed else { throw MediaArchiveError.decodeFailed }
                isRecording = true
                try await process(engine: engine, corrector: corrector)
            } catch {
                await stopMeeting()
                await fail(error)
            }
            finish()
        }
    }

    func resume(_ document: MediaDocument, engine: any TranscriptionEngine, corrector: VocabularyCorrector) {
        guard !isBusy else { return }
        var restored = document
        for index in restored.segments.indices where restored.segments[index].text == nil { restored.segments[index].error = nil }
        begin(restored)
        worker = Task { [self] in
            do { try await process(engine: engine, corrector: corrector) }
            catch { await fail(error) }
            finish()
        }
    }

    func analyzeSpeakers(_ document: MediaDocument) {
        guard !isBusy, document.canAnalyzeSpeakers else { return }
        begin(document)
        isAnalyzingSpeakers = true
        let analyzer = speakerAnalyzer
        let generation = loadGeneration
        let archive = archive
        worker = Task { [self] in
            do {
                let labels = try await analyzer.analyze(archive: archive, document: document) { [weak self] progress in
                    Task { @MainActor [weak self] in
                        guard let self, self.isAnalyzingSpeakers, self.activeID == document.id, self.loadGeneration == generation,
                              self.worker?.isCancelled == false else { return }
                        self.speakerAnalysisProgress = min(1, max(0, progress))
                    }
                }
                try Task.checkCancellation()
                var updated = document
                for index in updated.segments.indices where updated.segments[index].source == "App audio" {
                    updated.segments[index].speakerIndices = labels[updated.segments[index].id] ?? []
                }
                // Commit the whole annotation pass together. Failure/cancellation leaves
                // the saved transcript and PCM intact, including any previous labels.
                let snapshot = updated
                try await Task.detached(priority: .utility) { try archive.save(snapshot) }.value
                replace(updated)
                message = String(localized: "Voice analysis complete. Speaker labels are estimates; shared blocks may contain several voices.")
            } catch {
                message = error is CancellationError
                    ? String(localized: "Voice analysis stopped. Your transcript and audio are unchanged.")
                    : error.localizedDescription
            }
            finish()
        }
    }

    func stopMeeting() async {
        // Keep recording true until capture has flushed its last chunks.
        if stopTask == nil, let recorder = capture {
            capture = nil
            stopTask = Task { await recorder.stop() }
        }
        if let stopTask {
            for segment in await stopTask.value {
                if let activeID { append(segment, documentID: activeID) }
            }
        }
        isRecording = false
        wakeSegmentWaiter()
    }

    func cancel() {
        message = String(localized: "Stopping after the current operation. Saved audio remains available.")
        worker?.cancel()
        wakeSegmentWaiter()
    }

    func delete(_ document: MediaDocument) async {
        guard !isBusy else { return }
        do {
            loadGeneration = UUID()
            let archive = archive
            try await Task.detached { try archive.delete(document.id) }.value
            documents.removeAll { $0.id == document.id }
        } catch { message = error.localizedDescription }
    }

    private func begin(_ document: MediaDocument) {
        loadGeneration = UUID()
        waitingForEngine = false
        isAnalyzingSpeakers = false
        speakerAnalysisProgress = nil
        isBusy = true
        activeID = document.id
        message = nil
        stopTask = nil
        captureFailed = false
        chunkMessage = nil
        lastSave = nil
        replace(document)
    }
    private func replace(_ document: MediaDocument) {
        if let index = documents.firstIndex(where: { $0.id == document.id }) { documents[index] = document }
        else { documents.insert(document, at: 0) }
    }
    private func append(_ segment: MediaSegment, documentID: UUID) {
        guard isBusy, activeID == documentID, let index = documents.firstIndex(where: { $0.id == documentID }),
              !documents[index].segments.contains(where: { $0.id == segment.id }) else { return }
        documents[index].segments.append(segment)
        wakeSegmentWaiter()
    }
    private var activeIndex: Int? { documents.firstIndex { $0.id == activeID } }

    private func persist() async throws {
        guard let index = activeIndex else { return }
        let snapshot = documents[index]
        let archive = archive
        deferredSave?.cancel()
        deferredSave = nil
        // In order: an older snapshot must never land on top of a newer one.
        let previous = saving
        let save = Task.detached(priority: .utility) {
            _ = await previous?.result
            try archive.save(snapshot)
        }
        saving = save
        try await save.value
        lastSave = .now
    }

    /// Each save rewrites the whole document, so saving after every segment of a long meeting
    /// writes far more than the transcript itself. New text reaches the disk within
    /// `saveInterval`; a crash before that costs no audio, because Resume transcribes the
    /// segments without text.
    private func persistIfDue() async throws {
        let wait = lastSave.map { saveInterval - $0.duration(to: .now) } ?? .zero
        guard wait > .zero else { return try await persist() }
        guard deferredSave == nil else { return }
        deferredSave = Task { [weak self] in
            try? await Task.sleep(for: wait)
            guard !Task.isCancelled else { return }
            // A failure here comes back at the next save, which reports it.
            try? await self?.persist()
        }
    }

    /// Writes text that is still waiting for its save, or waits for the save already running.
    /// Called before the app quits.
    func flush() async throws {
        if deferredSave != nil { return try await persist() }
        // The save may be the one that failed at the previous attempt to quit: try it again.
        if case .failure? = await saving?.result { try await persist() }
    }

    /// A single inference at a time. Never re-transcribe the growing meeting from the start.
    private func process(engine: any TranscriptionEngine, corrector: VocabularyCorrector) async throws {
        while let index = activeIndex {
            try Task.checkCancellation()
            let next = documents[index].segments.firstIndex(where: { $0.text == nil && $0.error == nil })
            // `pendingOperations` is only non-empty here after a deadline during a recording: the
            // engine is still inside the old inference and must not get a second one.
            if let next, pendingOperations.isEmpty {
                documents[index].status = isRecording ? "Recording and transcribing" : "Transcribing"
                let segment = documents[index].segments[next]
                let document = documents[index]
                do {
                    documents[index].segments[next].text = try await transcribe(segment, of: document, engine: engine, corrector: corrector)
                    if chunkMessage != nil, message == chunkMessage { message = nil }
                    chunkMessage = nil
                } catch {
                    documents[index].segments[next].error = error.localizedDescription
                    if MediaChunkPolicy.endsJob(error, isRecording: isRecording) { throw error }
                    if isRecording { showWhileRecording(error) }
                }
                do { try await persistIfDue() } catch {
                    // Text that could not be written must not end a meeting: the audio still to
                    // come would be lost, and the next chunk saves again.
                    guard isRecording, !(error is CancellationError) else { throw error }
                    showWhileRecording(error)
                }
            } else if isRecording {
                documents[index].status = "Recording — waiting for next audio segment"
                // Capture callbacks wake the worker, and so does an overdue inference when it
                // returns. Silence causes no periodic task wakeups and no inference until a real
                // segment arrives or recording stops.
                await withCheckedContinuation { segmentWaiter = $0 }
            } else if next != nil {
                // The recording ended with the engine still stuck; Resume finishes the rest.
                throw TranscriptionError.timedOut
            } else {
                let segments = documents[index].segments
                let failed = segments.first { $0.text == nil }
                if captureFailed {
                    documents[index].status = "Interrupted — capture error"
                } else if let failed {
                    documents[index].status = "Interrupted — audio retained"
                    message = failed.error
                } else if documents[index].isPartial == true {
                    documents[index].status = "Interrupted — audio retained"
                    message = Self.partialFileMessage
                } else {
                    documents[index].status = segments.isEmpty ? "No audio" : "Completed"
                }
                try await persist()
                return
            }
        }
    }

    /// A failed capture has already said so, and it matters more: the recording ended early.
    private func showWhileRecording(_ error: any Error) {
        guard !captureFailed else { return }
        chunkMessage = error.localizedDescription
        message = chunkMessage
    }

    /// The text of one saved chunk, "" for digital silence.
    private func transcribe(_ segment: MediaSegment, of document: MediaDocument,
                            engine: any TranscriptionEngine, corrector: VocabularyCorrector) async throws -> String {
        let archive = archive
        let samples = try await Task.detached { try archive.samples(segment, documentID: document.id) }.value
        if MediaAudioActivity.isDigitalSilence(samples) { return "" }
        let input = MediaChunkPolicy.inferenceInput(samples)
        let token = UUID()
        pendingOperations.insert(token)
        do {
            // The suspending clock stops while the Mac sleeps. With the default one, closing the
            // lid for a minute made the inference look overdue on wake.
            let text = try await TranscriptionDeadline.run(for: inferenceTimeout, sleep: { try await Task.sleep(for: $0, clock: .suspending) }, onOperationFinished: { [weak self] in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.pendingOperations.remove(token)
                    if self.worker == nil && self.pendingOperations.isEmpty && self.isBusy { self.finish() }
                    else { self.wakeSegmentWaiter() }
                }
            }) {
                try await engine.transcribe(samples: input, language: document.language)
            }
            // The inference has returned; its callback may still be waiting for the main actor.
            pendingOperations.remove(token)
            try Task.checkCancellation()
            return corrector.correct(text).trimmingCharacters(in: .whitespacesAndNewlines)
        } catch {
            if !MediaChunkPolicy.mayStillRun(after: error) { pendingOperations.remove(token) }
            throw error
        }
    }

    private static var partialFileMessage: String {
        String(localized: "Only part of this file was read. Import it again for the full transcript.",
               comment: "Files & Meetings: importing the file was interrupted before it was read to the end")
    }

    private func fail(_ error: Error) async {
        // A failed capture has already said so, and it matters more: the recording ended early.
        if !captureFailed {
            let stopped = activeIndex.map { documents[$0].isPartial == true } == true
                ? Self.partialFileMessage
                : String(localized: "Stopped. You can resume the saved audio.", comment: "Files & Meetings: processing was cancelled")
            message = error is CancellationError ? stopped : error.localizedDescription
        }
        guard let index = activeIndex else { return }
        let archive = archive
        let snapshot = documents[index]
        if let recovered = try? await Task.detached(operation: { try archive.recoverSegments(snapshot) }).value { replace(recovered) }
        if let index = activeIndex { documents[index].status = captureFailed ? "Interrupted — capture error" : "Interrupted — audio retained" }
        do { try await persist() } catch {
            message = String(localized: "Could not save the transcript: \(error.localizedDescription). Audio chunks remain in the archive folder.")
        }
    }
    private func wakeSegmentWaiter() {
        let waiter = segmentWaiter
        segmentWaiter = nil
        waiter?.resume()
    }

    private func finish() {
        worker = nil
        // Deadline/cancel finishes the UI operation, not necessarily native inference.
        // Keep the shared engine quarantined until its completion callback arrives.
        guard pendingOperations.isEmpty else {
            waitingForEngine = true
            let reason = message ?? String(localized: "Transcription stopped.")
            message = String(localized: "\(reason) Waiting for the model to stop. If it remains stuck, quit and reopen Dictari, then resume the saved audio.",
                             comment: "The argument is the previous message (why processing stopped)")
            return
        }
        if waitingForEngine { message = String(localized: "Model stopped. You can resume the saved audio.") }
        waitingForEngine = false
        isBusy = false
        isAnalyzingSpeakers = false
        speakerAnalysisProgress = nil
        wakeSegmentWaiter()
        isRecording = false
        activeID = nil
        worker = nil
        onFinished?()
    }
}
