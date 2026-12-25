// MenuBarController.swift
// Dictari — a system-managed NSStatusItem menu, with no custom presentation window.
// Observation: uses withObservationTracking to react to coordinator.state
// without a timer or polling loop. Idle cost is effectively zero.

import AppKit
import Observation

// MARK: - Controller

@MainActor
final class MenuBarController {

    // MARK: Dependencies

    private let coordinator: AppCoordinator

    // MARK: AppKit objects

    private var statusItem: NSStatusItem?
    private lazy var content = MenuBarMenu(presentation: menuPresentation)

    /// Key of the Core Animation opacity loop that breathes the icon while the model loads.
    /// The loop runs on the render server, so it costs no timer and no redraw on the main
    /// thread; it exists only during `.loading`.
    private static let breatheKey = "dictari.breathe"
    /// While the menu is open AppKit draws its highlight in the button's layer: dimming that
    /// layer would dim the highlight too, so the cue pauses until the menu closes.
    private var isMenuOpen = false
    /// Reduce Motion can change while the app runs; the token is kept for the app's lifetime
    /// (the controller lives as long as the status item).
    private var reduceMotionObserver: NSObjectProtocol?

    // MARK: Init

    init(coordinator: AppCoordinator) {
        self.coordinator = coordinator
    }

    // MARK: - Public API

