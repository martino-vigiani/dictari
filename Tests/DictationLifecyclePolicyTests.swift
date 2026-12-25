import XCTest

/// The coordinator is not in this target; these are the decisions it only executes.
final class DictationLifecyclePolicyTests: XCTestCase {

    // MARK: - A model that becomes ready while the user is speaking

    /// Regression: a dictation started while the model was loading failed at any length, because
    /// the engine that had just finished loading waited for the dictation to end.
    func testAFreshEngineIsActivatedDuringARecordingThatHasNone() {
        XCTAssertEqual(activation(.listening, currentEngineIsReady: false), .activateNow)
        XCTAssertEqual(activation(.transcribing, currentEngineIsReady: false), .activateNow)
    }

    func testAFreshEngineNeverReplacesAReadyOneMidRecording() {
        XCTAssertEqual(activation(.listening, currentEngineIsReady: true), .deferUntilIdle)
        XCTAssertEqual(activation(.idle, currentEngineIsReady: true), .activateNow)
    }

    func testAFreshEngineStillWaitsForWorkOnTheOldOne() {
        XCTAssertEqual(activation(.listening, currentEngineIsReady: false, inference: true), .deferUntilIdle)
        XCTAssertEqual(activation(.listening, currentEngineIsReady: false, quarantined: true), .deferUntilIdle)
        XCTAssertEqual(activation(.listening, currentEngineIsReady: false, media: true), .deferUntilIdle)
    }

    func testAPendingModelIsDrainedForARecordingWithoutAnEngine() {
        var lifecycle = PreparedModelActivationLifecycle()
        lifecycle.stage()
        XCTAssertEqual(lifecycle.lifecycleChanged(
            dictationState: .listening, mediaIsBusy: false, hasActiveInference: false,
            hasQuarantinedInference: false, currentEngineIsReady: true), .wait)
        XCTAssertEqual(lifecycle.lifecycleChanged(
            dictationState: .listening, mediaIsBusy: false, hasActiveInference: false,
            hasQuarantinedInference: false, currentEngineIsReady: false), .drainExactlyOnce)
        XCTAssertFalse(lifecycle.hasPending)
    }

    // MARK: - The toggle shortcut just after an automatic stop

    /// Regression: the press meant to stop, a moment after silence already had, opened the
    /// microphone again.
    func testAPressRightAfterAnAutomaticStopIsNotAStart() {
        for state in [DictationState.success(.pastedUnverified), .idle, .error("No speech detected")] {
            XCTAssertEqual(ToggleHotkeyAction.resolve(for: state, sinceAutoStop: .milliseconds(300)), .ignore)
            XCTAssertEqual(ToggleHotkeyAction.resolve(for: state, sinceAutoStop: .seconds(2)), .start)
            XCTAssertEqual(ToggleHotkeyAction.resolve(for: state, sinceAutoStop: nil), .start)
        }
        XCTAssertEqual(ToggleHotkeyAction.resolve(for: .listening, sinceAutoStop: .milliseconds(300)), .stop)
    }

    // MARK: - Starting next to a text revision

    /// Regression: the shortcut did nothing, without a word, while Apple Intelligence was busy.
    func testARunningRevisionNeverBlocksAnOrdinaryDictation() {
        XCTAssertEqual(start(.success(.inserted), revise: false, editorRevision: true), .start)
        XCTAssertEqual(start(.idle, revise: true, editorRevision: false), .start)
    }

    func testACorrectionSaysWhyItCannotStart() {
        XCTAssertEqual(start(.idle, revise: true, editorRevision: true), .refuseRevision)
    }

    func testNothingStartsOverARecordingAConversationOrAFileJob() {
        XCTAssertEqual(start(.listening, revise: true, editorRevision: true), .ignore)
        XCTAssertEqual(start(.transcribing, revise: false), .ignore)
        XCTAssertEqual(start(.idle, revise: false, media: true), .ignore)
        XCTAssertEqual(start(.idle, revise: false, conversation: true), .ignore)
    }

    // MARK: - Retry of a saved recording

    /// Regression: Retry was ignored for as long as the pill showed the previous result.
    func testRetryWorksWhileThePillStillShowsThePreviousOutcome() {
        XCTAssertEqual(retry(.success(.copiedToClipboard)), .retry)
        XCTAssertEqual(retry(.error("No speech detected")), .retry)
        XCTAssertEqual(retry(.idle), .retry)
    }

    func testRetryNeverRunsOverADictationOrAnotherRetry() {
        XCTAssertEqual(retry(.listening), .ignore)
        XCTAssertEqual(retry(.transcribing), .ignore)
        XCTAssertEqual(retry(.success(.copiedToClipboard), retryIsRunning: true), .ignore)
        XCTAssertEqual(retry(.listening, engineIsReady: false), .ignore)
    }

    func testRetryWithoutAModelIsExplained() {
        XCTAssertEqual(retry(.idle, engineIsReady: false), .modelNotReady)
    }

    // MARK: - A paste check that answers late

    /// Regression: with "Always show" off the pill had left the screen and never came back.
    func testAPasteThatDidNotLandReopensThePill() {
        XCTAssertEqual(LateVerificationPresentation.resolve(state: .idle, refined: .copiedToClipboard), .reopen)
        XCTAssertEqual(LateVerificationPresentation.resolve(
            state: .success(.pastedUnverified), refined: .copiedToClipboard), .reopen)
    }

    func testAGoodPasteNeverReopensThePill() {
        XCTAssertEqual(LateVerificationPresentation.resolve(
            state: .success(.pastedUnverified), refined: .inserted), .update)
        XCTAssertEqual(LateVerificationPresentation.resolve(state: .idle, refined: .inserted), .ignore)
    }

    func testANewerDictationOwnsThePill() {
        for state in [DictationState.listening, .transcribing, .success(.copiedToClipboard), .error("x")] {
            XCTAssertEqual(LateVerificationPresentation.resolve(state: state, refined: .copiedToClipboard), .ignore)
        }
    }

    // MARK: - Helpers

    private func activation(
        _ state: DictationState, currentEngineIsReady: Bool,
        inference: Bool = false, quarantined: Bool = false, media: Bool = false
    ) -> PreparedModelActivationPolicy {
        .resolve(dictationState: state, mediaIsBusy: media, hasActiveInference: inference,
                 hasQuarantinedInference: quarantined, currentEngineIsReady: currentEngineIsReady)
    }

    private func start(
        _ state: DictationState, revise: Bool, editorRevision: Bool = false,
        media: Bool = false, conversation: Bool = false
    ) -> DictationStartPolicy {
        .resolve(state: state, mediaIsBusy: media, conversationActive: conversation,
                 revise: revise, editorRevisionIsRunning: editorRevision)
    }

    private func retry(
        _ state: DictationState, retryIsRunning: Bool = false, engineIsReady: Bool = true
    ) -> RecoveryRetryPolicy {
        .resolve(state: state, mediaIsBusy: false, retryIsRunning: retryIsRunning, engineIsReady: engineIsReady)
    }
}
