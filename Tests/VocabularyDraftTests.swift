import XCTest

/// A vocabulary row saves itself when it closes: it must save what the user typed and nothing else.
final class VocabularyDraftTests: XCTestCase {
    private let term = VocabularyTerm(text: "Dictari", alternatives: ["dettari", "dictary"])

    func testAnUntouchedDraftNeverOverwritesWhatWasLearnedMeanwhile() {
        let draft = VocabularyDraft(term)
        var learned = term
        learned.alternatives.append("dittari")
        XCTAssertFalse(draft.hasChanges)
        XCTAssertEqual(draft.applied(to: learned), learned)
    }

    func testTypedSpellingsAreSavedNextToTheOnesLearnedMeanwhile() {
        var draft = VocabularyDraft(term)
        draft.alternatives = "dettari, dictary, di tari ,"
        var learned = term
        learned.alternatives.append("dittari")
        XCTAssertTrue(draft.hasChanges)
        XCTAssertEqual(draft.applied(to: learned).alternatives, ["dettari", "dictary", "di tari", "dittari"])
    }

    func testARemovedSpellingStaysRemoved() {
        var draft = VocabularyDraft(term)
        draft.alternatives = "dictary"
        XCTAssertEqual(draft.applied(to: term).alternatives, ["dictary"])
    }

    func testAnEmptyWordKeepsTheOldOne() {
        var draft = VocabularyDraft(term)
        draft.text = "  "
        XCTAssertEqual(draft.applied(to: term).text, "Dictari")
        draft.text = " Dictari Pro "
        XCTAssertEqual(draft.applied(to: term).text, "Dictari Pro")
    }
}
