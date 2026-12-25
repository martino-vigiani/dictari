// PillController.swift
// Dictari — manages the floating pill panel.
//
// The pill is a non-activating overlay: its explicit controls accept clicks, but the panel never
// becomes key/main and transparent space passes through. Position is chosen from the presets in
// Settings (no dragging — dragging made the panel steal focus).

import AppKit
import Observation
import SwiftUI

/// A panel that refuses key/main status — it must never interrupt the user's active app.
private final class NonActivatingPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    /// AppKit pulls windows back onto the screen by default. The pill's panel is mostly
    /// transparent, so keeping the whole panel on screen kept the visible pill far from the
    /// edge — near the sides it stopped following the pointer. The controller clamps the
    /// visible content itself, so the panel is allowed to hang off.
    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect {
        frameRect
    }
}

@MainActor
final class PillController {
    private let coordinator: AppCoordinator
    private var panel: NonActivatingPanel?
    private weak var hostingView: PillHostingView?
    /// A second panel allocated before the first hotkey press. Recovery moves the existing hosting
    /// view onto it, preserving SwiftUI state without constructing presentation objects while a
    /// dictation is starting.
    private var standbyPanel: NonActivatingPanel?
    private var activeSurfaceSlot: PillSurfaceSlot = .primary
    private var promotionsUsed = 0
    private var fadeOutTask: Task<Void, Never>?
    private var revealGeneration: UInt = 0
    private var presentationRequested = false
    private var settingsForeground = false
    /// Whether the pointer is over the drawn pill, as last reported to the coordinator.
    private var pointerInside = false
    private var workspaceObservers: [NSObjectProtocol] = []

    /// Samples the pointer only while the pill is visible. Besides driving "Near Cursor", this
    /// switches the whole NSPanel between interactive and click-through. An NSView returning nil
    /// from `hitTest` is not enough: WindowServer can still choose the transparent 384 x 236 panel
    /// and prevent the window underneath from receiving the click.
    private var pointerTimer: DispatchSourceTimer?
    /// Near Cursor only: one sample per display frame, so the pill moves with the pointer at the
    /// screen's own rate (120 Hz on ProMotion). It runs only while the pill is actually following;
    /// a settled or held pill pauses it and costs no more than a fixed position does.
    private var displayLink: CADisplayLink?
    private var displayLinkTarget: PillDisplayLinkTarget?
    private var dwell = PillCursorDwell()
    /// True while the panel glides back to the pointer after a pause in following.
    private var isCatchingUp = false
    private var lastFollowTimestamp: CFTimeInterval = 0
    /// Following is suspended by a state with controls or by the pointer on the pill.
    private var followHeld = false
    /// True while a frozen pill glides back on screen; a follow that resumes meanwhile must
    /// cancel it, or the window animation keeps overriding the follow's own frame updates.
    private var isClampGliding = false
    /// Distinguishes overlapping glides, so an older one finishing does not clear the flag early.
    private var clampGlideGeneration: UInt = 0
    /// Last origin actually applied, so a stationary pointer costs nothing.
    private var lastCursorOrigin: NSPoint = .zero
    /// Off-screen sentinel so the very first tick always positions the panel.
    private static let unknownMouseLocation = NSPoint(x: -.greatestFiniteMagnitude, y: 0)
    private var lastMouseLocation = PillController.unknownMouseLocation

    /// Panel just big enough for the widest pill state plus a hair of breathing room.
    private let panelSize = PillGeometry.panelSize

    /// Strong ease-out (Emil's UI curve) for the soft window fade in/out.
    private static let easeOut = CAMediaTimingFunction(controlPoints: 0.23, 1, 0.32, 1)

