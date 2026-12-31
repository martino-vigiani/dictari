// CohereEngine.swift
// Dictari — on-device TranscriptionEngine backed by Cohere Transcribe 2.0 Nano via FluidAudio.
//
// An optional model, never the default. On the clips made for the benchmark it makes about a third fewer word
// errors than Parakeet v3, nearly all of the gain in Italian, and it takes about twice as long
// (docs/research/2026-12-25-model-benchmark.md). It covers 14 languages; Russian and Ukrainian
// are not among them (`ModelDescriptor.missingLanguages`).
//
// It is an encoder-decoder with a fixed 35 s window, like Whisper and unlike Parakeet: one
// second of audio costs as much encoder time as thirty-five.
//
// Concurrency: same shape as ParakeetEngine, an actor owning the model state, with
// `transcribe` running off-actor.

import Foundation
import FluidAudio

/// Transcription backend for Cohere Transcribe 2.0 Nano.
/// One instance per loaded model; build a new engine to switch models.
final actor CohereEngine: TranscriptionEngine {

    /// Human-readable name of the model this engine was built for.
    private let displayName: String

    private struct Loaded: Sendable {
        let pipeline: CoherePipeline
        let models: CoherePipeline.LoadedModels
    }

    /// The loaded Core ML models, set once in `warmUp`.
    ///
    /// `nonisolated(unsafe)`: mirrors the invariant documented on `WhisperKitEngine.pipe` —
    /// each engine instance is warmed exactly once (a single write of `loaded`) and
    /// `AppCoordinator` only calls `transcribe` after warm-up has completed. Switching models
    /// builds a brand-new engine, so this is never re-written on a live instance.
    private nonisolated(unsafe) var loaded: Loaded?

    /// Guards against concurrent `warmUp` calls racing to build the pipeline.
    private var warmUpTask: Task<Void, Error>?

    init(displayName: String) {
        self.displayName = displayName
    }

    // MARK: - TranscriptionEngine

    func warmUp(progress: @escaping @Sendable (Double) -> Void) async throws {
        if loaded != nil { return }

        if let existing = warmUpTask {
            try await withTaskCancellationHandler {
                try await existing.value
            } onCancel: {
                existing.cancel()
            }
            return
        }

        let task = Task { () throws -> Void in
            try await self.performWarmUp(progress: progress)
        }
        warmUpTask = task

        do {
            try await withTaskCancellationHandler {
                try await task.value
            } onCancel: {
                task.cancel()
            }
            warmUpTask = nil
        } catch {
            task.cancel()
            warmUpTask = nil
            throw error
        }
    }

    // `transcribeDetailed` keeps the protocol's default: words with no score. The model gives
    // none, and the word timestamp heads that would add one are another download and another
    // pass on the stop→inject path.
    //
    // `nonisolated` for the same reason as ParakeetEngine: keep the inference call out of the
    // actor's isolation domain. The decode loop checks for cancellation at every token, so a
    // dictation the deadline gave up on returns, and leaves quarantine, within one encoder pass.
    nonisolated func transcribe(samples: [Float], language: String) async throws -> String {
        try await transcribe(samples: samples, language: language, reuse: nil)
    }

    /// `reuse` remembers the windows of one recording that is read more than once as it grows.
    private nonisolated func transcribe(
        samples: [Float], language: String, reuse: CohereWindowReuseContext?
    ) async throws -> String {
        guard let loaded else { throw TranscriptionError.notReady }
        guard !samples.isEmpty else { return "" }

        let hint = Self.languageHint(for: language, spoken: SpokenLanguages.current.withLock { $0 })
        func decode(_ audio: [Float], reuse: CohereWindowReuseContext? = nil) async throws -> (text: String, lostItsEnd: Bool) {
            // Up to 35 s is one window; longer audio is cut every 30 s and stitched on the 5 s
            // overlap. `language` defaults to English in FluidAudio, so it is always passed.
            // Verbatim: Dictari delivers what was said.
            let result = try await loaded.pipeline.transcribeLong(
                audio: audio, models: loaded.models, language: hint, transcriptMode: .verbatim,
                reuse: reuse
            )
            return (result.text.trimmingCharacters(in: .whitespacesAndNewlines), result.cappedWindows > 0)
        }

        do {
            let whole = try await decode(samples, reuse: reuse)
            guard whole.lostItsEnd else { return whole.text }
            // A window writes at most 251 tokens, and FluidAudio drops what does not fit. Fast
            // speech full of numbers gets there in under 35 s, so read it again in short pieces.
            var texts: [String] = []
            for piece in Self.shortPieces(of: samples) {
                texts.append(try await decode(Array(samples[piece])).text)
            }
            return texts.filter { !$0.isEmpty }.joined(separator: " ")
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw TranscriptionError.inferenceFailed(error.localizedDescription)
        }
    }

    /// Cuts of at most 15 s, each at the quietest tenth of a second of the 5 s before its limit.
    /// None is shorter than 5 s unless the audio is: a scrap of silence invites invented text.
    nonisolated static func shortPieces(of samples: [Float]) -> [Range<Int>] {
        let longest = 15 * 16_000, search = 5 * 16_000, frame = 1_600
        var pieces: [Range<Int>] = []
        var start = 0
        while samples.count - start > longest {
            let limit = start + min(longest, (samples.count - start + search) / 2)
            let quietest = stride(from: limit - search, to: limit, by: frame).min { a, b in
                energy(samples[a..<(a + frame)]) < energy(samples[b..<(b + frame)])
            }
            let cut = (quietest ?? limit - frame) + frame / 2
            pieces.append(start..<cut)
            start = cut
        }
        return pieces + [start..<samples.count]
    }

    private nonisolated static func energy(_ samples: ArraySlice<Float>) -> Float {
        samples.reduce(0) { $0 + $1 * $1 }
    }

    /// Map our ISO 639-1 setting onto the model's language token; `nil` lets it detect.
    ///
    /// Naming the language does not change the word error rate (6.1 % both ways on 244 clips),
    /// but it matters when there is little or nothing to hear: text invented on 18 clips without
    /// speech went from 7 to 3. So "auto" names the language whenever only one of the spoken
    /// languages is possible for this model. `SpokenLanguages.resolve` already does it for a
    /// single spoken language; what is added here is a second one the model does not know.
    ///
    /// A pinned language the model does not know falls back to detection rather than to a wrong
    /// name. Settings says beforehand that the model does not cover it.
    nonisolated static func languageHint(
        for code: String, spoken: [String]
    ) -> CohereAsrConfig.Language? {
        guard SpokenLanguages.isAuto(code) else {
            return CohereAsrConfig.Language(rawValue: SpokenLanguages.baseCode(code))
        }
        let possible = Set(spoken.compactMap(CohereAsrConfig.Language.init(rawValue:)))
        return possible.count == 1 ? possible.first : nil
    }

    func currentModelName() async -> String { displayName }

    /// The model itself takes anything from 10 ms, but with so little to hear it guesses. The
    /// floor is Parakeet's, so a mis-tap is treated the same with either model.
    nonisolated var minimumSamples: Int { BackgroundTranscriptionSession.minimumDecodeSamples }

    /// A Retry, a conversation or a window that failed early reads the whole recording after stop:
    /// 10 minutes took 16 s on a busy M5. A fixed 30 s would fail a long one every time.
    nonisolated func inferenceLimit(sampleCount: Int) -> Duration {
        .seconds(30 + sampleCount / (10 * 16_000))
    }

    // `supportsStreaming` stays at the protocol's `false`: every pass costs a whole 35 s window, so
    // re-transcribing for a live preview is ruinous.

    /// Full windows are decoded while the user speaks, never single phrases: those are short clips
    /// with less context, where this model invents text. The text is the same; the wait after two
    /// minutes of speech went from 2.5 s to 0.6 s (docs/research/2026-12-31-model-benchmark.md).
    nonisolated var supportsBackgroundTranscription: Bool { true }

    /// The most `CohereWindowReuseContext` can remember: 16 minutes of speech. What comes after is
    /// read at stop.
    private static let rememberedWindows = 32

    nonisolated func makeBackgroundSession(
        language: String, onFinished: @escaping @Sendable () -> Void
    ) -> any IncrementalTranscriptionSession {
        let reuse = CohereWindowReuseContext(maximumEntries: Self.rememberedWindows)
        // Named Japanese and Chinese are cut at pauses instead, in up to three pieces a minute:
        // windows decoded early would not be the ones needed at stop.
        let cutAtPauses = ["ja", "zh"].contains(SpokenLanguages.baseCode(language))
        return WindowedTranscriptionSession(
            windows: .init(limit: cutAtPauses ? 0 : Self.rememberedWindows),
            decode: { [self] samples in
                TranscriptionOutput.unscored(
                    try await transcribe(samples: samples, language: language, reuse: reuse))
            },
            onFinished: onFinished
        )
    }

    // MARK: - Warm-up implementation

    private func performWarmUp(progress: @escaping @Sendable (Double) -> Void) async throws {
        if loaded != nil { return }

        progress(0)

        let directory = ModelFiles.cohereDirectory
        let manifestModelID = ModelFiles.cohereManifestModelID
        do {
            // Every manifest file from the pinned revision, never FluidAudio's own downloader.
            // Download is mapped to 0...0.9; loading and the ANE warm-up own the rest.
            try await ModelFiles.ensureBundledModel(
                modelID: manifestModelID,
                directory: directory,
                progress: { p in progress(min(max(p, 0), 1) * 0.9) }
            )
        } catch {
            throw TranscriptionError.fetchingModel(error)
        }
        try Task.checkCancellation()

        // `loadModels` opens local files only: it neither downloads nor deletes. It picks the
        // newest encoder it finds in the folder, but the gate refuses unlisted bundles, so that
        // can only be the reviewed one. Naming the decoder turns off its fallback to older files.
        // Both models stay off the GPU (FluidAudio's default), where the encoder would take
        // gigabytes of memory.
        let models: CoherePipeline.LoadedModels
        do {
            models = try await ModelFiles.withBundledVerification(
                modelID: manifestModelID, directory: directory
            ) {
                try await CoherePipeline.loadModels(
                    encoderDir: directory, decoderDir: directory, vocabDir: directory,
                    model: .transcribe2Nano, decoderVariant: .v5Int8, wordTimestamps: false
                )
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw TranscriptionError.modelUnavailable(error.localizedDescription)
        }
        try Task.checkCancellation()

        // Compile the ANE graph with a short dummy inference so the first real dictation is
        // not the one that pays for it. Failure is non-fatal.
        let pipeline = CoherePipeline()
        let silence = [Float](repeating: 0, count: 16_000 / 2)
        _ = try? await pipeline.transcribeLong(audio: silence, models: models, language: nil)
        try Task.checkCancellation()

        loaded = Loaded(pipeline: pipeline, models: models)
        progress(1)
    }
}
