// ConversationHotkeyTests.swift
// The conversation shortcut at the HotkeyManager boundary, where a combination starts being
// taken from every other app.

import AppKit
import XCTest

final class ConversationHotkeyTests: XCTestCase {

    // MARK: - Manager boundary

    @MainActor
    func testManagerRejectsAnUnsafeOrCollidingConversationShortcut() {
        let manager = HotkeyManager()
        XCTAssertThrowsError(try manager.setConversationShortcut(.defaultDictation))
        XCTAssertThrowsError(try manager.setConversationShortcut(Shortcut(keyCode: 0, modifiers: 0)))
        XCTAssertNil(manager.conversationShortcut)
        XCTAssertNoThrow(try manager.setConversationShortcut(.defaultConversation))
        XCTAssertEqual(manager.conversationShortcut, .defaultConversation)
        XCTAssertNoThrow(try manager.setConversationShortcut(nil))
        XCTAssertNil(manager.conversationShortcut)
    }
}
