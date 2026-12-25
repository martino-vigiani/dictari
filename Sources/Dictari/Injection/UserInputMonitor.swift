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
///
/// The idle timer knows only the *latest* key-down, so a key typed just before the stop shortcut
/// would be hidden by it, and the final Backspaces would land wherever that key left the caret.
/// `sample()`, called regularly while live text is on screen, remembers keys as they pass.
final class UserInputMonitor: Sendable {
    static let shared = UserInputMonitor()

    /// The moment a comparison starts from (seconds since boot).
    struct Snapshot: Equatable, Sendable {
        let uptime: TimeInterval
    }

    typealias SecondsSinceLast = @Sendable (CGEventType) -> TimeInterval

    /// Event timestamps and "now" are read separately; this absorbs the gap between them.
    static let ownInputTolerance: TimeInterval = 0.15

    /// The idle timer sees a shortcut's key-down before its registration reports it. A key is
    /// held against the user only once this long has passed since it was first noticed.
    static let settleTime: TimeInterval = 0.2
    /// Two readings of one key-down differ by the time between the two clock reads; auto-repeats
    /// are at least 15 ms apart.
    private static let sameKeyTolerance: TimeInterval = 0.01

    private struct State {
        /// When a shortcut's key was down; `end` is nil while it still is. The last few are
        /// enough: a key is judged within moments of being pressed.
        var shortcutHolds: [(start: TimeInterval, end: TimeInterval?)] = []
        var lastOwnPointerPress: TimeInterval = 0
        var latestKey: TimeInterval = 0
        /// Key-downs not yet known to be Dictari's or the user's, with when each was noticed.
        var undecidedKeys: [(key: TimeInterval, noticed: TimeInterval)] = []
        var lastUserKey: TimeInterval = 0

        /// A key-down during a hold is the shortcut itself or one of its auto-repeats.
        func isShortcutKey(_ time: TimeInterval) -> Bool {
            shortcutHolds.contains {
                time >= $0.start - ownInputTolerance && time <= ($0.end ?? .infinity) + ownInputTolerance
            }
        }

        mutating func noteKey(_ key: TimeInterval, now: TimeInterval) {
            if key > latestKey + sameKeyTolerance {
                latestKey = key
                undecidedKeys.append((key, now))
            }
            let open = undecidedKeys.filter { !isShortcutKey($0.key) }
            undecidedKeys = open.filter { now - $0.noticed < settleTime }
            for entry in open where now - entry.noticed >= settleTime {
                lastUserKey = max(lastUserKey, entry.key)
            }
        }
    }

    private let secondsSinceLast: SecondsSinceLast
    private let now: @Sendable () -> TimeInterval
    private let state = Mutex(State())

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
        state.withLock { state in
            let last = state.shortcutHolds.indices.last
            if pressed {
                // A second shortcut during a hold, or a hold whose release never arrived.
                if let last, state.shortcutHolds[last].end == nil { state.shortcutHolds[last].end = time }
                state.shortcutHolds = state.shortcutHolds.suffix(3) + [(start: time, end: nil)]
            } else if !held, let last, state.shortcutHolds[last].end == nil {
                state.shortcutHolds[last].end = time
            }
        }
    }

    /// A click landed on one of Dictari's own windows at `time`.
    func noteOwnPointerPress(at time: TimeInterval) {
        state.withLock { $0.lastOwnPointerPress = time }
    }

    /// Remembers the latest key-down, so a later shortcut press cannot hide it. A few
    /// microseconds, no Accessibility IPC.
    func sample() {
        let current = now()
        let key = current - secondsSinceLast(.keyDown)
        state.withLock { $0.noteKey(key, now: current) }
    }

    /// Whether the user pressed a key or a mouse button after `baseline`: any key `sample()` has
    /// seen, plus the most recent event of each kind right now. A key still undecided counts,
    /// because the answer allows Backspaces.
    func hasInput(since baseline: Snapshot) -> Bool {
        sample()
        let (userKey, ownPointer) = state.withLock { state in
            (max(state.lastUserKey, state.undecidedKeys.map(\.key).max() ?? 0), state.lastOwnPointerPress)
        }
        if userKey > baseline.uptime { return true }
        let current = now()
        let sincePointer = min(secondsSinceLast(.leftMouseDown),
                               secondsSinceLast(.rightMouseDown),
                               secondsSinceLast(.otherMouseDown))
        let lastPointer = current - sincePointer
        if lastPointer > baseline.uptime,
           abs(lastPointer - ownPointer) > Self.ownInputTolerance {
            return true
        }
        return false
    }
}
