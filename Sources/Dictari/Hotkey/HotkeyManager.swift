import AppKit
import Carbon.HIToolbox
import os

/// Global shortcuts through the system hotkey service (Carbon `RegisterEventHotKey`).
///
/// Dictari does not watch the keyboard. It registers the exact combinations it needs and
/// macOS tells it only when one of them is pressed or released. Every other keystroke on the
/// machine goes straight to its app without passing through Dictari. That is the whole point
/// of this design, and why it replaced the old `CGEventTap`, which saw (and could swallow)
/// every key the user typed:
///  - nothing in Dictari sits in the input path, so a stalled main thread can never freeze
///    typing system-wide, and there is no tap for macOS to time out and disable;
///  - the shortcut needs no Accessibility or Input Monitoring grant of its own (pasting still
///    needs Accessibility);
///  - registered hotkeys keep working under Secure Event Input, where a tap went blind.
///
/// What it deliberately gives up, because each needs to see the keyboard:
///  - shortcuts made of a bare modifier key (a tap of ⌥, Fn). `Shortcut.isRegistrableGlobalHotkey`
///    rejects them, and the coordinator falls back to the default when old settings hold one;
///  - holding back a Return pressed while the transcript is still being written (the
///    "deferred submit" API below is kept as inert stubs so the coordinator's flow is unchanged);
///  - counting the user's keystrokes for Live Typing: `UserInputMonitor` now reads only *when*
///    the last hardware key or click happened, never which key.
///
/// The cancel shortcut is a bare Escape by default, so it is registered only while there is a
/// session to cancel (`setDictating`). Holding it permanently would take Escape away from every
/// other app.
@MainActor
final class HotkeyManager {

    private static let log = Logger(subsystem: "com.subralabs.Dictari", category: "hotkey")

    /// What a registered combination does. The raw value is the Carbon hotkey id.
    enum Action: UInt32, CaseIterable, Sendable {
        case dictation = 1
        case cancel = 2
        case revision = 3
        case conversation = 4
        case pasteLast = 5
    }

    // MARK: Public API

    /// Interaction mode. In `.pushToTalk`, the dictation shortcut's release fires
    /// `onDeactivate`. In `.toggle`, releases are ignored.
    var mode: InteractionMode = .toggle {
        didSet {
            guard mode != oldValue else { return }
            endPushToTalkPoll()
        }
    }

    /// Fired when the dictation shortcut is pressed (MainActor).
    var onActivate: (() -> Void)?
    /// Fired when ⌘⌥⇧Space (Dictate and Fix Mistakes) is pressed.
    var onRevisionActivate: (() -> Void)?
    /// Fired when the conversation shortcut is pressed. Always a toggle: its release never
    /// routes, whatever the interaction mode. Holding a key for a whole conversation would
    /// defeat the mode.
    var onConversationActivate: (() -> Void)?
    /// Fired when the Paste Last Dictation shortcut is pressed. Its release means nothing.
    var onPasteLast: (() -> Void)?
    /// Fired on the release of the dictation (or correction) shortcut, only in `.pushToTalk` —
    /// or when the physical-key poll finds the key already up because the release never arrived.
    var onDeactivate: (() -> Void)?
    /// Fired when the cancel shortcut is pressed while a session is open.
    var onCancel: (() -> Void)?

    /// Whether the dictation shortcut is registered. Fired with nil when it becomes available.
    /// Registered hotkeys are not affected by Secure Event Input, so the only unavailable state
    /// is "not registered" (`.other`).
    var onAvailabilityChanged: ((HotkeyUnavailability?) -> Void)?
    private(set) var unavailability: HotkeyUnavailability? = .other
    var isAvailable: Bool { unavailability == nil }

    private(set) var dictationShortcut: Shortcut = .defaultDictation
    private(set) var cancelShortcut: Shortcut = .escape
    private(set) var conversationShortcut: Shortcut?
    private(set) var pasteLastShortcut: Shortcut?

    // Immutable scalar shared with Carbon's C callback; it carries no actor state.
    nonisolated fileprivate static let signature: OSType = 0x44494354 // "DICT"

    private var refs: [Action: EventHotKeyRef] = [:]
    private var handlerRef: EventHandlerRef?
    private var pointerMonitor: Any?
    private var started = false
    private var dictating = false
    /// Settings is recording a new shortcut. See `pause()`.
    private var paused = false
    private var registers: Bool { started && !paused }

