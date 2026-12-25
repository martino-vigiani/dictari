import AppKit
import XCTest

final class PasteLastPolicyTests: XCTestCase {
    private let v: UInt16 = 9
    private var controlCommandV: Shortcut { shortcut([.control, .command]) }

    private func shortcut(_ flags: NSEvent.ModifierFlags, key: UInt16 = 9) -> Shortcut {
        Shortcut(keyCode: key, modifiers: flags.rawValue)
    }

    private func problem(_ shortcut: Shortcut, dictation: Shortcut = .defaultDictation, cancel: Shortcut = .escape,
                         conversation: Shortcut? = .defaultConversation,
                         pasteKeyCode: UInt16 = 9) -> ConversationPolicy.ShortcutProblem? {
        PasteLastPolicy.validate(shortcut, dictation: dictation, cancel: cancel, conversation: conversation,
                                 pasteKeyCode: pasteKeyCode)
    }

    // MARK: Text and availability

    func testTheTextIsTheLastTranscriptThenTheLastUsableHistoryEntry() {
        func entry(_ text: String, tag: String? = nil) -> HistoryEntry {
            HistoryEntry(date: Date(), text: text, durationSeconds: 1, wordCount: 1, latencyMs: 1,
                         appName: nil, appBundleID: nil, language: "en", tag: tag, speechLevel: nil,
                         uncertainSpans: nil)
        }
        var corrected = entry("heard")
        corrected.correctedText = "meant"
        let history = [entry("", tag: "failed"), entry(" "), corrected, entry("older")]

        XCTAssertEqual(PasteLastPolicy.text(lastTranscript: "now ", history: history), "now ")
        XCTAssertEqual(PasteLastPolicy.text(lastTranscript: "", history: history), "meant")
        XCTAssertEqual(PasteLastPolicy.text(lastTranscript: " ", history: []), "")
    }

    // Regression: an entry deleted from History could still be pasted from the menu.
    func testDeletingTheLastDictationForgetsItsText() {
        func entry(_ text: String, tag: String? = nil) -> HistoryEntry {
            HistoryEntry(date: Date(), text: text, durationSeconds: 1, wordCount: 1, latencyMs: 1,
                         appName: nil, appBundleID: nil, language: "en", tag: tag, speechLevel: nil,
                         uncertainSpans: nil)
        }
        let newest = entry("As heard"), older = entry("Older"), failed = entry("", tag: "failed")
        let history = [failed, newest, older]
        func forgets(_ text: String, _ entry: HistoryEntry) -> Bool {
            PasteLastPolicy.forgets(lastTranscript: text, deleting: entry, history: history)
        }
        XCTAssertTrue(forgets("As written by the app's rule", newest))
        XCTAssertTrue(forgets("Older ", older))
        XCTAssertFalse(forgets("As heard", older))
        XCTAssertFalse(forgets("As heard", failed))
    }

    func testItIsIgnoredDuringADictationAndWithoutText() {
        for state in [DictationState.listening, .transcribing] {
            XCTAssertFalse(PasteLastPolicy.isAvailable(state: state, text: "text"))
        }
        for state in [DictationState.idle, .cancelled, .error("x"), .success(.copiedToClipboard)] {
            XCTAssertTrue(PasteLastPolicy.isAvailable(state: state, text: "text"))
            XCTAssertFalse(PasteLastPolicy.isAvailable(state: state, text: " \n"))
        }
    }

    // MARK: Shortcut

    func testCollisionsWithEveryOtherActionAreRejected() {
        XCTAssertNil(problem(controlCommandV))
        XCTAssertEqual(problem(controlCommandV, dictation: controlCommandV), .duplicate)
        XCTAssertEqual(problem(controlCommandV, cancel: controlCommandV), .duplicate)
        XCTAssertEqual(problem(controlCommandV, conversation: controlCommandV), .duplicate)
        XCTAssertEqual(problem(.revisionDictation), .duplicate)
        XCTAssertEqual(problem(.finderSearch), .systemOwned)
        XCTAssertEqual(problem(Shortcut(keyCode: v, modifiers: 0)), .unsafe)
    }

    /// Dictari posts ⌘V itself: registered, it would swallow every paste and call itself again.
    func testCommandVIsNeverTakenWhereverTheLayoutPutsIt() {
        XCTAssertEqual(problem(shortcut(.command)), .duplicate)
        XCTAssertEqual(problem(shortcut(.command, key: 47), pasteKeyCode: 47), .duplicate)
        XCTAssertNil(problem(shortcut(.command), pasteKeyCode: 47))
        XCTAssertNil(problem(shortcut([.command, .shift])))
    }

    func testAStoredCollisionDisarmsPasteLastAndNotConversationMode() {
        XCTAssertNil(PasteLastPolicy.effectiveShortcut(
            controlCommandV, dictation: .defaultDictation, cancel: .escape, conversation: controlCommandV))
        XCTAssertEqual(ConversationPolicy.effectiveShortcut(
            controlCommandV, dictation: .defaultDictation, cancel: .escape), controlCommandV)
        XCTAssertNil(PasteLastPolicy.effectiveShortcut(
            nil, dictation: .defaultDictation, cancel: .escape, conversation: nil))
        XCTAssertEqual(PasteLastPolicy.effectiveShortcut(
            controlCommandV, dictation: .defaultDictation, cancel: .escape, conversation: nil), controlCommandV)
    }

