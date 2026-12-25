import AppKit
import XCTest

/// Undo after a cancelled dictation, Try again after a failed one.
final class PillOfferTests: XCTestCase {

    private func offer(
        _ state: DictationState, discarded: Bool = false, failure: Bool = false, engineIsFree: Bool = true
    ) -> PillOffer? {
        .resolve(state: state, hasDiscardedRecording: discarded, hasRetryableFailure: failure,
                 engineIsFree: engineIsFree)
    }

    // MARK: - Which recordings Undo is for

    func testOnlyALongEnoughOrdinaryRecordingOffersUndo() {
        func offers(_ state: DictationState = .listening, conversation: Bool = false, _ seconds: Double = 5) -> Bool {
            DiscardedRecordingPolicy.offersUndo(state: state, conversationActive: conversation, duration: seconds)
        }
        XCTAssertTrue(offers())
        XCTAssertTrue(offers(.listening, 1_800))
        XCTAssertFalse(offers(.listening, 4.9), "a quick deliberate cancel stays silent")
        XCTAssertFalse(offers(conversation: true, 60))
        XCTAssertFalse(offers(.transcribing, 60))
    }

    func testASilentRecordingIsNotKept() {
        XCTAssertFalse(DiscardedRecordingPolicy.isWorthKeeping(peak: 0))
        XCTAssertFalse(DiscardedRecordingPolicy.isWorthKeeping(peak: AccidentalSession.silencePeak / 2))
        XCTAssertTrue(DiscardedRecordingPolicy.isWorthKeeping(peak: AccidentalSession.silencePeak))
    }

    // MARK: - When the button is there

    func testUndoIsOfferedOnlyWhileTheCancelledPillIsUp() {
        XCTAssertEqual(offer(.cancelled, discarded: true), .undoDiscard)
        XCTAssertNil(offer(.cancelled))
        for state in [DictationState.idle, .listening, .transcribing, .success(.inserted), .error("x")] {
            XCTAssertNil(offer(state, discarded: true), "\(state)")
        }
    }

    /// The saved recording waits for the engine, so Undo must not disappear during a rebuild.
    func testUndoDoesNotWaitForTheEngine() {
        XCTAssertEqual(offer(.cancelled, discarded: true, engineIsFree: false), .undoDiscard)
    }

    func testTryAgainAppearsWhenTheEngineIsBack() {
        XCTAssertNil(offer(.error("Model still loading"), failure: true, engineIsFree: false))
        XCTAssertEqual(offer(.error("Model still loading"), failure: true), .retryTranscription)
        XCTAssertNil(offer(.error("No speech detected")))
        XCTAssertNil(offer(.listening, failure: true))
    }

    func testTheEngineIsAskedOnlyForAFailureOnScreen() {
        var asked = 0
        func engine() -> Bool { asked += 1; return true }
        for state in [DictationState.idle, .listening, .transcribing, .success(.inserted), .cancelled] {
            _ = PillOffer.resolve(state: state, hasDiscardedRecording: true, hasRetryableFailure: true,
                                  engineIsFree: engine())
        }
        _ = PillOffer.resolve(state: .error("x"), hasDiscardedRecording: false, hasRetryableFailure: false,
                              engineIsFree: engine())
        XCTAssertEqual(asked, 0, "the pill would redraw with every step of a model load")
    }

    func testWhichFailuresAreWorthRetrying() {
        XCTAssertEqual(DictationFailure.allCases.filter(\.isWorthRetrying), [.tooFar, .modelNotReady, .transcription])
    }

    // MARK: - How long it stays

    func testAFailureStaysLongerOnlyWhenARetryIsPossibleOrNear() {
        func hold(_ retryable: Bool, free: Bool, preparing: Bool) -> Double {
            PillOffer.failureHoldSeconds(isRetryable: retryable, engineIsFree: free, engineIsBeingPrepared: preparing)
        }
        XCTAssertEqual(hold(true, free: true, preparing: false), 6)
        XCTAssertEqual(hold(true, free: false, preparing: true), 6)
        XCTAssertEqual(hold(true, free: false, preparing: false), 2)
        XCTAssertEqual(hold(false, free: true, preparing: true), 2)
        XCTAssertEqual(PillOffer.undoDiscard.holdSeconds, 5)
    }