    /// Shortcuts whose key is down, with the time of their last press. Used to tell an
    /// auto-repeat from a new press, and to know a release belongs to a press we routed.
    private var held: [Action: TimeInterval] = [:]

    /// Whether a shortcut that push-to-talk listens to is down right now.
    var isDictationKeyHeld: Bool { held[.dictation] != nil || held[.revision] != nil }

    init() {}

    isolated deinit {
        for ref in refs.values { UnregisterEventHotKey(ref) }
        if let handlerRef { RemoveEventHandler(handlerRef) }
        if let pointerMonitor { NSEvent.removeMonitor(pointerMonitor) }
        pushToTalkPollTask?.cancel()
    }

    /// Updates the dictation combo live. Throws without changing anything when the combination
    /// cannot be registered, so the coordinator can keep (and persist) the previous one.
    func setDictationShortcut(_ shortcut: Shortcut) throws {
        guard shortcut.isRegistrableGlobalHotkey() else { throw HotkeyError.unsafeShortcut }
        guard shortcut != dictationShortcut else { return }
        guard shortcut != cancelShortcut, shortcut != .revisionDictation,
              shortcut != conversationShortcut, shortcut != pasteLastShortcut else {
            throw HotkeyError.duplicateShortcut
        }
        if registers {
            try register(shortcut, as: .dictation)
            setAvailability(true)
        }
        dictationShortcut = shortcut
    }

    /// Updates the cancel combo. Registered right away only while a session is open.
    func setCancelShortcut(_ shortcut: Shortcut) throws {
        guard shortcut.isRegistrableGlobalHotkey(allowBareEscape: true) else {
            throw HotkeyError.unsafeShortcut
        }
        guard shortcut != cancelShortcut else { return }
        guard shortcut != dictationShortcut, shortcut != .revisionDictation,
              shortcut != conversationShortcut, shortcut != pasteLastShortcut else {
            throw HotkeyError.duplicateShortcut
        }
        if registers, dictating { try register(shortcut, as: .cancel) }
        cancelShortcut = shortcut
    }

    /// Arms (or, with nil, disarms) Conversation mode's shortcut. The coordinator passes only a
    /// shortcut `ConversationPolicy` accepted; the check is repeated here because this is the
    /// boundary where a combination is taken from every other app.
    func setConversationShortcut(_ shortcut: Shortcut?) throws {
        if let shortcut,
           ConversationPolicy.validate(shortcut, dictation: dictationShortcut,
                                       cancel: cancelShortcut, pasteLast: pasteLastShortcut) != nil {
            throw HotkeyError.conversationShortcutUnavailable
        }
        // An earlier registration can have failed (another app held the combination); every
        // settings push retries it rather than leaving the mode silently dead until relaunch.
        let retriesFailedRegistration = registers && shortcut != nil && refs[.conversation] == nil
        guard shortcut != conversationShortcut || retriesFailedRegistration else { return }
        unregister(.conversation)
        conversationShortcut = shortcut
        if registers, let shortcut {
            try register(shortcut, as: .conversation)
        }
    }

    /// Arms (or, with nil, disarms) the Paste Last Dictation shortcut. Checked and retried like
    /// Conversation mode's.
    func setPasteLastShortcut(_ shortcut: Shortcut?) throws {
        if let shortcut,
           let problem = PasteLastPolicy.validate(shortcut, dictation: dictationShortcut,
                                                  cancel: cancelShortcut, conversation: conversationShortcut) {
            throw problem == .unsafe ? HotkeyError.unsafeShortcut : HotkeyError.duplicateShortcut
        }
        let retriesFailedRegistration = registers && shortcut != nil && refs[.pasteLast] == nil
        guard shortcut != pasteLastShortcut || retriesFailedRegistration else { return }
        unregister(.pasteLast)
        pasteLastShortcut = shortcut
        if registers, let shortcut {
            try register(shortcut, as: .pasteLast)
        }
    }

    /// Tells the manager whether there is a session to cancel, which is when the cancel
    /// shortcut is registered. Registered first, so a system conflict cannot leave the logical
    /// state claiming a working cancel key; the menu and pill can still cancel if this throws.
    func setDictating(_ active: Bool) throws {
        guard active != dictating else { return }
        if active {
            if registers { try register(cancelShortcut, as: .cancel) }
            dictating = true
        } else {
            dictating = false
            unregister(.cancel)
        }
    }

