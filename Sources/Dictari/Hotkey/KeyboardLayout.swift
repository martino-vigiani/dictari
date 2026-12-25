import Carbon.HIToolbox
import Foundation

/// What a physical key means on the keyboard layout in use.
///
/// Key codes are positions: code 9 is "V" on QWERTY and "K" on Dvorak. Posting ⌘V and naming a
/// recorded shortcut both need the character, not the position. This reads the selected layout's
/// table; it never sees a keystroke.
enum KeyboardLayout {
    typealias Translate = (_ keyCode: UInt16) -> String?

    /// The main block of the keyboard. The keypad repeats characters of the main block, so
    /// naming its keys by character would name the wrong key.
    private static let mainBlock: ClosedRange<UInt16> = 0...50

    // MARK: Pure decisions

    /// The key that means "V" while Command is held, or the ANSI position when none does.
    /// The ANSI position wins whenever it qualifies, so common layouts behave as they always did.
    static func pasteKeyCode(translate: Translate) -> CGKeyCode {
        let ansiV = UInt16(kVK_ANSI_V)
        func typesV(_ keyCode: UInt16) -> Bool { translate(keyCode)?.lowercased() == "v" }
        if typesV(ansiV) { return CGKeyCode(ansiV) }
        return CGKeyCode(mainBlock.first(where: typesV) ?? ansiV)
    }

    /// The character printed on a key, as a keycap shows it, or nil when the layout gives none.
    static func label(for keyCode: UInt16, translate: Translate) -> String? {
        guard mainBlock.contains(keyCode), let text = translate(keyCode), text.count == 1,
              text.unicodeScalars.allSatisfy({
                  switch $0.properties.generalCategory {
                  case .control, .format, .privateUse, .unassigned, .spaceSeparator: false
                  default: true
                  }
              }) else { return nil }
        let upper = text.uppercased()
        return upper.count == 1 ? upper : text // "ß" becomes "SS", which no key is labelled
    }

    // MARK: The current layout

    /// Asked before each paste rather than cached: about a microsecond once warm, and never
    /// stale after the user switches layout.
    static func pasteKeyCode() -> CGKeyCode {
        pasteKeyCode { character(for: $0, commandHeld: true) }
    }

    static func label(for keyCode: UInt16) -> String? {
        label(for: keyCode) { character(for: $0, commandHeld: false) }
    }

    /// Nil off the main thread (Text Input Source calls require it) or when the layout has no
    /// table. With an input method active this is the layout underneath it.
    private static func character(for keyCode: UInt16, commandHeld: Bool) -> String? {
        guard Thread.isMainThread,
              let source = TISCopyCurrentKeyboardLayoutInputSource()?.takeRetainedValue(),
              let property = TISGetInputSourceProperty(source, kTISPropertyUnicodeKeyLayoutData)
        else { return nil }
        let data = Unmanaged<CFData>.fromOpaque(property).takeUnretainedValue()
        // `source` owns the table: keep it until the last read through the raw pointer.
        defer { withExtendedLifetime(source) {} }
        guard let bytes = CFDataGetBytePtr(data) else { return nil }
        return bytes.withMemoryRebound(to: UCKeyboardLayout.self, capacity: 1) { layout in
            var deadKeys: UInt32 = 0
            var characters = [UniChar](repeating: 0, count: 4)
            var length = 0
            let status = UCKeyTranslate(
                layout, keyCode, UInt16(kUCKeyActionDisplay),
                commandHeld ? UInt32(cmdKey >> 8) : 0, UInt32(LMGetKbdType()),
                OptionBits(kUCKeyTranslateNoDeadKeysMask),
                &deadKeys, characters.count, &length, &characters)
            return status == noErr ? String(utf16CodeUnits: characters, count: length) : nil
        }
    }
}
