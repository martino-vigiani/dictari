import AppKit
import Carbon.HIToolbox
import XCTest

/// Key codes are positions; these pin what Dictari makes of them on layouts other than US QWERTY.
/// The layouts are small fake tables, so the tests do not depend on the Mac's own.
final class KeyboardLayoutTests: XCTestCase {

    // MARK: Paste

    /// Regression: on Dvorak the paste sent ⌘K to the front app.
    func testPasteUsesTheKeyThatTypesVOnDvorak() {
        let dvorak: [UInt16: String] = [9: "k", 47: "v"]
        XCTAssertEqual(KeyboardLayout.pasteKeyCode { dvorak[$0] }, 47)
    }

    func testPasteKeepsTheAnsiKeyWheneverItTypesV() {
        XCTAssertEqual(KeyboardLayout.pasteKeyCode { [9: "v"][$0] }, 9)
        // Even when an earlier key types it too.
        XCTAssertEqual(KeyboardLayout.pasteKeyCode { [3: "v", 9: "V"][$0] }, 9)
    }

    func testPasteFallsBackToTheAnsiKey() {
        XCTAssertEqual(KeyboardLayout.pasteKeyCode { [9: "м"][$0] }, 9, "no key types v")
        XCTAssertEqual(KeyboardLayout.pasteKeyCode { _ in nil }, 9, "no layout to ask")
    }

    @MainActor
    func testPasteChordUsesTheResolvedKey() throws {
        let chord = try XCTUnwrap(TextInjector.pasteShortcutEventChord(vKeyCode: 47) { keyCode, keyDown in
            CGEvent(keyboardEventSource: nil, virtualKey: keyCode, keyDown: keyDown)
        })
        XCTAssertEqual([chord.vDown, chord.vUp].map { $0.getIntegerValueField(.keyboardEventKeycode) }, [47, 47])
    }

    // MARK: Shortcut labels

    private func name(_ keyCode: UInt16, _ table: [UInt16: String]) -> String {
        Shortcut.keyName(for: keyCode) { code in KeyboardLayout.label(for: code) { table[$0] } }
    }

    /// Regression: ⌥ + the key printed "Y" on a German keyboard was shown as ⌥Z.
    func testLabelsFollowTheLayout() {
        let german: [UInt16: String] = [6: "y", 16: "z", 41: "ö", 27: "ß", 18: "1"]
        XCTAssertEqual(name(6, german), "Y")
        XCTAssertEqual(name(16, german), "Z")
        XCTAssertEqual(name(41, german), "Ö")
        XCTAssertEqual(name(27, german), "ß", "no key is labelled SS")
        XCTAssertEqual(name(18, german), "1")
        XCTAssertEqual(name(12, [12: "й"]), "Й")
    }

    func testWithoutALayoutLabelsAreTheUSLetters() {
        XCTAssertEqual(name(6, [:]), "Z")
        XCTAssertEqual(name(16, [:]), "Y")
        XCTAssertEqual(name(9, [:]), "V")
    }

    func testSpecialKeysKeepTheirNames() {
        let layout: [UInt16: String] = [36: "\r", 48: "\t", 51: "\u{8}", 53: "\u{1b}", 122: "\u{10}", 123: "\u{1c}"]
        XCTAssertEqual(name(36, layout), "↩")
        XCTAssertEqual(name(48, layout), "⇥")
        XCTAssertEqual(name(51, layout), "⌫")
        XCTAssertEqual(name(53, layout), "esc")
        XCTAssertEqual(name(122, layout), "F1")
        XCTAssertEqual(name(90, layout), "F20")
        XCTAssertEqual(name(123, layout), "←")
        for keyCode in Shortcut.functionKeyCodes {
            XCTAssertTrue(name(keyCode, [:]).hasPrefix("F"), "key code \(keyCode)")
        }
    }

    func testControlCharactersAndTheKeypadAreNotLabels() {
        XCTAssertNil(KeyboardLayout.label(for: 10) { _ in "\u{1b}" })
        XCTAssertNil(KeyboardLayout.label(for: 10) { _ in "\u{F704}" })
        XCTAssertNil(KeyboardLayout.label(for: 10) { _ in "" })
        XCTAssertNil(KeyboardLayout.label(for: 10) { _ in " " })
        XCTAssertNil(KeyboardLayout.label(for: 83) { _ in "1" }, "keypad 1 is not the 1 in the number row")
    }
}