    init(coordinator: AppCoordinator) {
        self.coordinator = coordinator
        buildPanel()
        prepareStandbySurfaceIfNeeded()
        observeVisibleGeometry()
        // A Space change may require re-ordering this one window. Ordinary application
        // switches need no re-fronting: the overlay has its own cross-application role.
        for name in [NSWorkspace.activeSpaceDidChangeNotification] {
            workspaceObservers.append(NSWorkspace.shared.notificationCenter.addObserver(
                forName: name, object: nil, queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    guard let self, !self.isSuppressedBySettings, self.coordinator.pillVisible,
                          self.panel?.isVisible == true else { return }
                    self.orderPanelFront()
                }
            })
        }
    }

    // MARK: - Public API

    /// Show the pill with a soft fade-in (never makes key / never activates the app).
    func show() {
        presentationRequested = true
        guard let panel, !isSuppressedBySettings else { return }
        fadeOutTask?.cancel()
        revealGeneration &+= 1
        promotionsUsed = 0
        let generation = revealGeneration
        updateInteractiveRegion()
        // The panel is placed directly: it either appears here invisible or is re-anchored by a
        // presentation change, and a fresh presentation starts with no dwell or glide pending.
        dwell.reset()
        isCatchingUp = false
        positionPanel(panel, reusingCurrentScreen: false)
        // Also reconciles the display link with the position, which may have just changed in
        // Settings (refresh() lands here while the pill is visible).
        startPointerTracking()
        updateMousePassthrough()
        if panel.isVisible {
            // An interrupted exit reverses from its current presentation instead of restarting.
            coordinator.setPillVisible(true)
            orderPanelFront()
            return
        }
        // Commit an invisible starting frame before exposing the window. Otherwise SwiftUI's
        // first render already contains pillVisible=true and no entrance can interpolate.
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) { coordinator.setPillVisible(false) }
        panel.alphaValue = 1
        orderPanelFront()
        CATransaction.flush()
        DispatchQueue.main.async { [weak self] in
            guard let self, self.revealGeneration == generation,
                  self.presentationRequested, !self.isSuppressedBySettings else { return }
            self.coordinator.setPillVisible(true)
        }
    }

    private func orderPanelFront() {
        guard let panel else { return }
        let generation = revealGeneration
        // Dictari is normally inactive while it presents the overlay. This API orders the
        // panel above the active application's windows without making it key or main.
        panel.orderFrontRegardless()

        // AppKit can keep `isVisible == true` after the panel's WindowServer device has become
        // detached from every Space. Re-ordering that stale device is a no-op, so verify after
        // one display frame and replace it with a fresh NSPanel if necessary.
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(20)) {
            [weak self, weak panel] in
            guard let self, let panel, self.panel === panel,
                  self.revealGeneration == generation,
                  self.presentationRequested, !self.isSuppressedBySettings else { return }

            let backingState = PillWindowRecovery.backingState(for: panel.windowNumber)
            switch PillWindowRecovery.action(
                presentationRequested: self.presentationRequested,
                settingsForeground: self.isSuppressedBySettings,
                activeSlot: self.activeSurfaceSlot,
                appKitVisible: panel.isVisible,
                backingState: backingState,
                promotionsUsed: self.promotionsUsed
            ) {
            case .noAction:
                if PillWindowRecovery.shouldReplenishStandby(
                    promotionsUsed: self.promotionsUsed,
                    coordinatorStateIsActive: self.coordinator.state.isActive,
                    backingState: backingState
                ) {
                    // An always-visible idle pill may not produce another state change. Refill
                    // its reserve and re-arm the bounded budget as soon as the promoted surface
                    // is proven healthy. A later Space change is a new failure, not a retry loop.
                    self.prepareStandbySurfaceIfNeeded()
                    self.promotionsUsed = 0
                }
                return
            case .promote(let slot):
                self.promoteStandbySurface(replacing: panel, as: slot, generation: generation)
            case .exhausted:
                // One final order request is cheap and bounded. Do not recurse or allocate here.
                panel.orderFrontRegardless()
            }
        }
    }

    private func promoteStandbySurface(
        replacing detachedPanel: NonActivatingPanel,
        as replacementSlot: PillSurfaceSlot,
        generation: UInt
    ) {
        guard panel === detachedPanel, revealGeneration == generation,
              presentationRequested, !isSuppressedBySettings,
              replacementSlot == activeSurfaceSlot.alternate,
              let replacement = standbyPanel,
              let hostingView
        else { return }

        // Stop the stale SwiftUI surface from continuing to submit constraints to an invalid
        // window device, then promote the surface prepared at launch. Coordinator state and the
        // in-flight dictation remain untouched, and no presentation objects are allocated here.
        standbyPanel = nil
        detachedPanel.contentView = nil
        detachedPanel.close()
        replacement.contentView = hostingView
        panel = replacement
        activeSurfaceSlot = replacementSlot
        promotionsUsed += 1

        updateInteractiveRegion()
        positionPanel(replacement, reusingCurrentScreen: false)
        // The display link belongs to the hosting view's old window and display; rebuild it on
        // the panel that now hosts the view.
        stopDisplayLink()
        startDisplayLinkIfNeeded()
        updateMousePassthrough()
        replacement.alphaValue = 1
        // Validate the promoted surface once. The per-presentation promotion budget prevents a
        // failed replacement from entering an allocation or retry loop.
        orderPanelFront()
    }

    /// Soft fade-out. `force` overrides the always-show preference (used by the idle timeout).
    func hide(force: Bool = false) {
        guard force || !coordinator.settings.data.alwaysShowPill else { return }
        presentationRequested = false
        revealGeneration &+= 1
        stopPointerTracking()
        guard let panel, panel.isVisible else { return }

        // Animate the content away first, then remove the window. Previously the window's
        // alpha was faded while the SwiftUI content underneath was unchanged, so an error bar
        // or the transcript box read as dissolving rather than as dismissing — and if the
        // state flipped to idle mid-fade the content swapped abruptly behind the fade.
        coordinator.setPillVisible(false)

        fadeOutTask?.cancel()
        fadeOutTask = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: .milliseconds(Int(Motion.pillExitMilliseconds))) }
            catch { return }
            guard !Task.isCancelled, let self, let panel = self.panel else { return }
            // show() may have re-shown it in the meantime.
            guard !self.coordinator.pillVisible else { return }
            panel.orderOut(nil)
        }
    }

    /// Settings suppress only the resting pill's presentation (see
    /// `PillPresentationPolicy.suppressedBySettings`), never the capture/revision lifecycle and
    /// never live feedback. A normal hide while suppressed still clears the request so expired
    /// feedback cannot reappear later.
    func setSettingsForeground(_ active: Bool) {
        guard settingsForeground != active else { return }
        settingsForeground = active
        applySettingsSuppression()
    }

    private var isSuppressedBySettings: Bool {
        PillPresentationPolicy.suppressedBySettings(
            settingsForeground: settingsForeground,
            state: coordinator.state,
            offerVisible: coordinator.pillOffer != nil
        )
    }

    /// Re-evaluated when Settings changes foreground status and on every pill state change: a
    /// dictation started from Settings must appear, and the pill returning to rest must yield.
    private func applySettingsSuppression() {
        if isSuppressedBySettings {
            guard panel?.isVisible == true else { return }
            revealGeneration &+= 1
            fadeOutTask?.cancel()
            stopPointerTracking()
            coordinator.setPillVisible(false)
            panel?.orderOut(nil)
        } else if presentationRequested, panel?.isVisible != true {
            show()
        }
    }

    /// Re-apply position / visibility when settings change.
    func refresh() {
        if PillPresentationPolicy.shouldShow(
            alwaysShowPill: coordinator.settings.data.alwaysShowPill,
            dictationIsActive: coordinator.state.isActive
        ) {
            show()
        } else {
            hide(force: true)
        }
    }

    /// Re-clamp the transparent host whenever the drawn pill changes width. Cursor tracking skips
    /// stationary samples by design; without this observation a success/error expansion near a
    /// display edge could stay clipped until the mouse moved again.
    private func observeVisibleGeometry() {
        withObservationTracking {
            _ = coordinator.state
            _ = coordinator.settings.data.pillStyle
            _ = coordinator.settings.data.pillPosition
            _ = coordinator.pillExpanded
            _ = coordinator.transcriptExpanded
            _ = coordinator.pillWritingVisible
            _ = coordinator.pillWritingExpanded
            _ = coordinator.conversationPillLayout
            // The inserted-text receipt changes size without a state change of its own (setting, transcript).
            _ = coordinator.insertedTranscriptVisible
            // Try again appears under a standing error once the model is back.
            _ = coordinator.pillOffer
            // The compact pill grows for its words while the state stays `.listening`.
            _ = coordinator.showsNoSoundYet
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.updateInteractiveRegion()
                self.applySettingsSuppression()
                if self.coordinator.settings.data.pillPosition == .cursor,
                   self.coordinator.pillVisible, let panel = self.panel, panel.isVisible {
                    // Fixed presets keep the host still throughout a morph. Only cursor mode
                    // needs a new clamp when its visible bounds grow near a screen edge. A
                    // frozen pill (it has controls, the pointer is on it, or it settled under a
                    // resting pointer) is clamped where it stands: re-anchoring to the pointer
                    // made Expand jump away from it. A following pill re-anchors by gliding on
                    // the next frame; a jump read as the pill escaping.
                    if self.isFollowingCursor(pointerInsidePill: self.pointerInside) {
                        if let link = self.displayLink {
                            self.resumeFollow(link, catchUp: true)
                        } else {
                            self.positionPanel(panel, reusingCurrentScreen: true)
                        }
                    } else {
                        self.clampFrozenPanel(panel)
                    }
                }
                if self.coordinator.pillVisible, self.panel?.isVisible == true {
                    // A state change can grow the pill under a still pointer; report it so a
                    // copied pill that appears beneath the pointer is treated as hovered.
                    self.updateMousePassthrough(forceReport: true)
                }
                if !self.coordinator.state.isActive {
                    // Replenish outside the start-dictation path for a later presentation.
                    self.prepareStandbySurfaceIfNeeded()
                }
                self.observeVisibleGeometry()
            }
        }
    }

    // MARK: - Panel construction

    private func buildPanel() {
        let p = makePanel()
        let host = PillHostingView(rootView: AnyView(PillView().environment(coordinator)))
        host.frame = NSRect(origin: .zero, size: panelSize)
        host.layer?.backgroundColor = NSColor.clear.cgColor
        p.contentView = host
        panel = p
        hostingView = host
        updateInteractiveRegion()
    }

    private func prepareStandbySurfaceIfNeeded() {
        guard standbyPanel == nil else { return }
        standbyPanel = makePanel()
    }

    private func makePanel() -> NonActivatingPanel {
        let panel = NonActivatingPanel(
            contentRect: NSRect(origin: .zero, size: panelSize),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        // A floating tool palette belongs to its application's window group. This is an
        // independent overlay, with its elevation supplied explicitly by the window level.
        panel.isFloatingPanel = false
        panel.level = .statusBar               // keep the overlay above other applications
        panel.hidesOnDeactivate = false
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = false                // no window halo — only the black pill shows
        panel.collectionBehavior = [.canJoinAllSpaces, .canJoinAllApplications,
                                    .fullScreenAuxiliary, .transient, .ignoresCycle]
        // Start fully click-through. The pointer sampler enables input only while the pointer is
        // over the pixels occupied by the visible pill.
        panel.ignoresMouseEvents = true
        panel.isMovableByWindowBackground = false
        panel.isReleasedWhenClosed = false
        panel.animationBehavior = .none
        return panel
    }

    private var visibleSize: CGSize {
        PillGeometry.visibleSize(
            state: coordinator.state, style: coordinator.settings.data.pillStyle,
            idleMenuExpanded: coordinator.pillExpanded, transcriptExpanded: coordinator.transcriptExpanded,
            conversation: coordinator.conversationPillLayout,
            insertedTranscript: coordinator.insertedTranscriptVisible,
            writingVisible: coordinator.pillWritingVisible, writingExpanded: coordinator.pillWritingExpanded,
            offer: coordinator.pillOffer, noSoundYet: coordinator.showsNoSoundYet
        )
    }

    private func updateInteractiveRegion() {
        guard let hostingView else { return }
        let size = visibleSize
        hostingView.interactiveRect = PillGeometry.interactiveRect(
            size: size,
            position: coordinator.settings.data.pillPosition,
            isFlipped: hostingView.isFlipped
        )
    }

    // MARK: - Pointer tracking and click-through

    /// Track the pointer while the pill is on screen. For fixed positions the tick performs one
    /// location read and one rectangle containment check. In "Near Cursor" the same tick also
    /// gates a display link that moves the panel once per display frame while it follows.
    ///
    /// This polls `NSEvent.mouseLocation` rather than subscribing to mouse events. A global
    /// event monitor looked cheaper and was tried first, but its delivery is not dependable
    /// across states: the pill tracked the cursor once dictation had finished and stood still
    /// for the whole time it was actually listening. `mouseLocation` is a direct read of the
    /// current pointer position and is correct regardless of what is going on with event routing.
    ///
    /// The timer and the display link exist only while the pill is visible, so a hidden pill has
    /// zero idle cost. A 16 ms timer is not aligned with the display, so on a 120 Hz screen the
    /// pill trembled behind the pointer; the display link fixes that, but a per-frame callback
    /// is only worth paying while the pill is actually moving, so it is paused otherwise.
    private func startPointerTracking() {
        if pointerTimer == nil {
            let timer = DispatchSource.makeTimerSource(queue: .main)
            // 60 Hz keeps the click-through boundary ahead of a normal mouse click. The panel
            // property is written only when the boundary is crossed.
            timer.schedule(deadline: .now(), repeating: .milliseconds(16), leeway: .milliseconds(4))
            timer.setEventHandler { [weak self] in
                // Same clock as `CADisplayLink.targetTimestamp`, so the dwell sees one timeline.
                MainActor.assumeIsolated { self?.trackPointer(timestamp: CACurrentMediaTime()) }
            }
            timer.resume()
            pointerTimer = timer
        }
        if coordinator.settings.data.pillPosition == .cursor {
            startDisplayLinkIfNeeded()
        } else {
            stopDisplayLink()
        }
    }

    private func stopPointerTracking() {
        pointerTimer?.cancel()
        pointerTimer = nil
        stopDisplayLink()
        panel?.ignoresMouseEvents = true
        // Deliberately not reported: a hiding pill must not re-arm the auto-hide it is running.
        // The coordinator clears its hover pause itself whenever the state changes.
        pointerInside = false
        coordinator.clearPillPointer()
    }

    private func startDisplayLinkIfNeeded() {
        guard displayLink == nil, coordinator.settings.data.pillPosition == .cursor,
              let hostingView else { return }
        let target = PillDisplayLinkTarget { [weak self] link in
            self?.followFrame(link)
        }
        // Created from the hosting view so it follows whichever display the pill is on.
        let link = hostingView.displayLink(
            target: target, selector: #selector(PillDisplayLinkTarget.tick(_:))
        )
        link.add(to: .main, forMode: .common)
        displayLink = link
        displayLinkTarget = target
    }

    private func stopDisplayLink() {
        displayLink?.invalidate()
        displayLink = nil
        displayLinkTarget = nil
        dwell.reset()
        isCatchingUp = false
        followHeld = false
        lastFollowTimestamp = 0
    }

    /// The 60 Hz tick: click-through for every position and, in "Near Cursor", the gate that
    /// decides whether the display link should run. Following itself happens in `followFrame`.
    private func trackPointer(timestamp: CFTimeInterval) {
        guard panel?.isVisible == true else { return }
        let mouse = NSEvent.mouseLocation
        if let link = displayLink, let drawn = interactiveScreenRect() {
            if !shouldFollowCursor(pointerInsidePill: drawn.contains(mouse)) {
                holdFollow(link)
            } else if dwell.isSettled {
                // A settled pill rests with the link paused; only this cheap tick watches for
                // the pointer moving on.
                followHeld = false
                dwell.update(mouse: mouse, time: timestamp, pillRect: drawn)
                if !dwell.isSettled { resumeFollow(link, catchUp: true) }
            } else if link.isPaused {
                // Resuming after a held state glides back, never jumps.
                resumeFollow(link, catchUp: followHeld)
            }
        }
        updateMousePassthrough(mouse: mouse)
    }

    /// One display frame of "Near Cursor" following. Pauses its own link as soon as there is
    /// nothing to move, so a resting pill costs no per-frame work.
    private func followFrame(_ link: CADisplayLink) {
        guard panel?.isVisible == true, let drawn = interactiveScreenRect() else {
            link.isPaused = true
            return
        }
        let mouse = NSEvent.mouseLocation
        guard shouldFollowCursor(pointerInsidePill: drawn.contains(mouse)) else {
            holdFollow(link)
            return
        }
        followHeld = false
        let timestamp = link.targetTimestamp
        dwell.update(mouse: mouse, time: timestamp, pillRect: drawn)
        // A glide still in flight finishes first, so the pill comes to rest at its usual spot
        // above the pointer rather than wherever the glide happened to be.
        if dwell.isSettled, !isCatchingUp {
            link.isPaused = true
            return
        }
        followCursor(mouse: mouse, timestamp: timestamp)
    }

    /// A state with controls, or the pointer on the pill, holds it where it is.
    private func holdFollow(_ link: CADisplayLink) {
        link.isPaused = true
        isCatchingUp = false
        followHeld = true
        // The pointer touching the pill while it is settled is the user reaching for it: keep
        // the settle, so overshooting the pill's edge does not send it chasing the pointer. A
        // state that holds the pill for its own reasons starts the dwell over afterwards.
        if !dwell.isSettled || !shouldFollowCursor(pointerInsidePill: false) {
            dwell.reset()
        }
    }

    private func resumeFollow(_ link: CADisplayLink, catchUp: Bool) {
        followHeld = false
        if catchUp { beginCatchUp() }
        link.isPaused = false
    }

    private func beginCatchUp() {
        isCatchingUp = !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        lastFollowTimestamp = 0
        // Re-target on the next frame even if the pointer has not moved since the hold; with
        // Reduce Motion that frame is a direct jump.
        lastMouseLocation = Self.unknownMouseLocation
    }

    /// The policy says whether this state may follow at all; the dwell says whether the user
    /// has stopped to reach for it.
    private func isFollowingCursor(pointerInsidePill: Bool) -> Bool {
        shouldFollowCursor(pointerInsidePill: pointerInsidePill) && !dwell.isSettled
    }

    private func shouldFollowCursor(pointerInsidePill: Bool) -> Bool {
        PillCursorFollowPolicy.shouldFollow(
            state: coordinator.state,
            idleMenuExpanded: coordinator.pillExpanded,
            transcriptExpanded: coordinator.transcriptExpanded,
            writingVisible: coordinator.pillWritingVisible,
            pointerInsidePill: pointerInsidePill,
            conversationCardVisible: coordinator.conversationPillLayout != .none,
            offerVisible: coordinator.pillOffer != nil
        )
    }

    private func interactiveScreenRect() -> NSRect? {
        guard let panel, let hostingView else { return nil }
        let windowRect = hostingView.convert(hostingView.interactiveRect, to: nil)
        return panel.convertToScreen(windowRect)
    }

    /// WindowServer hit testing happens before AppKit asks the hosting view for its hit view. The
    /// panel therefore has to opt out as a whole whenever the pointer is in its transparent area.
    /// The same boundary crossing is the pill's hover signal: SwiftUI hover tracking inside a
    /// panel that is click-through most of the time is not dependable.
    private func updateMousePassthrough(mouse: NSPoint = NSEvent.mouseLocation,
                                        forceReport: Bool = false) {
        guard let panel, let interactiveScreenRect = interactiveScreenRect() else { return }
        let shouldIgnore = PillGeometry.shouldIgnoreMouseEvents(
            mouseLocation: mouse,
            interactiveScreenRect: interactiveScreenRect
        )
        if panel.ignoresMouseEvents != shouldIgnore {
            panel.ignoresMouseEvents = shouldIgnore
        }
        let inside = !shouldIgnore
        if inside != pointerInside || forceReport {
            pointerInside = inside
            coordinator.pillPointerDidChange(inside: inside)
        }
    }

    private func followCursor(mouse: NSPoint, timestamp: CFTimeInterval) {
        guard let panel, panel.isVisible else { return }

        // Deadband on the *mouse*, before any other work: a still pointer used to pay a screen
        // enumeration (`NSScreen.screens` allocates a fresh array) on every tick. The link
        // pauses once the dwell settles, but until then (and during a glide toward a pointer
        // that has already stopped) it still ticks every frame.
        let pointerMoved = abs(mouse.x - lastMouseLocation.x) >= 1
            || abs(mouse.y - lastMouseLocation.y) >= 1
        guard pointerMoved || isCatchingUp else { return }
        lastMouseLocation = mouse

        if isClampGliding { cancelClampGlide(panel) }
        let target = cursorOrigin(mouse: mouse)
        var origin = target
        if isCatchingUp {
            let dt = lastFollowTimestamp == 0 ? 1.0 / 60.0 : timestamp - lastFollowTimestamp
            let step = PillCursorCatchUp.step(from: panel.frame.origin, to: target, dt: dt)
            origin = step.point
            isCatchingUp = !step.locked
        }
        lastFollowTimestamp = timestamp
        // Sub-pixel jitter would re-layout the panel on every sample for no visible gain. Half a
        // point, not one: at 120 Hz the last steps of a glide are smaller than a point.
        guard abs(origin.x - lastCursorOrigin.x) >= 0.5 || abs(origin.y - lastCursorOrigin.y) >= 0.5
        else { return }
        lastCursorOrigin = origin
        panel.setFrameOrigin(origin)
    }

    private func cursorOrigin(mouse: NSPoint = NSEvent.mouseLocation) -> NSPoint {
        // Called once per display frame while following: the panel's own screen answers without
        // the array `NSScreen.screens` allocates on every call, which is only needed when the
        // pointer has crossed to another display.
        let screen: NSScreen
        if let current = panel?.screen, NSMouseInRect(mouse, current.frame, false) {
            screen = current
        } else {
            screen = targetScreen(mouse: mouse)
        }
        let frame = screen.visibleFrame
        let pw = panelSize.width
        // Keep the drawn pill on screen; let the transparent panel run past the edge.
        let size = visibleSize
        let halfWidth = size.width / 2
        let centerX = min(
            max(mouse.x, frame.minX + halfWidth + 6),
            frame.maxX - halfWidth - 6
        )
        let desiredCenterY = mouse.y + 24 + size.height / 2
        let centerY = min(
            max(desiredCenterY, frame.minY + size.height / 2 + 8),
            frame.maxY - size.height / 2 - 8
        )
        let x = centerX - pw / 2
        let y = centerY - size.height / 2 - PillGeometry.verticalInset
        return NSPoint(x: x, y: y)
    }

    /// Keep a frozen "Near Cursor" pill where the user found it, shifting it only as far as
    /// needed to keep its drawn content on screen after a size change.
    private func clampFrozenPanel(_ panel: NSPanel) {
        let local = PillGeometry.visibleRect(size: visibleSize, position: .cursor)
        let drawn = local.offsetBy(dx: panel.frame.minX, dy: panel.frame.minY)
        let screens = NSScreen.screens
        let screen = PillGeometry.screenIndex(for: drawn, frames: screens.map(\.frame)).map { screens[$0] }
            ?? targetScreen()
        let clamped = PillGeometry.clamp(drawn, into: screen.visibleFrame, margin: 6)
        guard clamped.origin != drawn.origin else { return }
        let origin = NSPoint(x: clamped.minX - local.minX, y: clamped.minY - local.minY)
        lastCursorOrigin = origin
        // The shell is morphing in SwiftUI at the same time; a window that jumps sideways in one
        // frame makes the content slide and then snap. Glide with the curve the window already uses.
        if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            panel.setFrameOrigin(origin)
            return
        }
        isClampGliding = true
        clampGlideGeneration &+= 1
        let generation = clampGlideGeneration
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.25
            context.timingFunction = Self.easeOut
            panel.animator().setFrame(NSRect(origin: origin, size: panel.frame.size), display: true)
        } completionHandler: { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.clampGlideGeneration == generation else { return }
                self.isClampGliding = false
            }
        }
    }

    /// A zero-length animation group replaces the in-flight frame animation, so the follow's
    /// direct frame updates are not overridden by it for the rest of its 0.25 s.
    private func cancelClampGlide(_ panel: NSPanel) {
        isClampGliding = false
        clampGlideGeneration &+= 1
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0
            panel.animator().setFrame(panel.frame, display: false)
        }
    }

    // MARK: - Positioning (presets only)

    private func positionPanel(_ panel: NSPanel, reusingCurrentScreen: Bool = false) {
        let screen = reusingCurrentScreen && coordinator.settings.data.pillPosition != .cursor
            ? (panel.screen ?? targetScreen())
            : targetScreen()
        let frame = screen.visibleFrame
        let pw = panelSize.width
        let ph = panelSize.height
        let size = visibleSize
        let contentRect = PillGeometry.visibleRect(
            size: size, position: coordinator.settings.data.pillPosition
        )

        let origin: NSPoint
        switch coordinator.settings.data.pillPosition {
        case .bottomCenter:
            origin = NSPoint(
                x: frame.midX - pw / 2,
                y: frame.minY + Metrics.pillBottomInset - contentRect.minY
            )
        case .bottomLeading:
            origin = NSPoint(
                x: frame.minX + 24 - contentRect.minX,
                y: frame.minY + Metrics.pillBottomInset - contentRect.minY
            )
        case .bottomTrailing:
            origin = NSPoint(
                x: frame.maxX - 24 - contentRect.maxX,
                y: frame.minY + Metrics.pillBottomInset - contentRect.minY
            )
        case .topCenter:
            // Hug just under the notch / menu bar.
            origin = NSPoint(
                x: frame.midX - pw / 2,
                y: frame.maxY - ph
            )
        case .cursor:
            origin = cursorOrigin()
            lastCursorOrigin = origin
        }
        panel.setFrameOrigin(origin)
    }

    /// The screen the user is on (contains the cursor); falls back to main.
    private func targetScreen(mouse: NSPoint = NSEvent.mouseLocation) -> NSScreen {
        if let s = NSScreen.screens.first(where: { NSMouseInRect(mouse, $0.frame, false) }) {
            return s
        }
        return NSScreen.main ?? NSScreen.screens.first ?? NSScreen()
    }
}

/// CADisplayLink needs an Objective-C target; the controller itself is not an NSObject. The link
/// is added to the main run loop, so the callback always arrives on the main thread; the class is
/// main-actor isolated, and Swift checks that isolation when the Objective-C runtime calls `tick`.
@MainActor
private final class PillDisplayLinkTarget: NSObject {
    private let onTick: (CADisplayLink) -> Void

    init(onTick: @escaping (CADisplayLink) -> Void) {
        self.onTick = onTick
    }

    @objc func tick(_ link: CADisplayLink) {
        onTick(link)
    }
}