    // MARK: Deferred submit (not available)

    /// Holding back a Return pressed after stop needs to see every keystroke, which this
    /// manager never does. The coordinator's calls are kept, and simply find no window: Return
    /// reaches the frontmost app as soon as it is pressed.
    func setDeferredSubmitOnStopEnabled(_ enabled: Bool) {}

    func claimDeferredSubmitWindow(openIfMissing: Bool) -> DeferredSubmitToken? { nil }

    func closeDeferredSubmitWindow(_ token: DeferredSubmitToken) {}

    func completeDeferredSubmitWindow(
        _ token: DeferredSubmitToken,
        inputWasPosted: Bool,
        replay: (UInt16) -> Bool
    ) -> DeferredSubmitCompletion {
        .noRequest
    }

    // MARK: Lifecycle

    /// Installs the Carbon handler and registers the shortcuts. Only the dictation shortcut is
    /// required: if another app already holds one of the other combinations, that one stays
    /// unarmed and dictation still works. If the dictation combination itself is taken,
    /// this throws but stays started: calling it again, or choosing another shortcut, retries.
    func start() throws {
        if !started {
            var eventTypes = [
                EventTypeSpec(eventClass: OSType(kEventClassKeyboard),
                              eventKind: UInt32(kEventHotKeyPressed)),
                EventTypeSpec(eventClass: OSType(kEventClassKeyboard),
                              eventKind: UInt32(kEventHotKeyReleased)),
            ]
            let status = InstallEventHandler(
                GetApplicationEventTarget(),
                hotkeyEventHandler,
                eventTypes.count,
                &eventTypes,
                Unmanaged.passUnretained(self).toOpaque(),
                &handlerRef
            )
            guard status == noErr else {
                setAvailability(false)
                throw HotkeyError.registrationFailed(status)
            }
            started = true
            installOwnPointerObserver()
            registerOptionalShortcuts()
        }
        try registerDictationShortcut()
    }

    private func registerOptionalShortcuts() {
        do { try register(.revisionDictation, as: .revision) } catch {
            Self.log.notice("Dictate and Fix Mistakes shortcut not registered: \(error.localizedDescription, privacy: .public)")
        }
        if let conversationShortcut {
            do { try register(conversationShortcut, as: .conversation) } catch {
                // Left unarmed; the next settings push retries it.
                Self.log.notice("conversation shortcut not registered: \(error.localizedDescription, privacy: .public)")
            }
        }
        if let pasteLastShortcut {
            do { try register(pasteLastShortcut, as: .pasteLast) } catch {
                Self.log.notice("paste last shortcut not registered: \(error.localizedDescription, privacy: .public)")
            }
        }
        if dictating { try? register(cancelShortcut, as: .cancel) }
    }

    private func registerDictationShortcut() throws {
        guard refs[.dictation] == nil else { return }
        do {
            try register(dictationShortcut, as: .dictation)
            setAvailability(true)
        } catch {
            setAvailability(false)
            throw error
        }
    }

    /// Lets go of every combination while Settings records a new shortcut: macOS gives a registered
    /// one to its action, so the recorder would never see it and a dictation would start instead.
    func pause() {
        guard !paused else { return }
        paused = true
        for action in Action.allCases { unregister(action) }
    }

    func resume() {
        guard paused else { return }
        paused = false
        guard started else { return }
        registerOptionalShortcuts()
        // `registerDictationShortcut` publishes a failure as "unavailable".
        try? registerDictationShortcut()
    }

    func stop() {
        paused = false
        for action in Action.allCases { unregister(action) }
        if let handlerRef { RemoveEventHandler(handlerRef) }
        handlerRef = nil
        if let pointerMonitor { NSEvent.removeMonitor(pointerMonitor) }
        pointerMonitor = nil
        endPushToTalkPoll()
        started = false
        setAvailability(false)
    }

    // MARK: Events

    /// Auto-repeats of a held shortcut arrive well inside this interval; a new press after a
    /// release that never reached us comes later than this, so it is not mistaken for a repeat.
    private static let repeatWindow: TimeInterval = 0.6