    func testANewConversationShortcutMayNotTakePasteLasts() {
        XCTAssertEqual(ConversationPolicy.validate(controlCommandV, dictation: .defaultDictation, cancel: .escape,
                                                   pasteLast: controlCommandV), .duplicate)
    }

    func testTheSuggestedShortcutIsUsableNextToTheDefaults() {
        XCTAssertEqual(Shortcut.defaultPasteLast.modifierFlags, [.control, .command])
        XCTAssertNil(PasteLastPolicy.validate(.defaultPasteLast, dictation: .defaultDictation, cancel: .escape,
                                              conversation: .defaultConversation))
    }

    func testItIsOffInNewAndOlderSettingsAndSurvivesARoundTrip() throws {
        XCTAssertNil(SettingsData().pasteLastShortcut)
        var settings = SettingsData()
        settings.pasteLastShortcut = controlCommandV
        let data = try JSONEncoder().encode(settings)
        XCTAssertEqual(try JSONDecoder().decode(SettingsData.self, from: data).pasteLastShortcut, controlCommandV)
        var old = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertNotNil(old.removeValue(forKey: "pasteLastShortcut"))
        XCTAssertNil(try JSONDecoder().decode(
            SettingsData.self, from: JSONSerialization.data(withJSONObject: old)).pasteLastShortcut)
    }

    // MARK: Pill

    func testTheResultNeverRemovesUndoAndAConfirmationRemovesNoButton() {
        for result in [DictationState.SuccessKind.pastedUnverified, .inserted] {
            XCTAssertTrue(PasteLastPolicy.takesPill(from: nil, writingVisible: false, for: result))
            XCTAssertFalse(PasteLastPolicy.takesPill(from: nil, writingVisible: true, for: result))
            XCTAssertFalse(PasteLastPolicy.takesPill(from: .retryTranscription, writingVisible: false, for: result))
        }
        XCTAssertTrue(PasteLastPolicy.takesPill(from: .retryTranscription, writingVisible: false, for: .copiedToClipboard))
        XCTAssertTrue(PasteLastPolicy.takesPill(from: nil, writingVisible: true, for: .copiedToClipboard))
        for result in [DictationState.SuccessKind.pastedUnverified, .inserted, .copiedToClipboard] {
            XCTAssertFalse(PasteLastPolicy.takesPill(from: .undoDiscard, writingVisible: false, for: result))
        }
    }

    func testAPasteThatDidNotLandIsAnnouncedOverAnyFinishedOutcome() {
        func late(_ state: DictationState, _ refined: DictationState.SuccessKind) -> LateVerificationPresentation {
            PasteLastPolicy.latePresentation(state: state, refined: refined)
        }
        for state in [DictationState.idle, .error("x"), .success(.inserted), .success(.pastedUnverified)] {
            XCTAssertEqual(late(state, .copiedToClipboard), .reopen, "\(state)")
        }
        XCTAssertEqual(late(.listening, .copiedToClipboard), .ignore)
        XCTAssertEqual(late(.transcribing, .copiedToClipboard), .ignore)
        XCTAssertEqual(late(.success(.pastedUnverified), .inserted), .update)
        XCTAssertEqual(late(.error("x"), .inserted), .ignore)
    }
}

@MainActor
final class PasteLastHotkeyTests: XCTestCase {
    private let combo = Shortcut(keyCode: 35 /* p */, modifiers: NSEvent.ModifierFlags([.control, .command]).rawValue)

    func testNoSetterAcceptsAShortcutPasteLastHolds() throws {
        let manager = HotkeyManager()
        try manager.setPasteLastShortcut(combo)
        XCTAssertThrowsError(try manager.setDictationShortcut(combo))
        XCTAssertThrowsError(try manager.setCancelShortcut(combo))
        XCTAssertThrowsError(try manager.setConversationShortcut(combo))
        XCTAssertEqual(manager.dictationShortcut, .defaultDictation)
        XCTAssertEqual(manager.cancelShortcut, .escape)
        XCTAssertNil(manager.conversationShortcut)

        try manager.setPasteLastShortcut(nil)
        XCTAssertNoThrow(try manager.setDictationShortcut(combo))
    }

    func testPasteLastTakesNoShortcutAnotherActionHolds() throws {
        let manager = HotkeyManager()
        try manager.setConversationShortcut(.defaultConversation)
        for taken in [Shortcut.defaultDictation, .escape, .revisionDictation, .defaultConversation] {
            XCTAssertThrowsError(try manager.setPasteLastShortcut(taken))
        }
        XCTAssertNil(manager.pasteLastShortcut)
    }

    func testOnePressPastesOnceWhateverTheMode() {
        let manager = HotkeyManager()
        var events: [String] = []
        manager.mode = .pushToTalk
        manager.onPasteLast = { events.append("paste") }
        manager.onDeactivate = { events.append("deactivate") }
        manager.receive(.pasteLast, pressed: true, at: 10)
        manager.receive(.pasteLast, pressed: true, at: 10.3) // auto-repeat
        manager.receive(.pasteLast, pressed: false, at: 10.5)
        XCTAssertEqual(events, ["paste"])
    }
}
