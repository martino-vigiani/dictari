// CohereModelTests.swift
// Cohere Nano without the model: catalog entry, pinned files, language mapping. The checks that
// run real speech through it are in CohereEngineTests.

import FluidAudio
import XCTest

final class CohereModelTests: XCTestCase {
    private var descriptor: ModelDescriptor { ModelDescriptor.descriptor(for: "cohere-nano") }

    // MARK: - Catalog

    func testIsAnOptionalChoiceRightAfterAccurate() throws {
        let ids = ModelDescriptor.curated.map(\.id)
        let accurate = try XCTUnwrap(ids.firstIndex(of: "parakeet-ultra"))
        XCTAssertEqual(ids[accurate + 1], "cohere-nano")
        XCTAssertEqual(descriptor.backend, .cohere)
        XCTAssertFalse(descriptor.isDefault)
        XCTAssertEqual(SettingsData().activeModelID, "parakeet-v3")
        XCTAssertFalse(descriptor.supportsLiveTranscriptPreview)
    }

    /// The warning in Settings must name exactly what the model lacks: a language added to
    /// Dictari, or to the model by a FluidAudio update, has to fail here.
    func testMissingLanguagesAreTheDictationLanguagesTheModelDoesNotKnow() {
        let known = Set(CohereAsrConfig.Language.allCases.map(\.rawValue))
        XCTAssertEqual(descriptor.missingLanguages, SpokenLanguages.supportedCodes.subtracting(known))
        XCTAssertEqual(descriptor.missingLanguages, ["ru", "uk"])
        for model in ModelDescriptor.curated where model.backend != .cohere {
            XCTAssertTrue(model.missingLanguages.isEmpty, model.id)
        }
    }

    // MARK: - Files

    func testManifestPinsOnlyTheFilesTheEngineOpens() throws {
        let data = try ModelFiles.bundledManifestData()
        let model = try ModelFiles.validatedModel(modelID: descriptor.whisperKitName, manifestData: data)
        XCTAssertEqual(model.repository, "FluidInference/cohere-transcribe-2.0-nano-coreml")
        XCTAssertEqual(model.revision, "e7abe35295a4d6e7cea3d8c81655f7223f10b31f")

        // FluidAudio picks files by name. A renamed one must not turn into a failed warm-up.
        let names = ModelNames.CohereTranscribe.self
        XCTAssertEqual(Set(model.files.compactMap { $0.path.split(separator: "/").first.map(String.init) }), [
            names.encoderV3CompiledFile, names.crossKVCompiledFile,
            CoherePipeline.DecoderVariant.v5Int8.compiledFileName, "vocab.json",
        ])
        XCTAssertEqual(
            try ModelFiles.pinnedDownloadURL(
                modelID: descriptor.whisperKitName, path: "vocab.json", manifestData: data
            ).absoluteString,
            "https://huggingface.co/FluidInference/cohere-transcribe-2.0-nano-coreml/resolve/e7abe35295a4d6e7cea3d8c81655f7223f10b31f/q8/vocab.json"
        )
    }