    /// Called on the MainActor for every press or release of a registered combination.
    /// `time` is the event's own timestamp (seconds since boot).
    func receive(_ action: Action, pressed: Bool, at time: TimeInterval) {
        if pressed {
            guard !paused else { return } // already on its way when the recorder opened
            if let last = held[action], time - last < Self.repeatWindow {
                held[action] = time
                return // auto-repeat: never routed (in toggle mode it would flip dictation)
            }
            held[action] = time
        } else {
            guard held.removeValue(forKey: action) != nil else { return }
        }
        UserInputMonitor.shared.noteShortcut(pressed: pressed, held: !held.isEmpty, at: time)

        switch action {
        case .dictation, .revision:
            if pressed {
                action == .dictation ? onActivate?() : onRevisionActivate?()
                if mode == .pushToTalk { beginPushToTalkPoll(for: action) }
            } else if mode == .pushToTalk {
                endPushToTalkPoll()
                onDeactivate?()
            }
        case .conversation:
            if pressed { onConversationActivate?() }
        case .pasteLast:
            if pressed { onPasteLast?() }
        case .cancel:
            if pressed, dictating { onCancel?() }
        }
    }

    // MARK: Push-to-talk release recovery

    private var pushToTalkPollTask: Task<Void, Never>?
    private static let pushToTalkPollInterval: Duration = .milliseconds(60)

    /// A release is an event, and events can be lost (the shortcut unregistered mid-hold, the
    /// Mac asleep). Losing it would leave dictation listening with nobody holding the key. So
    /// while — and only while — a push-to-talk hold is active, poll the key's hardware state.
    /// It acts only after it has seen the key down at least once: if this Mac does not report
    /// key state to Dictari, the poll does nothing rather than stop every hold at once.
    private func beginPushToTalkPoll(for action: Action) {
        endPushToTalkPoll()
        let keyCode = action == .revision ? Shortcut.revisionDictation.keyCode : dictationShortcut.keyCode
        pushToTalkPollTask = Task { @MainActor [weak self] in
            var seenDown = false
            var upSamples = 0
            while !Task.isCancelled {
                try? await Task.sleep(for: Self.pushToTalkPollInterval)
                guard !Task.isCancelled, let self else { return }
                guard self.held[action] != nil, self.mode == .pushToTalk else { return }
                if CGEventSource.keyState(.combinedSessionState, key: CGKeyCode(keyCode)) {
                    seenDown = true
                    upSamples = 0
                    continue
                }
                guard seenDown else { continue }
                // Two consecutive "up" samples: a normal release arrives first and ends the poll.
                upSamples += 1
                guard upSamples >= 2 else { continue }
                Self.log.notice("push-to-talk key is up but its release never arrived; stopping")
                self.pushToTalkPollTask = nil
                self.held[action] = nil
                UserInputMonitor.shared.noteShortcut(pressed: false, held: !self.held.isEmpty,
                                                     at: ProcessInfo.processInfo.systemUptime)
                self.onDeactivate?()
                return
            }
        }
    }

    private func endPushToTalkPoll() {
        pushToTalkPollTask?.cancel()
        pushToTalkPollTask = nil
    }