    /// Create the status bar item and register the observation loop.
    /// Call once from `AppCoordinator.startServices()`.
    func install() {
        guard statusItem == nil else { return }
        content.onAction = { [weak self] action in self?.perform(action) }
        content.onOpenChange = { [weak self] isOpen in
            guard let self else { return }
            self.isMenuOpen = isOpen
            self.render()
            // Opened over System Settings, no app has come to the front since the permission was
            // granted there. An open menu is updated in place.
            if isOpen, !self.coordinator.state.isActive { self.coordinator.refreshPermissions() }
        }
        reduceMotionObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification,
            object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.render() }
        }
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        // Assigning the menu lets AppKit own material, tracking, keyboard navigation,
        // positioning and dismissal. No custom window, backdrop or event monitors.
        item.menu = content.menu
        item.button?.setAccessibilityLabel("Dictari")
        statusItem = item
        applyState()
    }

    /// Onboarding uses the same native status-item action as a user click.
    func revealMenu() {
        statusItem?.button?.performClick(nil)
    }

    // MARK: - Observation loop (timer-free)

    /// Registers one round of withObservationTracking; re-registers after each change.
    /// The closure is always delivered on the @MainActor because both the coordinator
    /// and this class are @MainActor-isolated.
    private func observeState() {
        withObservationTracking {
            // Access every property the icon depends on so any of them re-triggers this.
            _ = coordinator.state
            _ = coordinator.modelState
            _ = coordinator.permissions
            _ = coordinator.hotkeyAttention
            _ = coordinator.settings.data
            _ = coordinator.lastTranscript
            _ = coordinator.history.entries
            _ = coordinator.mediaLibrary.isBusy
            _ = coordinator.updater.isConfigured
            _ = coordinator.updater.canCheckForUpdates
        } onChange: { [weak self] in
            // onChange fires on an unspecified thread — hop to main before touching UI.
            Task { @MainActor [weak self] in
                self?.applyState()
            }
        }
    }

    private func applyState() {
        render()
        content.update(menuPresentation)
        // Re-register for the next change.
        observeState()
    }

    private func render() {
        let image = stateImage(for: currentIconState)
        image?.isTemplate = true
        statusItem?.button?.image = image
        updateBreathing()
        statusItem?.button?.toolTip = String(localized: "Dictari — \(feedbackPresentation.statusLabel)",
                                              comment: "Menu bar icon tooltip; the argument is the current status")
    }

    // MARK: - Icon mapping (strict B&W; isTemplate handled above)

    /// What the icon should actually show, collapsing four independent signals
    /// (dictation state, model state, permissions, hotkey) into one glyph.
    /// Order matters: an in-flight or just-finished dictation is the user's immediate truth;
    /// background loading and permission attention are consulted only while idle.
    private enum IconState {
        case loading
        case attention          // failed model, missing permission, or hotkey not armed
        case listening
        case transcribing
        case success
        case error
        case ready
    }

    private var feedbackPresentation: AppFeedbackPresentation {
        AppFeedbackPresentation.resolve(
            dictation: coordinator.state,
            model: coordinator.modelState,
            attentionReason: attentionReason
        )
    }

    private var attentionReason: String? {
        AppAttentionReason.resolve(
            model: coordinator.modelState,
            hasAccessibility: coordinator.permissions.accessibility,
            hasMicrophone: coordinator.permissions.microphone,
            hotkeyUnavailability: coordinator.hotkeyAttention
        )
    }

    private var currentIconState: IconState {
        switch feedbackPresentation {
        case .loading: return .loading
        case .attention: return .attention
        case .listening: return .listening
        case .transcribing: return .transcribing
        case .success: return .success
        case .error: return .error
        case .ready, .cancelled: return .ready
        }
    }

    private func stateImage(for icon: IconState) -> NSImage? {
        switch icon {
        case .loading:
            // When breathing, the glyph is drawn at full strength and the layer's opacity does
            // the dimming (see `updateBreathing`). When the cue is paused (Reduce Motion, menu
            // open) the glyph itself carries a static dim, so loading still reads as not ready.
            return dimmedWaveform(fraction: shouldBreathe ? 1.0 : 0.55, description: String(localized: "Loading model", comment: "Menu bar icon accessibility description"))
        case .attention:
            // Same glyph family as every other state, struck through. A yellow-alert
            // triangle is the system's vocabulary for "something broke"; here nothing is
            // broken — dictation is simply switched off until a grant arrives.
            return NSImage(systemSymbolName: "waveform.slash",
                           accessibilityDescription: String(localized: "Needs attention", comment: "Menu bar icon accessibility description"))
        case .listening:
            return NSImage(systemSymbolName: "waveform", accessibilityDescription: String(localized: "Listening", comment: "Menu bar icon accessibility description"))
        case .transcribing:
            return NSImage(systemSymbolName: "ellipsis", accessibilityDescription: String(localized: "Transcribing", comment: "Menu bar icon accessibility description"))
        case .success:
            return NSImage(systemSymbolName: "checkmark", accessibilityDescription: String(localized: "Dictation complete", comment: "Menu bar icon accessibility description"))
        case .error:
            return NSImage(systemSymbolName: "waveform.slash", accessibilityDescription: String(localized: "Dictation failed", comment: "Menu bar icon accessibility description"))
        case .ready:
            // Full-strength template tint stays legible: white on a dark menu bar,
            // black on a light one. Ready must not look disabled.
            return NSImage(systemSymbolName: "waveform", accessibilityDescription: String(localized: "Ready", comment: "Menu bar status: ready to dictate"))
        }
    }

    /// Returns "waveform" at reduced alpha. We achieve "dimmed" via NSImage configuration
    /// rather than color: template images respect the button's `appearsDisabled`; a simple
    /// opacity tweak keeps it monochrome.
    private func dimmedWaveform(fraction: CGFloat, description: String) -> NSImage? {
        guard let base = NSImage(systemSymbolName: "waveform", accessibilityDescription: description) else { return nil }
        let size = base.size
        let dimmed = NSImage(size: size, flipped: false) { rect in
            base.draw(in: rect, from: .zero, operation: .sourceOver, fraction: fraction)
            return true
        }
        dimmed.isTemplate = base.isTemplate
        return dimmed
    }

    /// A first-run model download can take minutes; without *some* motion the icon looks
    /// frozen and indistinguishable from a hang. Only `.loading` breathes, and never with
    /// Reduce Motion or while the menu is open.
    private var shouldBreathe: Bool {
        guard case .loading = feedbackPresentation else { return false }
        return !isMenuOpen && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
    }

    /// Adds or removes the opacity loop on the button's layer to match `shouldBreathe`.
    /// A layer animation replaces the old 1.6 s image swap, which jumped between two alphas
    /// instead of easing between them.
    private func updateBreathing() {
        guard let button = statusItem?.button else { return }
        button.wantsLayer = true
        guard let layer = button.layer else { return }
        guard shouldBreathe else {
            layer.removeAnimation(forKey: Self.breatheKey)
            return
        }
        guard layer.animation(forKey: Self.breatheKey) == nil else { return }
        let breathe = CABasicAnimation(keyPath: "opacity")
        breathe.fromValue = 0.75
        breathe.toValue = 0.30
        breathe.duration = 1.6           // one half-beat, as slow as the old timer
        breathe.autoreverses = true
        breathe.repeatCount = .infinity
        breathe.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        // Kept if the status bar window goes off screen, so the loop does not silently end.
        breathe.isRemovedOnCompletion = false
        layer.add(breathe, forKey: Self.breatheKey)
    }

    // MARK: - Native menu snapshot and action routing

    private var menuPresentation: MenuBarPresentation {
        let app = coordinator
        let action = PrimaryDictationAction.resolve(for: app.state)
        let profiles = DictationProfile.allCases.map {
            MenuBarPresentation.ProfileInput(id: $0.rawValue, name: $0.label)
        } + (app.settings.data.customDictationProfiles ?? []).map {
            MenuBarPresentation.ProfileInput(id: $0.id, name: $0.name)
        }
        return MenuBarPresentation.resolve(.init(
            dictationState: app.state,
            feedback: feedbackPresentation,
            isMediaBusy: app.mediaLibrary.isBusy,
            shortcut: action == .start ? app.settings.data.dictationShortcut.displayString : nil,
            profiles: profiles,
            builtInProfileCount: DictationProfile.allCases.count,
            activeProfileID: app.settings.data.activeDictationProfileID,
            activeProfileName: app.settings.data.activeDictationProfileName,
            transcript: app.latestTranscript,
            pasteShortcut: app.pasteLastShortcut?.displayString,
            updatesVisible: app.updater.isConfigured && app.updater.isEnabled,
            updatesEnabled: app.updater.canCheckForUpdates
        ))
    }

    private func perform(_ action: MenuBarMenu.Action) {
        switch action {
        case .dictation:
            guard !coordinator.mediaLibrary.isBusy else { return }
            // Re-resolve at activation: a hotkey can change state while the menu is open.
            switch PrimaryDictationAction.resolve(for: coordinator.state) {
            case .start: coordinator.startDictation()
            case .stop: coordinator.stopDictation()
            case .cancel: coordinator.cancelDictation()
            }
        case .profile(let id):
            guard DictationProfile.allCases.contains(where: { $0.rawValue == id })
                    || (coordinator.settings.data.customDictationProfiles ?? []).contains(where: { $0.id == id })
            else { return }
            coordinator.settings.data.selectedDictationProfile = id
        case .copy(let text):
            guard !text.isEmpty else { return }
            let pasteboard = NSPasteboard.general
            pasteboard.clearContents()
            pasteboard.setString(text, forType: .string)
        case .pasteLast:
            // The menu never activates Dictari, so the app in front is still the one the user was
            // in. But an open menu takes the keys, ⌘V included: wait until it has closed.
            Task { [weak self] in
                _ = await BoundedWait.until(within: .seconds(1)) { self?.isMenuOpen != true }
                self?.coordinator.pasteLastDictation()
            }
        case .settings: coordinator.openSettings()
        case .updates: coordinator.updater.checkForUpdates()
        case .quit: coordinator.quit()
        }
    }
}
