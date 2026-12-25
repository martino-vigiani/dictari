import XCTest

/// Whether a paste landed, judged from what the field answered before and after it. The answer
/// decides when the user's old clipboard goes back, so "no answer" must never read as "changed".
final class PasteObservationTests: XCTestCase {

    private func signature(_ count: Int?, _ location: Int?) -> FieldSignature {
        FieldSignature(characterCount: count, selection: location.map { .init(location: $0, length: 0) })
    }

    private func decide(_ before: FieldSignature, _ now: FieldReading, at elapsed: Double) -> PasteObservation? {
        PasteObservation.decide(before: before, now: now, elapsed: elapsed, grace: 0.5, budget: 1.5)
    }

    func testAChangedFieldConfirmsAtOnce() {
        XCTAssertEqual(decide(signature(12, 12), .signature(signature(20, 20)), at: 0), .confirmed)
        XCTAssertEqual(decide(signature(12, 12), .signature(signature(12, 3)), at: 0), .confirmed)
        XCTAssertEqual(decide(signature(nil, 12), .signature(signature(nil, 20)), at: 0), .confirmed)
    }

    /// Regression: an app that stalled as ⌘V arrived was reported as "confirmed", the old
    /// clipboard went back, and the app pasted that when it woke up.
    func testAnAppThatDoesNotAnswerIsNotAConfirmation() {
        XCTAssertNil(decide(signature(12, 12), .noAnswer, at: 0.2))
        XCTAssertNil(decide(signature(12, 12), .noAnswer, at: 1.4))
        XCTAssertEqual(decide(signature(12, 12), .noAnswer, at: 1.6), .stalled)
    }

    func testAStalledAppKeepsTheTranscriptOnTheClipboard() {
        XCTAssertTrue(PasteObservation.stalled.leavesTranscriptOnClipboard)
        XCTAssertNotEqual(PasteObservation.stalled.outcome, .confirmed)
        XCTAssertNotEqual(PasteObservation.stalled.outcome, .failed, "⌘V is still queued: no false failure")
        XCTAssertTrue(PasteObservation.failed.leavesTranscriptOnClipboard)
        XCTAssertFalse(PasteObservation.confirmed.leavesTranscriptOnClipboard)
        XCTAssertFalse(PasteObservation.unobservable.leavesTranscriptOnClipboard)
    }

    /// Web editors rebuild the field after a paste. The old handle then says nothing either way,
    /// and waiting out the whole budget would only delay giving the clipboard back.
    func testAFieldThatStoppedExistingIsUnobservableAfterTheGrace() {
        XCTAssertNil(decide(signature(12, 12), .gone, at: 0.1))
        XCTAssertEqual(decide(signature(12, 12), .gone, at: 0.5), .unobservable)
        XCTAssertNil(decide(signature(12, 12), .signature(signature(nil, 12)), at: 0.1))
        XCTAssertEqual(decide(signature(12, 12), .signature(signature(nil, 12)), at: 0.5), .unobservable)
    }

    func testAReadableUnchangedFieldFailsOnlyAtTheDeadline() {
        XCTAssertNil(decide(signature(12, 12), .signature(signature(12, 12)), at: 1.4))
        XCTAssertEqual(decide(signature(12, 12), .signature(signature(12, 12)), at: 1.5), .failed)
        // Something that was not readable before the paste is no evidence of a change.
        XCTAssertNil(decide(signature(12, nil), .signature(signature(12, 12)), at: 1))
    }
}
