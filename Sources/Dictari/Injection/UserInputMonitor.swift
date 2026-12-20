import CoreGraphics
import Foundation
import Synchronization

/// Answers one question for Live Typing: has the user pressed a key or clicked since a moment?
///
/// It never sees a keystroke. It asks the HID system how long ago the last *hardware* key-down
/// or mouse-down happened (`CGEventSource.secondsSinceLastEventType`, the idle timer every
/// screen saver uses: no permission, no key codes). Events Dictari posts itself go through the
/// session, not the HID system, so they do not count.
///
/// Two kinds of hardware input are Dictari's own and must not abort Live Typing: the press of a
/// registered shortcut (the stop key, or the repeats of a held push-to-talk key), which
/// `HotkeyManager` reports with its event time, and a click on the pill, reported by a local
/// monitor that sees only Dictari's own windows.
final class UserInputMonitor: Sendable {
    static let shared = UserInputMonitor()

    /// The moment a comparison starts from (seconds since boot).
    struct Snapshot: Equatable, Sendable {
        let uptime: TimeInterval
    }

    typealias SecondsSinceLast = @Sendable (CGEventType) -> TimeInterval

    /// Event timestamps and "now" are read separately; this absorbs the gap between them.
    static let ownInputTolerance: TimeInterval = 0.15

    private let secondsSinceLast: SecondsSinceLast
    private let now: @Sendable () -> TimeInterval
    // Doubles stored as bit patterns: `Atomic<Double>` does not exist.
    private let lastShortcutPress = Atomic<UInt64>(0)
    private let lastOwnPointerPress = Atomic<UInt64>(0)
    private let shortcutHeld = Atomic<Bool>(false)

    init(
        secondsSinceLast: @escaping SecondsSinceLast = {
            CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType: $0)
        },
        now: @escaping @Sendable () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
    ) {
        self.secondsSinceLast = secondsSinceLast
        self.now = now
    }

    var snapshot: Snapshot { Snapshot(uptime: now()) }

    /// A registered shortcut was pressed or released at `time`; `held` says whether any
    /// shortcut key is still down (its auto-repeats are hardware key-downs too).
    func noteShortcut(pressed: Bool, held: Bool, at time: TimeInterval) {
        if pressed { lastShortcutPress.store(time.bitPattern, ordering: .relaxed) }
        shortcutHeld.store(held, ordering: .relaxed)
    }

    /// A click landed on one of Dictari's own windows at `time`.
    func noteOwnPointerPress(at time: TimeInterval) {
        lastOwnPointerPress.store(time.bitPattern, ordering: .relaxed)
    }

    /// Whether the user pressed a key or a mouse button after `baseline`. Only the most recent
    /// event of each kind is known, which is enough: Live Typing asks before every write, and
    /// the first "yes" ends it for the session.
    func hasInput(since baseline: Snapshot) -> Bool {
        let current = now()
        let lastKey = current - secondsSinceLast(.keyDown)
        if lastKey > baseline.uptime,
           !shortcutHeld.load(ordering: .relaxed),
           !Self.isNear(lastKey, Double(bitPattern: lastShortcutPress.load(ordering: .relaxed))) {
            return true
        }
        let sincePointer = min(secondsSinceLast(.leftMouseDown),
                               secondsSinceLast(.rightMouseDown),
                               secondsSinceLast(.otherMouseDown))
        let lastPointer = current - sincePointer
        if lastPointer > baseline.uptime,
           !Self.isNear(lastPointer, Double(bitPattern: lastOwnPointerPress.load(ordering: .relaxed))) {
            return true
        }
        return false
    }

    private static func isNear(_ a: TimeInterval, _ b: TimeInterval) -> Bool {
        abs(a - b) <= ownInputTolerance
    }
}