    func testAnInterruptedDownloadIsNotOfferedAsReady() throws {
        let model = try ModelFiles.validatedModel(
            modelID: descriptor.whisperKitName, manifestData: ModelFiles.bundledManifestData()
        )
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("dictari-cohere-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: folder) }

        // Sparse files: the right sizes without writing 454 MB.
        func write(_ file: ModelFiles.IntegrityFile, size: Int64) throws {
            let url = folder.appendingPathComponent(file.path)
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            FileManager.default.createFile(atPath: url.path, contents: nil)
            let handle = try FileHandle(forWritingTo: url)
            try handle.truncate(atOffset: UInt64(size))
            try handle.close()
        }
        for file in model.files.dropLast() { try write(file, size: file.size) }
        XCTAssertFalse(ModelFiles.isComplete(folder, files: model.files), "one file has not arrived")

        let last = try XCTUnwrap(model.files.last)
        try write(last, size: last.size - 1)
        XCTAssertFalse(ModelFiles.isComplete(folder, files: model.files), "one file is cut short")

        try write(last, size: last.size)
        XCTAssertTrue(ModelFiles.isComplete(folder, files: model.files))
    }

    // MARK: - Language

    func testANamedLanguageIsPassedOn() {
        for (code, language) in [("it", CohereAsrConfig.Language.italian), ("de", .german),
                                 ("en", .english), ("es", .spanish), ("fr", .french),
                                 ("pt", .portuguese), ("pt-BR", .portuguese)] {
            XCTAssertEqual(CohereEngine.languageHint(for: code, spoken: ["en", "ru"]), language, code)
        }
    }

    func testAutoNamesTheOnlySpokenLanguageTheModelKnows() {
        XCTAssertEqual(CohereEngine.languageHint(for: "auto", spoken: ["it"]), .italian)
        XCTAssertEqual(CohereEngine.languageHint(for: "", spoken: ["ru", "de", "uk"]), .german)
    }

    func testAutoLetsTheModelDetectWhenThereIsAChoice() {
        XCTAssertNil(CohereEngine.languageHint(for: "auto", spoken: ["it", "en"]))
        XCTAssertNil(CohereEngine.languageHint(for: "auto", spoken: []))
        XCTAssertNil(CohereEngine.languageHint(for: "auto", spoken: ["ru"]))
    }

    /// FluidAudio's own default is English, which would turn Russian into invented English.
    func testAnUnsupportedLanguageFallsBackToDetection() {
        XCTAssertNil(CohereEngine.languageHint(for: "ru", spoken: ["ru", "en"]))
        XCTAssertNil(CohereEngine.languageHint(for: "uk", spoken: ["it"]))
    }

    // MARK: - Long and dense audio

    /// The pieces must cover the audio once, be short enough for the output limit, and cut in pauses.
    func testShortPiecesCoverTheAudioAndCutInPauses() {
        XCTAssertEqual(CohereEngine.shortPieces(of: [0.1, 0.2]), [0..<2])
        for seconds in [15.0, 15.1, 20, 34.9, 35, 61.3] {
            var audio = [Float](repeating: 0.5, count: Int(seconds * 16_000))
            // A 0.3 s pause every 3 s, so every search range holds one.
            for start in stride(from: 40_000, to: audio.count - 4_800, by: 48_000) {
                for index in start..<(start + 4_800) { audio[index] = 0 }
            }
            let pieces = CohereEngine.shortPieces(of: audio)
            XCTAssertEqual(pieces.first?.lowerBound, 0)
            XCTAssertEqual(pieces.last?.upperBound, audio.count)
            for (piece, next) in zip(pieces, pieces.dropFirst()) {
                XCTAssertEqual(piece.upperBound, next.lowerBound)
                XCTAssertEqual(audio[piece.upperBound], 0, "\(seconds) s cut inside speech")
            }
            XCTAssertTrue(pieces.allSatisfy { (5 * 16_000...15 * 16_000).contains($0.count) },
                          "\(seconds) s: \(pieces)")
        }
    }

    /// Cohere decodes everything after the stop. With the others' fixed limit a long recording
    /// would time out, and so would every Retry of it.
    func testOnlyCohereGetsMoreTimeForALongRecording() {
        let twentyMinutes = 20 * 60 * 16_000
        let cohere: any TranscriptionEngine = CohereEngine(displayName: "cold")
        let parakeet: any TranscriptionEngine = ParakeetEngine(displayName: "cold")
        XCTAssertEqual(cohere.inferenceLimit(sampleCount: 16_000), .seconds(30))
        XCTAssertEqual(cohere.inferenceLimit(sampleCount: twentyMinutes), .seconds(150))
        XCTAssertEqual(parakeet.inferenceLimit(sampleCount: twentyMinutes), .seconds(30))
    }

    // MARK: - Engine

    func testColdEngineRefusesWorkAndPromisesNoLiveText() async throws {
        let cold = CohereEngine(displayName: "cold")
        do {
            _ = try await cold.transcribe(samples: [0.1, 0.2, 0.3], language: "en")
            XCTFail("expected notReady")
        } catch let error as TranscriptionError {
            guard case .notReady = error else { return XCTFail("expected notReady, got \(error)") }
        }
        XCTAssertFalse(cold.supportsStreaming)
        XCTAssertTrue(cold.supportsBackgroundTranscription, "full windows are decoded while speaking")
        XCTAssertThrowsError(try cold.startStream(language: "it"))
    }
}
