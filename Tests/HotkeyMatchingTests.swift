// HotkeyMatchingTests.swift
// What the global shortcuts accept and what each press or release does.
//
// The shortcuts are registered with the system hotkey service, so a registered combination is
// taken from every app on the machine. Accepting a bare letter would steal it everywhere;
// accepting a bare modifier would register nothing. And a routing slip (an auto-repeat that
// toggles dictation, a cancel that fires with nothing to cancel) is invisible until someone
// notices. These tests never call `start()`: nothing is registered with the real system.

import AppKit
import Carbon.HIToolbox
import XCTest

final class ShortcutRegistrabilityTests: XCTestCase {

    func testCombinationsWithAModifierAreRegistrable() {
        XCTAssertTrue(Shortcut.defaultDictation.isRegistrableGlobalHotkey())
        XCTAssertTrue(Shortcut.defaultConversation.isRegistrableGlobalHotkey())
        XCTAssertTrue(Shortcut.revisionDictation.isRegistrableGlobalHotkey())
        XCTAssertTrue(Shortcut(keyCode: 0, modifiers: NSEvent.ModifierFlags.control.rawValue)
            .isRegistrableGlobalHotkey())
    }

    func testABareTypingKeyIsNever() {
        XCTAssertFalse(Shortcut(keyCode: 0 /* a */, modifiers: 0).isRegistrableGlobalHotkey())
        XCTAssertFalse(Shortcut(keyCode: 49 /* space */, modifiers: 0).isRegistrableGlobalHotkey())
        XCTAssertFalse(Shortcut(keyCode: 36 /* return */, modifiers: 0).isRegistrableGlobalHotkey())
    }

    func testAFunctionKeyNeedsNoModifier() {
        XCTAssertTrue(Shortcut(keyCode: 96 /* F5 */, modifiers: 0).isRegistrableGlobalHotkey())
    }

    func testBareEscapeOnlyForCancel() {
        XCTAssertFalse(Shortcut.escape.isRegistrableGlobalHotkey())
        XCTAssertTrue(Shortcut.escape.isRegistrableGlobalHotkey(allowBareEscape: true))
    }

    func testAModifierKeyOnItsOwnCannotBeRegistered() {
        // Left/right ⌘ ⇧ ⌥ ⌃, caps lock and Fn, with or without their own flag set.
        for keyCode in Shortcut.modifierKeyCodes {
            XCTAssertFalse(Shortcut(keyCode: keyCode, modifiers: 0).isRegistrableGlobalHotkey(),
                           "keyCode \(keyCode)")
            XCTAssertFalse(Shortcut(keyCode: keyCode, modifiers: NSEvent.ModifierFlags.option.rawValue)
                .isRegistrableGlobalHotkey(), "keyCode \(keyCode)")
        }
    }

    func testCarbonModifierMapping() {
        XCTAssertEqual(HotkeyManager.carbonModifiers([]), 0)
        XCTAssertEqual(HotkeyManager.carbonModifiers([.option]), UInt32(optionKey))
        XCTAssertEqual(HotkeyManager.carbonModifiers([.command, .option, .shift]),
                       UInt32(cmdKey | optionKey | shiftKey))
        XCTAssertEqual(HotkeyManager.carbonModifiers([.control]), UInt32(controlKey))
    }
}

@MainActor
final class HotkeyRoutingTests: XCTestCase {

    private final class Log {
        var events: [String] = []
    }

    private func makeManager(mode: InteractionMode = .toggle) -> (HotkeyManager, Log) {
        let manager = HotkeyManager()
        let log = Log()
        manager.mode = mode
        manager.onActivate = { log.events.append("activate") }
        manager.onRevisionActivate = { log.events.append("revise") }
        manager.onConversationActivate = { log.events.append("conversation") }
        manager.onDeactivate = { log.events.append("deactivate") }
        manager.onCancel = { log.events.append("cancel") }
        return (manager, log)
    }

    func testTogglePressActivatesAndReleaseDoesNothing() {
        let (manager, log) = makeManager()
        manager.receive(.dictation, pressed: true, at: 10)
        manager.receive(.dictation, pressed: false, at: 10.1)
        XCTAssertEqual(log.events, ["activate"])
    }

    func testAutoRepeatNeverToggles() {
        // Holding the shortcut must not start and stop a session over and over.
        let (manager, log) = makeManager()
        manager.receive(.dictation, pressed: true, at: 10)
        manager.receive(.dictation, pressed: true, at: 10.5)
        manager.receive(.dictation, pressed: true, at: 10.55)
        manager.receive(.dictation, pressed: true, at: 10.6)
        XCTAssertEqual(log.events, ["activate"])
        manager.receive(.dictation, pressed: false, at: 11)
        manager.receive(.dictation, pressed: true, at: 12)
        XCTAssertEqual(log.events, ["activate", "activate"])
    }