    /// Clicks on Dictari's own windows (the pill's buttons) cannot move anyone's caret, so Live
    /// Typing must not take them for the user clicking elsewhere. A local monitor sees only
    /// events already addressed to this app.
    private func installOwnPointerObserver() {
        guard pointerMonitor == nil else { return }
        pointerMonitor = NSEvent.addLocalMonitorForEvents(
            matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown]
        ) { event in
            UserInputMonitor.shared.noteOwnPointerPress(at: event.timestamp)
            return event
        }
    }

    // MARK: Registration

    /// Registers the new combination before letting go of the old one, so a conflict leaves the
    /// working shortcut in place.
    private func register(_ shortcut: Shortcut, as action: Action) throws {
        let ref = try Self.makeRegistration(shortcut, action: action)
        unregister(action)
        refs[action] = ref
    }

    private func unregister(_ action: Action) {
        if let ref = refs.removeValue(forKey: action) { UnregisterEventHotKey(ref) }
        // A release for a combination we no longer own will never arrive.
        if held.removeValue(forKey: action) != nil, held.isEmpty {
            UserInputMonitor.shared.noteShortcut(pressed: false, held: false,
                                                 at: ProcessInfo.processInfo.systemUptime)
        }
    }

    private static func makeRegistration(_ shortcut: Shortcut, action: Action) throws -> EventHotKeyRef {
        guard shortcut.isRegistrableGlobalHotkey(allowBareEscape: action == .cancel) else {
            throw HotkeyError.unsafeShortcut
        }
        var ref: EventHotKeyRef?
        let status = RegisterEventHotKey(
            UInt32(shortcut.keyCode),
            carbonModifiers(shortcut.modifierFlags),
            EventHotKeyID(signature: signature, id: action.rawValue),
            GetApplicationEventTarget(),
            UInt32(kEventHotKeyExclusive),
            &ref
        )
        guard status == noErr, let ref else { throw HotkeyError.registrationFailed(status) }
        return ref
    }

    nonisolated static func carbonModifiers(_ flags: NSEvent.ModifierFlags) -> UInt32 {
        var value: UInt32 = 0
        if flags.contains(.command) { value |= UInt32(cmdKey) }
        if flags.contains(.option) { value |= UInt32(optionKey) }
        if flags.contains(.control) { value |= UInt32(controlKey) }
        if flags.contains(.shift) { value |= UInt32(shiftKey) }
        return value
    }

    private func setAvailability(_ available: Bool) {
        let next: HotkeyUnavailability? = available ? nil : .other
        guard next != unavailability else { return }
        unavailability = next
        onAvailabilityChanged?(next)
    }
}

// MARK: - Deferred submit types

/// Kept so the coordinator's deferred-submit flow compiles unchanged; `HotkeyManager` never
/// hands one out.
struct DeferredSubmitToken: Equatable, Sendable {
    fileprivate let generation: UInt64
}

enum DeferredSubmitCompletion: Equatable, Sendable {
    case noRequest
    case discarded
    case posted
    case replayFailed
}

// MARK: - Errors

enum HotkeyError: LocalizedError {
    case registrationFailed(OSStatus)
    case duplicateShortcut
    case unsafeShortcut
    case conversationShortcutUnavailable

    var errorDescription: String? {
        switch self {
        case .registrationFailed(let status):
            return String(localized: "The system shortcut could not be registered (\(status)). Choose a different combination.",
                          comment: "Shortcut error; %d is the system error code")
        case .duplicateShortcut:
            return String(localized: "Choose a different shortcut. This combination already has an action.")
        case .unsafeShortcut:
            return String(localized: "Add Command, Option, Control or Shift, or choose a function key.",
                          comment: "Shortcut error: the shortcut needs a modifier key")
        case .conversationShortcutUnavailable:
            return String(localized: "The Conversation Mode shortcut needs a modifier or a function key, and must differ from the other shortcuts.",
                          comment: "Shortcut error")
        }
    }
}

// MARK: - Carbon callback

/// Carbon calls this on the main thread, through the application event target. It reads only
/// the registered hotkey's id and the event time, then hands policy to the MainActor.
private func hotkeyEventHandler(
    _ nextHandler: EventHandlerCallRef?,
    _ event: EventRef?,
    _ userData: UnsafeMutableRawPointer?
) -> OSStatus {
    guard let event, let userData else { return OSStatus(eventNotHandledErr) }

    var hotKeyID = EventHotKeyID()
    let status = GetEventParameter(
        event,
        EventParamName(kEventParamDirectObject),
        EventParamType(typeEventHotKeyID),
        nil,
        MemoryLayout<EventHotKeyID>.size,
        nil,
        &hotKeyID
    )
    guard status == noErr else { return status }
    guard hotKeyID.signature == HotkeyManager.signature,
          let action = HotkeyManager.Action(rawValue: hotKeyID.id) else {
        return OSStatus(eventNotHandledErr)
    }

    let kind = GetEventKind(event)
    let pressed = kind == UInt32(kEventHotKeyPressed)
    guard pressed || kind == UInt32(kEventHotKeyReleased) else { return OSStatus(eventNotHandledErr) }
    let time = GetEventTime(event)

    let manager = Unmanaged<HotkeyManager>.fromOpaque(userData).takeUnretainedValue()
    Task { @MainActor in manager.receive(action, pressed: pressed, at: time) }
    return noErr
}
