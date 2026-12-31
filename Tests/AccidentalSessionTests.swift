import XCTest

final class AccidentalSessionTests: XCTestCase {
    private let normal = ProximityFilter.normal.minimumSpeechLevel

    // Regression: a quick open-and-close flashed "Too far from the mic".
    func testQuickOpenAndCloseWithoutVoiceIsAccidental() {
        XCTAssertTrue(AccidentalSession.isAccidental(
            duration: 0.8, peak: 0.02, speechLevel: 0.01, minimumSpeechLevel: normal))
    }

    func testQuickOpenAndCloseInSilenceIsAccidentalEvenWithTheFilterOff() {
        XCTAssertTrue(AccidentalSession.isAccidental(
            duration: 0.8, peak: 0.001, speechLevel: 0, minimumSpeechLevel: 0))
    }

    func testMisTapIsAccidentalWhateverItCaptured() {
        XCTAssertTrue(AccidentalSession.isAccidental(
            duration: 0.2, peak: 0.5, speechLevel: 0.4, minimumSpeechLevel: normal))
    }

    func testShortButLoudOneWordDictationIsKept() {
        XCTAssertFalse(AccidentalSession.isAccidental(
            duration: 0.8, peak: 0.4, speechLevel: 0.2, minimumSpeechLevel: normal))
    }

    func testLongerQuietSessionStillReportsItsRejection() {
        XCTAssertFalse(AccidentalSession.isAccidental(
            duration: 3, peak: 0.02, speechLevel: 0.01, minimumSpeechLevel: normal))
    }

    /// Regression: a tap too short for the engine became an error and a recording no Retry could use.
    func testATapShorterThanTheEngineAcceptsIsAccidental() {
        func isAccidental(duration: Double, samples: Int, minimum: Int) -> Bool {
            AccidentalSession.isAccidental(duration: duration, peak: 0.1, speechLevel: 0.5, minimumSpeechLevel: normal,
                                           sampleCount: samples, minimumSamples: minimum)
        }
        XCTAssertTrue(isAccidental(duration: 0.38, samples: 4_500, minimum: 4_800))
        XCTAssertFalse(isAccidental(duration: 0.38, samples: 5_600, minimum: 4_800))
        XCTAssertFalse(isAccidental(duration: 0.38, samples: 4_500, minimum: 0), "Whisper has no such minimum")
        XCTAssertFalse(isAccidental(duration: 3, samples: 4_500, minimum: 4_800), "A long session is no tap")
    }

    /// Regression: a phrase spoken before the headphones' microphone woke up vanished silently.
    func testAShortPhraseIntoASleepingMicrophoneIsReported() {
        XCTAssertFalse(AccidentalSession.isAccidental(
            duration: 1, peak: 0, speechLevel: 0, minimumSpeechLevel: normal,
            sampleCount: 16_000, minimumSamples: 4_800, inputDelivered: false))
        XCTAssertTrue(AccidentalSession.isAccidental(
            duration: 0.2, peak: 0, speechLevel: 0, minimumSpeechLevel: normal, inputDelivered: false))
    }

    func testEmptyTranscriptIsAccidentalOnlyWhenShort() {
        XCTAssertTrue(AccidentalSession.isAccidental(duration: 1.0, transcriptIsEmpty: true))
        XCTAssertFalse(AccidentalSession.isAccidental(duration: 4.0, transcriptIsEmpty: true))
        XCTAssertFalse(AccidentalSession.isAccidental(duration: 1.0, transcriptIsEmpty: false))
    }

    /// 31 Dec 2026: a one-second tap with only room noise was pasted as "Yeah.".
    func testABriefFaintYeahIsNoise() {
        for text in ["Yeah. ", "yeah", "Mm-hmm.", "Okay."] {
            XCTAssertTrue(AccidentalSession.isNoiseWord(text, duration: 1.02, speechLevel: 0.115), text)
        }
        XCTAssertFalse(AccidentalSession.isNoiseWord("Yeah.", duration: 0.63, speechLevel: 0.235), "spoken")
        XCTAssertFalse(AccidentalSession.isNoiseWord("Yeah.", duration: 2, speechLevel: 0.115), "not a tap")
        for text in ["No.", "Sì.", "Yeah, no.", ""] {
            XCTAssertFalse(AccidentalSession.isNoiseWord(text, duration: 1, speechLevel: 0.115), text)
        }
    }
}