    /// The click on ✕ leaves the pointer on the pill. It must not keep the pill up by itself.
    func testAPointerLeftOnThePillDoesNotStopTheCountdown() {
        func hover(inside: Bool, paused: Bool = false, alreadyThere: Bool) -> TranscriptPillPolicy.HoverAction {
            TranscriptPillPolicy.hoverAction(hasControls: true, writingVisible: false, pointerInside: inside,
                                             pausedByHover: paused, pointerWasAlreadyThere: alreadyThere)
        }
        XCTAssertEqual(hover(inside: true, alreadyThere: true), .none)
        XCTAssertEqual(hover(inside: true, alreadyThere: false), .pause)
        XCTAssertEqual(hover(inside: false, paused: true, alreadyThere: false), .resume)
    }

    /// A file transcription can take the engine, and the button with it, under a resting pointer.
    func testLeavingResumesTheCountdownAfterTheButtonIsGone() {
        XCTAssertEqual(TranscriptPillPolicy.hoverAction(
            hasControls: false, writingVisible: false, pointerInside: false, pausedByHover: true), .resume)
    }

    // MARK: - The keys stay free

    func testTheOfferTakesNoKeyAndNeverBlocksADictation() {
        for state in [DictationState.cancelled, .error("x")] {
            XCTAssertFalse(CancelShortcutPolicy.claimsShortcut(state: state, idleMenuExpanded: false))
            XCTAssertEqual(ToggleHotkeyAction.resolve(for: state), .start)
            XCTAssertEqual(RecoveryRetryPolicy.resolve(state: state, mediaIsBusy: false, retryIsRunning: false,
                                                       engineIsReady: true), .retry)
        }
    }

    // MARK: - Presentation

    func testSettingsInFrontDoesNotHideUndo() {
        XCTAssertFalse(PillPresentationPolicy.suppressedBySettings(
            settingsForeground: true, state: .cancelled, offerVisible: true))
    }

    func testNearCursorHoldsStillForTheButton() {
        func follows(offer: Bool) -> Bool {
            PillCursorFollowPolicy.shouldFollow(state: .cancelled, idleMenuExpanded: false, transcriptExpanded: false,
                                                writingVisible: false, pointerInsidePill: false, offerVisible: offer)
        }
        XCTAssertFalse(follows(offer: true))
        XCTAssertTrue(follows(offer: false))
    }

    func testTheHitAreaCoversTheButtonInEveryStyle() {
        func size(_ state: DictationState, _ style: PillStyle, _ offer: PillOffer?) -> CGSize {
            PillGeometry.visibleSize(state: state, style: style, idleMenuExpanded: false, transcriptExpanded: false,
                                     conversation: .none, insertedTranscript: false, writingVisible: false,
                                     writingExpanded: false, offer: offer, noSoundYet: false)
        }
        for style in PillStyle.allCases {
            XCTAssertEqual(size(.cancelled, style, .undoDiscard),
                           CGSize(width: PillGeometry.offerWidth(.undoDiscard), height: PillGeometry.messageHeight))
            XCTAssertEqual(size(.error("x"), style, .retryTranscription),
                           CGSize(width: PillGeometry.offerWidth(.retryTranscription), height: PillGeometry.messageHeight))
            XCTAssertEqual(size(.error("x"), style, nil),
                           CGSize(width: PillGeometry.errorWidth, height: PillGeometry.messageHeight))
            XCTAssertEqual(size(.cancelled, style, nil), PillGeometry.restingSize(style: style))
        }
        XCTAssertLessThanOrEqual(PillGeometry.offerWidth(.retryTranscription),
                                 PillGeometry.panelSize.width - PillGeometry.horizontalInset * 2)
    }

