// PasteLastPolicy.swift
// Dictari — Paste Last Dictation: the menu item and its optional shortcut.
//
// Pure decisions only. The coordinator pastes, `TextInjector` picks the target.

import AppKit
import Foundation

enum PasteLastPolicy {

    // MARK: What is pasted, and when

    /// The menu's Copy and Paste rows and the shortcut all mean this text. After a relaunch it
    /// comes from History, where a correction counts more than what was heard.
    static func text(lastTranscript: String, history: [HistoryEntry]) -> String {
        if lastTranscript.contains(where: { !$0.isWhitespace }) { return lastTranscript }
        return history.first {
            !$0.isFailure && $0.text.contains(where: { !$0.isWhitespace })
        }?.displayText ?? ""
    }

    /// Whether deleting `entry` from History also forgets the last transcript: the text the user
    /// just removed must not come back from the menu.
    static func forgets(lastTranscript: String, deleting entry: HistoryEntry, history: [HistoryEntry]) -> Bool {
        func trimmed(_ text: String) -> String { text.trimmingCharacters(in: .whitespacesAndNewlines) }
        return history.first(where: { !$0.isFailure })?.id == entry.id
            || trimmed(entry.text) == trimmed(lastTranscript) || trimmed(entry.displayText) == trimmed(lastTranscript)
    }

    /// Not while a dictation is recorded or written: its own text is about to go to the same place.
    static func isAvailable(state: DictationState, text: String) -> Bool {
        !state.isActive && text.contains { !$0.isWhitespace }
    }

    // MARK: Shortcut validity

    /// - Parameter pasteKeyCode: the key that means "V" on the layout in use.
    static func validate(
        _ shortcut: Shortcut,
        dictation: Shortcut,
        cancel: Shortcut,
        conversation: Shortcut?,
        pasteKeyCode: UInt16 = UInt16(KeyboardLayout.pasteKeyCode())
    ) -> ConversationPolicy.ShortcutProblem? {
        if let problem = ConversationPolicy.validate(shortcut, dictation: dictation, cancel: cancel) {
            return problem
        }
        if shortcut == conversation { return .duplicate }
        // The obvious wrong choice. Dictari delivers with ⌘V itself, so holding it would end every
        // paste on this Mac, its own included, and set this one off again each time.
        if shortcut.keyCode == pasteKeyCode, shortcut.modifierFlags == .command { return .duplicate }
        return nil
    }

    /// The shortcut actually armed. The last in line: a stored value that collides with any other
    /// action gives way, and Settings says so.
    static func effectiveShortcut(
        _ stored: Shortcut?,
        dictation: Shortcut,
        cancel: Shortcut,
        conversation: Shortcut?
    ) -> Shortcut? {
        guard let stored,
              validate(stored, dictation: dictation, cancel: cancel, conversation: conversation) == nil
        else { return nil }
        return stored
    }

    // MARK: The pill

    /// Whether the result may replace what the pill shows. The pasted text speaks for itself, so a
    /// confirmation takes no button away. Text that was only copied needs to be announced, except
    /// over Undo: that recording exists nowhere else.
    static func takesPill(
        from offer: PillOffer?, writingVisible: Bool, for result: DictationState.SuccessKind
    ) -> Bool {
        if offer == .undoDiscard { return false }
        return result == .copiedToClipboard || (offer == nil && !writingVisible)
    }

    /// What a paste check that answers late may still change. Unlike after a dictation, the pill can
    /// have kept an older outcome (see `takesPill`): text that did not land is announced over it.
    static func latePresentation(
        state: DictationState, refined: DictationState.SuccessKind
    ) -> LateVerificationPresentation {
        if refined == .copiedToClipboard, !state.isActive { return .reopen }
        return LateVerificationPresentation.resolve(state: state, refined: refined)
    }
}
