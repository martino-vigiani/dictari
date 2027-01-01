// CohereEngineTests.swift
// Real speech through the real Cohere Nano, the way the coordinator calls it.
//
// Skipped unless the model is already on disk: unlike the default model's tests, these never
// download it. To use a copy instead of the one Dictari downloaded, put the files listed in
// ModelIntegrityManifest.json in a throwaway home and pass it as TEST_RUNNER_CFFIXED_USER_HOME.

import XCTest

/// Loads the model once for the whole test run (see SharedParakeet).
private actor SharedCohere {
    static let shared = SharedCohere()

    private var warmed: CohereEngine?

    func engine() async throws -> CohereEngine {
        if let warmed { return warmed }
        let descriptor = ModelDescriptor.descriptor(for: "cohere-nano")
        guard ModelFiles.isDownloaded(descriptor) else {
            throw XCTSkip("Cohere Nano is not in \(ModelFiles.cohereDirectory.path)")
        }
        // With the files there, a failure to load is a failure, not a skip.
        let engine = CohereEngine(displayName: descriptor.displayName)
        try await engine.warmUp { _ in }
        warmed = engine
        return engine
    }
}

final class CohereEngineTests: XCTestCase {

    func testTranscribesItalian() async throws {
        try await assertTranscribes(
            "Domani mattina devo passare in ufficio per ritirare i documenti.", voice: "Alice", language: "it")
    }

    func testTranscribesGerman() async throws {
        try await assertTranscribes(
            "Ich möchte morgen früh einen Termin bei meinem Zahnarzt vereinbaren.", voice: "Anna", language: "de")
    }

    func testTranscribesEnglish() async throws {
        try await assertTranscribes(
            "The quick brown fox jumps over the lazy dog near the river bank.", voice: "Samantha", language: "en")
    }

    /// FluidAudio's default language is English: forgetting to pass one would show here.
    func testAutoKeepsTheSpokenLanguage() async throws {
        try await assertTranscribes(
            "Domani mattina devo passare in ufficio per ritirare i documenti.", voice: "Alice", language: "auto")
    }

    func testSilenceProducesNoText() async throws {
        let engine = try await SharedCohere.shared.engine()
        let silence = [Float](repeating: 0, count: 16_000 * 2)
        for language in ["it", "auto"] {
            let text = try await engine.transcribe(samples: silence, language: language)
            XCTAssertEqual(text, "", "silence should transcribe to nothing (\(language))")
        }
        let empty = try await engine.transcribe(samples: [], language: "it")
        XCTAssertEqual(empty, "")
    }

    func testConsecutiveDictationsDoNotLeak() async throws {
        let engine = try await SharedCohere.shared.engine()
        let first = try AudioFixture.samples(
            text: "The parliament approved the budget yesterday.", voice: "Samantha")
        let second = try AudioFixture.samples(text: "My bicycle needs a new chain.", voice: "Samantha")

        let firstText = try await engine.transcribe(samples: first, language: "en")
        let secondText = try await engine.transcribe(samples: second, language: "en")

        XCTAssertGreaterThan(TranscriptMatch.wordRecall(
            expected: "parliament approved the budget", actual: firstText), 0.5, firstText)
        XCTAssertFalse(TranscriptMatch.normalize(secondText).contains("parliament"),
                       "state leaked between utterances: \"\(secondText)\"")
        XCTAssertGreaterThan(TranscriptMatch.wordRecall(
            expected: "bicycle needs a new chain", actual: secondText), 0.5, secondText)
    }

    /// One window holds 35 s. Longer audio is cut with a 5 s overlap, so the risks are a lost
    /// tail, a gap at the seam and the overlap written twice.
    func testAClipLongerThanOneWindowIsWhole() async throws {
        let engine = try await SharedCohere.shared.engine()
        let spoken = """
        Buongiorno a tutti, oggi vorrei parlarvi del progetto che stiamo portando avanti da qualche \
        mese. Abbiamo completato la prima fase dello sviluppo e i risultati sono incoraggianti. \
        La prossima settimana incontreremo il cliente per discutere le modifiche richieste. \
        Il treno per Bologna parte dal quinto binario e arriva poco dopo mezzogiorno. \
        Ho lasciato le chiavi della macchina sul tavolo della cucina, vicino alla finestra. \
        Il medico ha consigliato di camminare almeno mezz'ora al giorno e di bere più acqua. \
        Durante l'estate la biblioteca resta aperta soltanto nel pomeriggio. \
        Mia sorella ha comprato un violino usato e adesso prende lezioni ogni giovedì. \
        Il contratto di affitto scade in ottobre, quindi dobbiamo decidere entro settembre. \
        Per concludere, vi chiedo di preparare un breve riepilogo del vostro lavoro.
        """
        let samples = try AudioFixture.samples(text: spoken, voice: "Alice")
        XCTAssertGreaterThan(samples.count, 35 * 16_000, "the clip must not fit one window")

        let text = try await engine.transcribe(samples: samples, language: "it")
        XCTAssertGreaterThan(TranscriptMatch.wordRecall(expected: spoken, actual: text), 0.9, text)
        let ratio = Double(text.split(separator: " ").count) / Double(spoken.split(separator: " ").count)
        XCTAssertEqual(ratio, 1, accuracy: 0.06, "words lost or written twice: \(text)")
    }