    /// Every translation in the catalog, measured: the message in two lines beside the whole button.
    func testEveryTranslationFitsBesideItsButton() throws {
        let catalog = try Catalog()
        let messages = ["Too far from the mic", "Model still loading", "Transcription timed out",
                        "Transcription did not finish"]
        for language in Catalog.languages {
            let button = Self.width(catalog.text("Try again", language), .semibold)
            // Paddings, icon and the two gaps of `PillOfferView`.
            let room = PillGeometry.offerWidth(.retryTranscription) - 14 - 6 - 16 - 8 * 2
                - PillGeometry.offerButtonPadding * 2 - button
            for message in messages {
                let text = catalog.text(message, language)
                XCTAssertLessThanOrEqual(Self.lines(text, width: room), 2, "\(language): \(text)")
            }
            // Before the engine is back, and for the failures with no button: the plain error pill.
            let plainRoom = PillGeometry.errorWidth - 13 * 2 - 16 - 6
            for message in messages + ["Copy failed — transcript remains in History"] {
                let text = catalog.text(message, language)
                XCTAssertLessThanOrEqual(Self.lines(text, width: plainRoom), 2, "\(language): \(text)")
            }
            let undo = Self.width(catalog.text("Undo", language), .semibold)
            let undoRoom = PillGeometry.offerWidth(.undoDiscard) - 14 - 6 - 8
                - PillGeometry.offerButtonPadding * 2 - undo
            let discarded = catalog.text("Discarded", language)
            XCTAssertLessThanOrEqual(Self.width(discarded, .medium), undoRoom, "\(language): \(discarded)")
        }
    }

    // MARK: - No sound yet

    func testNoSoundYetIsOnlyForAnOrdinaryRecordingThatHearsNothing() {
        func shows(_ state: DictationState, conversation: Bool = false, silent: Bool = true) -> Bool {
            NoSoundYetPolicy.shows(state: state, conversationActive: conversation, inputIsSilent: silent)
        }
        XCTAssertTrue(shows(.listening))
        XCTAssertFalse(shows(.listening, silent: false))
        XCTAssertFalse(shows(.listening, conversation: true))
        for state in [DictationState.idle, .transcribing, .cancelled, .success(.inserted), .error("x")] {
            XCTAssertFalse(shows(state), "\(state)")
        }
    }

    func testOnlyTheCompactPillGrowsForNoSoundYet() {
        func size(_ style: PillStyle, _ noSound: Bool) -> CGSize {
            PillGeometry.visibleSize(state: .listening, style: style, idleMenuExpanded: false,
                                     transcriptExpanded: false, conversation: .none, insertedTranscript: false,
                                     writingVisible: false, writingExpanded: false, offer: nil, noSoundYet: noSound)
        }
        XCTAssertEqual(size(.compact, true),
                       CGSize(width: PillGeometry.noSoundListeningWidth, height: PillGeometry.listeningHeight))
        XCTAssertEqual(size(.compact, false).width, PillGeometry.listeningWidth)
        XCTAssertEqual(size(.expanded, true), size(.expanded, false))
        XCTAssertEqual(size(.orb, true), size(.orb, false))
    }

    func testNoSoundYetFitsBetweenTheButtonsInEveryLanguage() throws {
        let catalog = try Catalog()
        // Side paddings, the two buttons and their gaps, the symbol and its gap in `PillView`.
        let room = PillGeometry.noSoundListeningWidth - 5 * 2 - 30 * 2 - 6 * 2 - 14 - 5
        for language in Catalog.languages {
            let text = catalog.text("No sound yet", language)
            XCTAssertLessThanOrEqual(Self.lines(text, width: room), 2, "\(language): \(text)")
        }
    }

    private struct Catalog {
        static let languages = ["en", "it", "de", "fr", "es", "pt", "ru", "uk"]
        private let strings: [String: Any]

        init() throws {
            let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
                .appendingPathComponent("Sources/Dictari/Resources/Localizable.xcstrings")
            let root = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any]
            strings = try XCTUnwrap(root?["strings"] as? [String: Any])
        }

        /// The key itself where a language has no translation, as at run time.
        func text(_ key: String, _ language: String) -> String {
            let localizations = (strings[key] as? [String: Any])?["localizations"] as? [String: Any]
            let unit = (localizations?[language] as? [String: Any])?["stringUnit"] as? [String: Any]
            return unit?["value"] as? String ?? key
        }
    }

    private static func attributed(_ text: String, _ weight: NSFont.Weight) -> NSAttributedString {
        NSAttributedString(string: text, attributes: [.font: NSFont.systemFont(ofSize: 11, weight: weight)])
    }

    private static func width(_ text: String, _ weight: NSFont.Weight) -> CGFloat {
        ceil(attributed(text, weight).size().width)
    }

    private static func lines(_ text: String, width: CGFloat) -> Int {
        let string = attributed(text, .medium)
        let height = string.boundingRect(with: CGSize(width: width, height: .greatestFiniteMagnitude),
                                         options: [.usesLineFragmentOrigin, .usesFontLeading]).height
        return Int((height / string.size().height).rounded())
    }
}