    func testAPressAfterALostReleaseStillActivates() {
        let (manager, log) = makeManager()
        manager.receive(.dictation, pressed: true, at: 10)
        // The release never arrived; the next real press comes seconds later.
        manager.receive(.dictation, pressed: true, at: 14)
        XCTAssertEqual(log.events, ["activate", "activate"])
    }

    func testPushToTalkReleaseDeactivates() {
        let (manager, log) = makeManager(mode: .pushToTalk)
        manager.receive(.dictation, pressed: true, at: 10)
        manager.receive(.dictation, pressed: false, at: 12)
        XCTAssertEqual(log.events, ["activate", "deactivate"])
    }

    func testTheDictationKeyIsHeldFromPressToRelease() {
        // A push-to-talk press that has to wait for the microphone prompt asks this before starting.
        let (manager, _) = makeManager(mode: .pushToTalk)
        for action in [HotkeyManager.Action.dictation, .revision] {
            XCTAssertFalse(manager.isDictationKeyHeld)
            manager.receive(action, pressed: true, at: 10)
            XCTAssertTrue(manager.isDictationKeyHeld)
            manager.receive(action, pressed: false, at: 12)
        }
        XCTAssertFalse(manager.isDictationKeyHeld)
        manager.receive(.conversation, pressed: true, at: 20)
        XCTAssertFalse(manager.isDictationKeyHeld)
    }

    func testNoShortcutActsWhileANewOneIsBeingRecorded() {
        let (manager, log) = makeManager()
        manager.pause()
        manager.receive(.dictation, pressed: true, at: 10)
        manager.receive(.dictation, pressed: false, at: 10.1)
        XCTAssertEqual(log.events, [])
        manager.resume()
        manager.receive(.dictation, pressed: true, at: 11)
        XCTAssertEqual(log.events, ["activate"])
        XCTAssertFalse(manager.isAvailable, "resuming must not register anything before start()")
    }

    func testAReleaseWithoutItsPressIsIgnored() {
        let (manager, log) = makeManager(mode: .pushToTalk)
        manager.receive(.dictation, pressed: false, at: 10)
        XCTAssertEqual(log.events, [])
    }

    func testCorrectionChordFollowsTheSameMode() {
        let (manager, log) = makeManager(mode: .pushToTalk)
        manager.receive(.revision, pressed: true, at: 10)
        manager.receive(.revision, pressed: false, at: 11)
        XCTAssertEqual(log.events, ["revise", "deactivate"])
    }

    func testConversationIsAlwaysAToggle() {
        let (manager, log) = makeManager(mode: .pushToTalk)
        manager.receive(.conversation, pressed: true, at: 10)
        manager.receive(.conversation, pressed: false, at: 11)
        XCTAssertEqual(log.events, ["conversation"])
    }

    func testCancelFiresOnlyWhileThereIsSomethingToCancel() throws {
        let (manager, log) = makeManager()
        manager.receive(.cancel, pressed: true, at: 10)
        manager.receive(.cancel, pressed: false, at: 10.1)
        XCTAssertEqual(log.events, [])
        try manager.setDictating(true)
        manager.receive(.cancel, pressed: true, at: 11)
        XCTAssertEqual(log.events, ["cancel"])
    }
}

@MainActor
final class HotkeyManagerBoundaryTests: XCTestCase {

    func testRejectsAShortcutItCannotRegisterAndKeepsThePreviousOne() {
        let manager = HotkeyManager()
        let rightOption = Shortcut(keyCode: 61, modifiers: NSEvent.ModifierFlags.option.rawValue)
        XCTAssertThrowsError(try manager.setDictationShortcut(rightOption))
        XCTAssertThrowsError(try manager.setDictationShortcut(Shortcut(keyCode: 0, modifiers: 0)))
        XCTAssertEqual(manager.dictationShortcut, .defaultDictation)
    }

    func testRejectsDuplicates() {
        let manager = HotkeyManager()
        XCTAssertThrowsError(try manager.setDictationShortcut(.revisionDictation))
        XCTAssertThrowsError(try manager.setCancelShortcut(.defaultDictation))
        XCTAssertEqual(manager.dictationShortcut, .defaultDictation)
        XCTAssertEqual(manager.cancelShortcut, .escape)
    }

    func testAcceptsANewShortcutBeforeStart() throws {
        let manager = HotkeyManager()
        let controlSpace = Shortcut(keyCode: 49, modifiers: NSEvent.ModifierFlags.control.rawValue)
        try manager.setDictationShortcut(controlSpace)
        XCTAssertEqual(manager.dictationShortcut, controlSpace)
        XCTAssertFalse(manager.isAvailable, "nothing is registered until start()")
    }

    func testDeferredSubmitNeverOpensAWindow() {
        let manager = HotkeyManager()
        manager.setDeferredSubmitOnStopEnabled(true)
        XCTAssertNil(manager.claimDeferredSubmitWindow(openIfMissing: true))
    }
}