    /// The windows decoded while speaking must give the text of a single pass, not a similar one.
    func testDecodingWhileSpeakingChangesNothingButTheWait() async throws {
        let engine = try await SharedCohere.shared.engine()
        let sentences = [
            "Buongiorno a tutti, oggi vorrei parlarvi del progetto che stiamo portando avanti.",
            "Il treno per Bologna parte dal quinto binario e arriva poco dopo mezzogiorno.",
            "Ho lasciato le chiavi della macchina sul tavolo della cucina, vicino alla finestra.",
            "Il medico ha consigliato di camminare almeno mezz'ora al giorno e di bere più acqua.",
        ]
        let block = try sentences.flatMap { try AudioFixture.samples(text: $0, voice: "Alice") }
        let samples = Array(repeating: block, count: 5).flatMap { $0 }
        XCTAssertGreaterThan(samples.count, 70 * 16_000, "at least two full windows are needed")
        let clock = ContinuousClock()

        var whole = ""
        let batch = try await clock.measure {
            whole = try await engine.transcribe(samples: samples, language: "it")
        }
        let session = engine.makeBackgroundSession(language: "it", onFinished: {})
        for start in stride(from: 0, to: samples.count, by: 1_600) {
            session.append(Array(samples[start..<min(start + 1_600, samples.count)]), at: start)
        }
        // The recording was fed far faster than speech: give the worker the time it would have had.
        try await Task.sleep(for: batch * 2)
        var early = ""
        let wait = try await clock.measure {
            early = try await session.finishDetailed(samples: samples).text
        }
        XCTAssertEqual(early, whole)
        XCTAssertLessThan(wait, batch * 0.7, "stop waited \(wait), a single pass takes \(batch)")
    }

    /// Fast speech full of numbers fills the model's output before its 35 s window ends, and
    /// FluidAudio then drops the rest: without the second reading the last sentence is missing.
    func testDenseSpeechKeepsItsEnd() async throws {
        let engine = try await SharedCohere.shared.engine()
        let dense = """
        Per la riunione servono il numero di telefono 3 0 0 1 2 3 4 5 6 7, il codice fiscale, la partita \
        IVA 0 2 3 4 5 6 7 8 9 0 1, e poi l'indirizzo di Kubernetes, PostgreSQL, Grafana, Terraform, \
        Cloudflare e Vercel, perché altrimenti non riusciamo a configurare l'infrastruttura aziendale \
        entro mercoledì quattordici gennaio duemilaventisette alle ore diciassette e quarantacinque.
        """
        let ending = "Il violino di mia sorella resta sul tavolo della cucina."
        let samples = try AudioFixture.samples(text: "\(dense) \(dense) \(ending)", voice: "Alice", rate: 400)
        XCTAssertLessThan(samples.count, 35 * 16_000, "the clip must fit one window")

        let text = try await engine.transcribe(samples: samples, language: "it")
        XCTAssertGreaterThan(TranscriptMatch.wordRecall(expected: ending, actual: text), 0.8, text)
    }

    /// The deadline cancels a slow inference; the engine is released only when it returns.
    func testCancellationStopsALongClip() async throws {
        let engine = try await SharedCohere.shared.engine()
        let speech = try AudioFixture.samples(
            text: "Domani mattina devo passare in ufficio per ritirare i documenti.", voice: "Alice")
        let long = Array(repeating: speech, count: 60).flatMap { $0 }

        let task = Task { try await engine.transcribe(samples: long, language: "it") }
        try await Task.sleep(for: .milliseconds(300))
        let cancelled = ContinuousClock.now
        task.cancel()
        do {
            _ = try await task.value
            XCTFail("expected CancellationError")
        } catch is CancellationError {}
        XCTAssertLessThan(ContinuousClock.now - cancelled, .seconds(2))

        // The same engine still works afterwards.
        let text = try await engine.transcribe(samples: speech, language: "it")
        XCTAssertGreaterThan(TranscriptMatch.wordRecall(expected: "ufficio per ritirare i documenti", actual: text), 0.6, text)
    }

    func testWordsCarryNoConfidence() async throws {
        let engine = try await SharedCohere.shared.engine()
        let samples = try AudioFixture.samples(text: "My bicycle needs a new chain.", voice: "Samantha")
        let output = try await engine.transcribeDetailed(samples: samples, language: "en")
        XCTAssertFalse(output.words.isEmpty)
        XCTAssertFalse(output.hasConfidence)
    }

    func testWarmUpIsIdempotent() async throws {
        let engine = try await SharedCohere.shared.engine()
        let started = Date()
        try await engine.warmUp { _ in }
        XCTAssertLessThan(Date().timeIntervalSince(started), 1)
    }

    private func assertTranscribes(
        _ spoken: String, voice: String, language: String,
        file: StaticString = #filePath, line: UInt = #line
    ) async throws {
        let engine = try await SharedCohere.shared.engine()
        let samples = try AudioFixture.samples(text: spoken, voice: voice)
        let text = try await engine.transcribe(samples: samples, language: language)
        XCTAssertGreaterThanOrEqual(
            TranscriptMatch.wordRecall(expected: spoken, actual: text), 0.8,
            "spoken: \(spoken)\ngot: \(text)", file: file, line: line)
    }
}
