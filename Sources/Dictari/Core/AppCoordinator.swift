// AppCoordinator.swift
// Dictari — the brain. Owns every component and orchestrates the dictation
// lifecycle: hotkey → pill → capture → transcribe → inject → history/stats.
// This is the integration hub; leaf components implement the exact APIs called here.

import Accelerate
import AppKit
import Observation
import os
import SwiftUI
import ScreenCaptureKit

@MainActor
@Observable
final class AppCoordinator {

    // MARK: Observable UI state
    private(set) var state: DictationState = .idle
    /// Rolling normalized waveform levels (0...1). Deliberately not an observed property —
    /// see LevelBuffer for why fifty invalidations a second were pure waste.
    @ObservationIgnored let levels = LevelBuffer()
    private(set) var modelState: ModelState = .idle
    /// Live permission snapshot. Drives the warning banner and the menu-bar icon, so a
    /// missing permission is visible instead of the app silently doing nothing.
    private(set) var permissions = PermissionStatus.current()
    /// True once the global hotkey is actually armed.
    private(set) var hotkeyArmed = false
    /// The reason `HotkeyManager` last reported for being unavailable.
    private(set) var hotkeyUnavailability: HotkeyUnavailability? = .other
    /// What the status should say about the shortcut: nothing while it is armed, otherwise the
    /// manager's reason, so Secure Event Input names the app to close instead of a generic label.
    var hotkeyAttention: HotkeyUnavailability? {
        hotkeyArmed ? nil : hotkeyUnavailability ?? .other
    }
    /// Registration failures are actionable configuration errors, not permission failures.
    private(set) var hotkeyIssue: String?
    /// Loudness of the most recent dictation, shown in Settings so the proximity filter can
    /// be tuned against a real measurement rather than guessed.
    private(set) var lastSpeechLevel: Float = 0
    /// Bearer token AI-agent clients must send. Nil until access is first enabled: the token file
    /// is only created once the user actually opts in.
    private(set) var localMCPToken: String?
    /// True while the loopback MCP listener really is up, as reported by the listener itself.
    private(set) var localMCPListening = false
    /// The listener is wanted but its port could not be opened, usually because another program
    /// has it. Settings shows it so an agent that cannot connect has an explanation.
    private(set) var localMCPPortUnavailable = false

    // MARK: Stores
    let mediaLibrary = MediaLibrary()
    let textRefinement = TextRefinement(refiner: AppleTextRefiner())
    let pillRefinement = TextRefinement(refiner: AppCoordinator.makePillRefiner())
    private(set) var isRevising = false
    private(set) var pillWritingVisible = false
    private(set) var pillWritingExpanded = false
    private(set) var pillWritingAction: WritingAction = .correct
    private(set) var pillWritingStatus = ""

    private static func makePillRefiner() -> any TextRefiner {
        #if DEBUG
        if ProcessInfo.processInfo.environment["DICTARI_WRITING_UI_PREVIEW"] != nil { return WritingPreviewRefiner() }
        #endif
        return AppleTextRefiner()
    }

    #if DEBUG
    /// Snapshot harness: puts one outcome in front of `PillView` without its lifecycle, so no
    /// shortcut is registered, no timer runs and the pill's own window is never created.
    func presentPillSnapshot(_ snapshot: DictationState, style: PillStyle, offer: PillOffer?, noSound: Bool,
                             transcript: String) {
        settings.data.pillStyle = style
        pillVisible = true
        modelState = .ready
        lastTranscript = transcript
        levels.reset()
        for index in 0..<LevelBuffer.capacity { levels.append(0.35 + 0.35 * sin(Float(index) * 0.9)) }
        let request = DeliveryRequest(RecordingTranscriptionContext(
            engine: transcriber, preferences: settings.data.dictationPreferences(for: nil), modelID: "",
            modelWasReadyAtStart: true, autoPasteIntoFocus: true, transcriptionMode: .batch))
        discardedRecording = offer == .undoDiscard
            ? DiscardedRecording(samples: [], duration: 0, speechLevel: 0, request: request) : nil
        failedDictation = offer == .retryTranscription
            ? (DictationRecovery(id: UUID(), createdAt: Date(), durationSeconds: 0, language: "auto", modelID: "",
                                 appName: nil, appBundleID: nil, state: .transcriptionFailed,
                                 failureDescription: "", transcript: nil), request) : nil
        inputIsSilent = noSound
        state = snapshot
    }

    /// Explicit UI harness: no capture, input injection, clipboard write or generation.
    func previewWritingPill() {
        if ProcessInfo.processInfo.environment["DICTARI_WRITING_UI_PREVIEW"] == "listening" {
            setState(.listening)
            pill.show()
            return
        }
        if ProcessInfo.processInfo.environment["DICTARI_WRITING_UI_PREVIEW"] == "processing" {
            isRevising = true
            setState(.transcribing)
            pillWritingVisible = false
            pillWritingExpanded = false
            pill.show()
            return
        }
        lastTranscript = "Ciao, possiamo spostare la riunione a domani alle 10?"
        setState(.success(.inserted))
        pillWritingStatus = Self.writingStatusInserted
        pillWritingAction = .correct
        pillWritingVisible = true
        pillWritingExpanded = false
        pill.show()
        if ProcessInfo.processInfo.environment["DICTARI_WRITING_UI_PREVIEW"] == "motion" {
            // Bounded presentation replay, with the preview refiner: no audio or input events.
            Task { @MainActor [weak self] in
                guard let self else { return }
                try? await Task.sleep(for: .seconds(1))
                self.beginPillRevision(.correct)
                try? await Task.sleep(for: .seconds(1.5))
                self.dismissPillWriting()
                try? await Task.sleep(for: .seconds(1))
                self.togglePillMenu()
                try? await Task.sleep(for: .seconds(1))
                self.collapsePillMenu()
                try? await Task.sleep(for: .seconds(1))
                self.setState(.success(.inserted))
                self.pillWritingVisible = true
                self.pillWritingExpanded = false
                self.pill.show()
            }
        }
    }
    #endif

    private static var writingStatusInserted: String {
        String(localized: "Inserted · Apple Intelligence",
               comment: "Pill writing card status; keep the brand name Apple Intelligence")
    }

    func openPillWriting() {
        guard state == .success(.copiedToClipboard), !lastTranscript.isEmpty else { return }
        pillRefinement.clear()
        pillRefinement.refreshAvailability()
        pillWritingStatus = String(localized: "Copied · Apple Intelligence", comment: "Pill writing card status; keep the brand name Apple Intelligence")
        pillWritingVisible = true
        pillWritingExpanded = true
        hideTask?.cancel()
    }

    func beginPillRevision(_ action: WritingAction) {
        guard pillWritingVisible, !state.isActive, !pillRefinement.isBusy, !textRefinement.isBusy else { return }
        pillWritingExpanded = true
        pillWritingAction = action
        hideTask?.cancel()
        pillRefinement.start(lastTranscript, action: action)
    }

    func copyPillRevision() {
        guard pillWritingVisible, let result = pillRefinement.result, !pillRefinement.isBusy else { return }
        guard writeClipboard(result) else {
            pillWritingStatus = String(localized: "Copy failed", comment: "Pill writing card status")
            return
        }
    }

    func dismissPillWriting() {
        // Retain the visible preview until the shell has contracted or finished leaving.
        // Clearing it here replaced the card with a success badge for one frame on Close.
        pillRefinement.cancel()
        scheduleHide(after: 0)
    }

    private func offerPillWriting(_ rule: AppWritingRule?, recordedApp: String?, kind: DictationState.SuccessKind) {
        guard let rule, rule.mode == .ask,
              rule.shouldOffer(after: kind, recordedApp: recordedApp,
                               currentApp: NSWorkspace.shared.frontmostApplication?.bundleIdentifier) else { return }
        pillRefinement.clear()
        pillRefinement.refreshAvailability()
        pillWritingAction = rule.writingAction
        pillWritingStatus = kind == .inserted
            ? Self.writingStatusInserted
            : String(localized: "Paste requested · Apple Intelligence",
                     comment: "Pill writing card status; keep the brand name Apple Intelligence")
        pillWritingVisible = true
        pillWritingExpanded = false
        scheduleHide(after: 15)
    }

    func improveText(_ text: String, action: WritingAction) {
        guard !state.isActive, !mediaLibrary.isBusy, !pillRefinement.isBusy else { return }
        textRefinement.start(text, action: action)
    }
    let settings: SettingsStore
    let history: HistoryStore
    /// Apple crash, hang and performance payloads. The archive is local-only and bounded; the
    /// only export path is an explicit Save action in Settings.
    let diagnostics: LocalDiagnosticsStore
    /// Durable captures retained while transcription/delivery needs attention. Confirmed normal
    /// delivery removes PCM; file I/O stays off-main and this array contains metadata only.
    private(set) var recoveries: [DictationRecovery] = []
    private(set) var recoveryLoadWarning: String?
    private(set) var retryingRecoveryID: UUID?
    /// Invalidates asynchronous filesystem snapshots when a newer refresh wins. Keep this
    /// separate from the UI revision: starting a read does not change visible content, while
    /// finishing one must invalidate History even when the request began before the view opened.
    private var recoveryLoadGeneration: UInt = 0
    /// Advances only when the in-memory recovery snapshot changes.
    private var recoveriesRevision: UInt = 0
    /// Lets the virtualized History table reload when recovery metadata changes without comparing
    /// or retaining a second copy of every row.
    var recoveryContentRevision: UInt { recoveriesRevision }
    /// Names, jargon and product names the model reliably gets wrong. Applied to every
    /// transcript before it is shown, inserted or recorded.
    let vocabulary: VocabularyStore
    /// Sparkle. Owned here so a settings row can reach it like any other component.
    let updater: UpdaterController

    // MARK: Components
    private let audio = AudioCaptureEngine()
    private let cues = SoundCues()
    private let injector = TextInjector()
    /// Posts live-typing edits. Mechanical; every decision is in the Live typing section below.
    private let liveTyper = LiveTyper()
    private let hotkey = HotkeyManager()
    @ObservationIgnored private let metricKitMonitor: MetricKitMonitor
    private var transcriber: any TranscriptionEngine
    @ObservationIgnored private lazy var pill = PillController(coordinator: self)
    @ObservationIgnored private lazy var menuBar = MenuBarController(coordinator: self)
    @ObservationIgnored private lazy var historyRetentionTimer = HistoryRetentionTimer { [weak self] in
        self?.applyHistoryRetention()
    }
    /// Kept for the app's lifetime, like the coordinator.
    @ObservationIgnored private var permissionObserver: (any NSObjectProtocol)?

    /// Set by the AppDelegate to present the settings window.
    var presentSettings: (() -> Void)?
    /// Set by the AppDelegate to apply the Appearance preference to `NSApp` live.
    var applyAppearance: (() -> Void)?

    /// Last successful transcript — shown in the pill when `showTranscriptPreview` is on.
    private(set) var lastTranscript = ""

    /// "Near Cursor": the text just inserted is shown in the pill's transcript card.
    var insertedTranscriptVisible: Bool {
        InsertedTranscriptPolicy.shows(
            state: state,
            position: settings.data.pillPosition,
            enabled: settings.data.showsTextNearCursor,
            transcript: lastTranscript,
            writingVisible: pillWritingVisible
        )
    }

    /// The transcript card is on screen: the clipboard fallback, or the inserted-text receipt.
    /// Copy, Expand, Close and hover-to-hold apply to both.
    var transcriptCardVisible: Bool {
        state == .success(.copiedToClipboard) || insertedTranscriptVisible
    }

    /// Undo or Try again, when the outcome on the pill can still be turned around.
    var pillOffer: PillOffer? {
        PillOffer.resolve(
            state: state,
            hasDiscardedRecording: discardedRecording != nil,
            hasRetryableFailure: failedDictation != nil,
            engineIsFree: engineIsFreeForRetry
        )
    }

    /// The microphone has delivered nothing since this recording started.
    private var inputIsSilent = false

    /// "No sound yet" stands where the waveform would be.
    var showsNoSoundYet: Bool {
        NoSoundYetPolicy.shows(state: state, conversationActive: conversationActive, inputIsSilent: inputIsSilent)
    }

    private var engineIsFreeForRetry: Bool {
        currentEngineIsReady && !mediaLibrary.isBusy && retryingRecoveryID == nil
    }

    private func pointerHoldSeconds() -> Double {
        if let pillOffer { return pillOffer.holdSeconds }
        if case .error = state { return FeedbackTiming.errorHoldSeconds }
        if insertedTranscriptVisible, !transcriptExpanded { return InsertedTranscriptPolicy.holdSeconds }
        return TranscriptPillPolicy.holdSeconds(transcriptExpanded: transcriptExpanded)
    }
    /// Unsure words of `lastTranscript` for the copied pill. Keyed by the text they index, so a
    /// stale value is ignored rather than painted onto a different transcript.
    private(set) var lastTranscriptUncertainty: UncertainTranscript?
    /// True when the idle pill is expanded into its Dynamic-Island menu (Play / Quit).
    private(set) var pillExpanded = false
    /// Independent expansion state for a long clipboard-fallback transcript. Keeping this
    /// separate prevents a result interaction from participating in the idle menu lifecycle.
    private(set) var transcriptExpanded = false
    /// Drives the pill's own enter/exit animation. The window fade alone left the content
    /// cutting out abruptly underneath it — the black bar of an error state, or the transcript
    /// box, simply vanished. PillController flips this and orders the window out only once the
    /// content has finished animating away.
    private(set) var pillVisible = false
    /// The pointer is over the drawn pill. From the controller's boundary check, because SwiftUI
    /// hover is unreliable in a panel that is click-through most of the time.
    private(set) var pillPointerInside = false
    /// Per-model preparation state for Settings and onboarding. Candidate work is separate
    /// from `modelState`, so a failed switch never makes the working active model unavailable.
    private(set) var modelDownloadState: ModelDownloadState = .idle
    /// True from the start of a conversation until its last segment has been delivered.
    private(set) var conversationActive = false
    /// A conversation's words that could not be pasted, in speaking order. It fills the
    /// listening pill's transcript card and is exactly what that card's Copy button copies.
    private(set) var conversationCopiedTranscript = ""
    /// The pasteboard's change count when it refused the last copy; nil when the copy worked.
    private var conversationCopyRefusedAt: Int?
    /// How the listening pill is drawn during a conversation (see `ConversationPolicy`).
    var conversationPillLayout: ConversationPillLayout {
        ConversationPolicy.pillLayout(state: state, conversationActive: conversationActive,
                                      copiedTranscript: conversationCopiedTranscript)
    }

    // MARK: Session bookkeeping
    private var sessionApp: (name: String?, bundleID: String?, processIdentifier: pid_t?) = (nil, nil, nil)
    /// The transcription configuration belongs to the audio already being captured. Settings
    /// changes build the next engine, but must not turn a valid recording into "model loading".
    private struct RecordingTranscriptionContext {
        let engine: any TranscriptionEngine
        var applicationBundleID: String? = nil
        var writingRule: AppWritingRule? = nil
        var revisionAction: WritingAction? = nil
        /// See `DeliveryRequest`.
        var fieldHoldsLiveText = false
        var preferences: DictationPreferences
        var language: String { preferences.language }
        let modelID: String
        let modelWasReadyAtStart: Bool
        let autoPasteIntoFocus: Bool
        /// Chosen before capture starts and immutable for the lifetime of this recording.
        let transcriptionMode: RecordingTranscriptionMode
    }
    private var recordingContext: RecordingTranscriptionContext?
    /// What was asked for when a recording was made, so its second chance ends like the first one
    /// would have. Without the engine on purpose: a recording kept for Undo must not keep a model
    /// that is being replaced in memory.
    private struct DeliveryRequest {
        let preferences: DictationPreferences
        let applicationBundleID: String?
        let writingRule: AppWritingRule?
        let revisionAction: WritingAction?
        /// Live Typing could not take its words back at Escape. The whole transcript pasted after
        /// them would repeat them, so it is copied instead.
        var fieldHoldsLiveText: Bool

        init(_ context: RecordingTranscriptionContext) {
            preferences = context.preferences
            applicationBundleID = context.applicationBundleID
            writingRule = context.writingRule
            revisionAction = context.revisionAction
            fieldHoldsLiveText = context.fieldHoldsLiveText
        }
    }
    /// A cancelled recording while Undo is on the pill. In memory only, and gone with the pill.
    private struct DiscardedRecording {
        let samples: [Float]
        let duration: Double
        let speechLevel: Float
        let request: DeliveryRequest
    }
    private var discardedRecording: DiscardedRecording?
    /// The failure on the pill, when its recording was saved and could still become text.
    private var failedDictation: (recovery: DictationRecovery, request: DeliveryRequest)?
    /// Whether `failedDictation` had its button at the last look. See `refreshRetryOffer`.
    @ObservationIgnored private var retryWasOffered = false
    /// True until the pointer has been seen away from an Undo or Try again pill.
    @ObservationIgnored private var pointerPredatesOffer = false
    private var sessionStart = ContinuousClock.now
    /// When silence last ended an ordinary recording by itself. See `ToggleHotkeyAction`.
    @ObservationIgnored private var silenceStopAt: ContinuousClock.Instant?
    /// One Conversation mode session: capture stays open across pauses; each pause hands its
    /// segment to `chain`, which delivers segments strictly in speaking order.
    private struct ConversationSession {
        let id = UUID()
        let chain = OrderedSegmentChain()
        var nextSegmentIndex = 0
        /// Start of the segment being captured now (the previous cut, or the session start).
        var segmentStart: ContinuousClock.Instant
        var outcome = ConversationOutcome()
        /// Set once a timeout/readiness failure retired the engine: later segments fail fast.
        var engineRetired = false
    }
    @ObservationIgnored private var conversation: ConversationSession?
    private var hideTask: Task<Void, Never>?
    /// True while the pointer rests on a pill with controls and has cancelled its auto-hide.
    @ObservationIgnored private var copiedPillHoverPaused = false
    /// Invalidates a delayed terminal-state hide whenever a newer lifecycle state wins. Task
    /// cancellation is still used to avoid work; this generation check is the correctness guard.
    private var scheduledTransitionGate = ScheduledTransitionGate()
    private var transcriptionTask: Task<Void, Never>?
    @ObservationIgnored private var activeStageTiming: DictationStageTiming?
    private struct ActiveInference {
        let engine: any TranscriptionEngine
        let generation: UInt
    }
    private struct ActiveStreamingSession {
        let previewGeneration: UInt
        let stream: any TranscriptionStream
    }
    /// A deadline can return before a backend stops. Never hand that engine another utterance:
    /// its orphaned inference may still own mutable decoder state.
    private var activeInference: ActiveInference?
    private var nextInferenceGeneration: UInt = 0
    private var finalizedInferenceGeneration: UInt = 0
    /// At most one native inference may outlive its deadline. Until it actually returns, no new
    /// engine work starts; this bounds retained model + PCM memory instead of accumulating orphans.
    private var quarantinedInferenceGeneration: UInt?
    /// Rebuilding an engine after quarantine is separate from a user-requested model preparation,
    /// but the two must never warm concurrently. Its completion is a model-lifecycle edge.
    /// Observed, unlike the other tasks: Try again waits for the last step of a rebuild.
    private var quarantineRebuildTask: Task<Void, Never>?
    private var quarantineReplacementGate = QuarantineModelReplacementGate()
    private var finishedInferenceOperations: Set<UInt> = []
    /// Created as soon as a valid capture ends. It remains separate from inference so Escape can
    /// discard a capture while its atomic safety copy is committing off-main.
    private var pendingRecoveryTask: Task<UUID?, Never>?
    /// Generation-owned Return reservation for the current stop-to-delivery window. Keeping the
    /// token here lets Escape close it, while stale asynchronous cleanup cannot affect a new one.
    private var deferredSubmitToken: DeferredSubmitToken?
    /// Identifies the session whose deferred AX receipt may still promote the brief UI from
    /// "posted" to "confirmed". Starting another recording clears it, so a late receipt cannot
    /// repaint a newer session.
    private var activeDeliveryRecoveryID: UUID?
    /// Owns one inference lease from recording start through finalization/cancellation.
    private var backgroundSession: BackgroundTranscriptionSession?
    /// Mutually exclusive with `backgroundSession`; its partials may drive pill preview and the
    /// reversible focused-field session, but never have final-delivery authority.
    private var streamingSession: ActiveStreamingSession?
    private var livePartialTask: Task<Void, Never>?
    private var liveTranscriptionFence = LiveTranscriptionFence()
    /// One recording's live-typing state: what has been typed, and whether it was stopped.
    private struct LiveTypingSession {
        /// The streaming preview generation it belongs to; stale partials cannot write.
        let generation: UInt
        /// The app that was frontmost at start. Any other app in front aborts the session.
        let processIdentifier: pid_t
        /// User key/click counters at start. Any change aborts the session.
        let inputBaseline: UserInputMonitor.Snapshot
        let capitalize: Bool
        /// nil until the one-shot focus probe answers; writes are held until then.
        var focus: LiveTypingFocus?
        var planner = LiveTypingPlanner()
        var abortReason: LiveTypingAbortReason?
    }
    private enum LiveTypingDelivery {
        /// The final transcript is in the field; the normal paste must not run.
        case typed
        /// Live text is in the field but could not be finished safely; show the copy pill.
        case interrupted
    }
    @ObservationIgnored private var liveTyping: LiveTypingSession?
    @ObservationIgnored private var liveTypingProbeTask: Task<Void, Never>?
    private static let liveTypingLog = Logger(subsystem: "com.dictari.app", category: "live-typing")
    private var idleHideTask: Task<Void, Never>?
    private var collapseTask: Task<Void, Never>?
    /// The coordinator owns the task so the explicit Cancel control reaches the actual warm-up.
    /// Engines propagate that cancellation into their dependency download task.
    @ObservationIgnored private var modelPreparationTask: Task<Void, Never>?
    private var modelPreparationLease = ModelPreparationLease()
    @ObservationIgnored private var modelPreparationID: UUID?
    @ObservationIgnored private var modelPreparationCancellationRequested = false
    /// The running preparation loads files already on disk and will replace the engine: seconds,
    /// so a recording that just ended waits for it instead of failing. A download is not waited for.
    @ObservationIgnored private var modelPreparationIsQuickLoad = false
    /// Last model selected while recording, media inference, or another preparation owns the
    /// engine. The persisted active ID changes only after this candidate has warmed successfully.
    private var pendingModel: ModelDescriptor?
    private var modelActivationLifecycle = PreparedModelActivationLifecycle()
    /// A fully warmed activation candidate can finish while a recording still owns the current,
    /// ready engine. Retain it in memory and commit it at the next idle boundary, so a dictation
    /// ends on the engine it began with. A recording without a ready engine gets it at once.
    private struct PreparedModelActivation {
        let descriptor: ModelDescriptor
        let engine: any TranscriptionEngine
    }
    private var preparedModelActivation: PreparedModelActivation?
    /// Prevents availability callbacks or a settings push from re-registering the global
    /// shortcuts after AppKit has begun its asynchronous save-before-quit phase.
    private var isTerminating = false

    /// Debug builds never install updates from the public feed (see `init`).
    private static var isDebugBuild: Bool {
        #if DEBUG
        true
        #else
        false
        #endif
    }

    init() {
        let s = SettingsStore()
        self.settings = s
        self.history = HistoryStore(retentionMinutes: s.data.effectiveRetention.minutes)
        let diagnostics = LocalDiagnosticsStore()
        self.diagnostics = diagnostics
        self.metricKitMonitor = MetricKitMonitor(store: diagnostics)
        self.vocabulary = VocabularyStore()
        // AppCoordinator is constructed before AppDelegate reaches its XCTest/self-test gates.
        // Keep Sparkle inert in those modes so a configured feed cannot add launch or network
        // side effects to the deliberately isolated harnesses. It is also disabled in Debug:
        // otherwise Sparkle could replace a local development build with the public Release
        // artifact from the feed.
        self.updater = UpdaterController(
            enabled: !AppDelegate.isRunningTests
                && !SelfTest.isRequested
                && !Self.isDebugBuild
        )
        self.transcriber = Self.makeEngine(for: s.activeModel)
        configureComponents()
        wireHotkey()
        mediaLibrary.onFinished = { [weak self] in self?.modelLifecycleDidChange() }
    }

    // MARK: - Lifecycle

    /// Called once at launch: install UI surfaces, register the hotkey, warm the model.
    func startServices() async {
        metricKitMonitor.start()
        // Materialize both pill panels before the hotkey can fire. `pill` stays lazy because its
        // controller needs this fully initialized coordinator, but the first dictation must not
        // pay for NSPanel/NSHostingView construction before its first visible frame.
        _ = pill
        menuBar.install()
        refreshRecoveries()
        // Text injection needs Accessibility (the global shortcut does not) — prompt up front
        // so dictated text is inserted instead of silently landing on the clipboard.
        // Only once onboarding is behind us. On a first run, onboarding explains what
        // Accessibility is for before asking — a system dialog that appears with no
        // explanation is the one most people deny.
        if OnboardingController.hasCompleted,
           !TextInjector.hasAccessibilityPermission() {
            TextInjector.requestAccessibilityPermission()
        }
        ensureHotkey()
        if PillPresentationPolicy.shouldShow(
            alwaysShowPill: settings.data.alwaysShowPill,
            dictationIsActive: state.isActive
        ) {
            pill.show()
            armIdleHide()
        } else {
            pill.hide(force: true)
        }
        // Pay the audio graph's setup cost now, while nobody is waiting for it.
        audio.prearm()
        historyRetentionTimer.start(retentionMinutes: settings.data.effectiveRetention.minutes)
        watchPermissions()
        await warmModel()
        recordOperationalDiagnostic(.servicesStarted)
        // Last: the spell checker loads its dictionaries on first use.
        let lexicon = SpellingLexicon()
        vocabulary.protectOrdinaryWords { lexicon.isKnownWord($0) }
    }

    /// Register the global shortcuts. They need no permission; this fails only when another
    /// app already holds the dictation combination, and choosing a different one in Settings
    /// registers it (`HotkeyManager.setDictationShortcut`).
    private func ensureHotkey() {
        guard !isTerminating else { return }
        do {
            try hotkey.start()
            hotkeyArmed = hotkey.isAvailable
            hotkeyUnavailability = hotkey.unavailability
            hotkeyIssue = nil
        } catch {
            hotkeyArmed = false
            hotkeyUnavailability = hotkey.unavailability
            hotkeyIssue = error.localizedDescription
        }
    }

    /// Re-read the system permission state. Called during onboarding, when the Home page comes
    /// forward, after the microphone prompt, when the menu opens, and whenever another app comes to
    /// the front — granting a permission happens in another app, so nothing else would tell us.
    func refreshPermissions() {
        let now = PermissionStatus.current()
        guard now != permissions else { return }
        let microphoneWasJustAllowed = now.microphone && !permissions.microphone
        permissions = now
        // The launch could not prepare the audio graph without the microphone.
        if microphoneWasJustAllowed { audio.prearm() }
    }

    /// Coming back from System Settings brings some app to the front, so no timer is needed for
    /// the menu bar icon to follow a permission granted or taken away there.
    private func watchPermissions() {
        guard permissionObserver == nil else { return }
        permissionObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                // Never between a key press and the capture, or a stop and the paste.
                guard let self, !self.state.isActive else { return }
                self.refreshPermissions()
            }
        }
    }

    private func warmModel(_ engine: (any TranscriptionEngine)? = nil) async {
        guard let engine else {
            await prepareModel(settings.activeModel, activateOnSuccess: true)
            return
        }
        let engineID = Self.engineID(engine)
        guard Self.engineID(transcriber) == engineID else { return }
        modelState = .loading(nil)
        do {
            try await engine.warmUp { [weak self] p in
                Task { @MainActor in
                    guard let self, Self.engineID(self.transcriber) == engineID else { return }
                    self.modelState = .loading(p)
                }
            }
            guard Self.engineID(transcriber) == engineID else { return }
            modelState = .ready
        } catch {
            guard Self.engineID(transcriber) == engineID else { return }
            modelState = .failed(error.localizedDescription)
        }
    }

    // MARK: - Configuration

    private func configureComponents() {
        let d = settings.data
        injector.method = d.injectionMethod
        injector.restoreClipboard = d.restoreClipboard
        injector.autoCapitalize = d.autoCapitalize
        injector.trailingSpace = d.trailingSpace
        cues.enabled = d.soundCues
        SpokenLanguages.current.withLock { $0 = d.effectiveSpokenLanguages }
        hotkey.mode = d.interactionMode
        var shortcutIssues: [String] = []
        // If the conversation shortcut is about to change, disarm it first so a dictation or
        // cancel change onto its old combination is not rejected as a duplicate of a shortcut
        // that is being replaced. Unchanged, it stays armed (no Carbon re-registration churn).
        if ConversationPolicy.effectiveShortcut(d.conversationShortcut, dictation: d.dictationShortcut,
                                                cancel: d.cancelShortcut) != hotkey.conversationShortcut {
            try? hotkey.setConversationShortcut(nil)
        }
        // The same for Paste Last Dictation, which gives way to every other action.
        if PasteLastPolicy.effectiveShortcut(d.pasteLastShortcut, dictation: d.dictationShortcut,
                                             cancel: d.cancelShortcut,
                                             conversation: d.conversationShortcut) != hotkey.pasteLastShortcut {
            try? hotkey.setPasteLastShortcut(nil)
        }
        do {
            try hotkey.setDictationShortcut(d.dictationShortcut)
        } catch {
            shortcutIssues.append(error.localizedDescription)
            settings.data.dictationShortcut = hotkey.dictationShortcut
        }
        do {
            try hotkey.setCancelShortcut(d.cancelShortcut)
        } catch {
            shortcutIssues.append(error.localizedDescription)
            settings.data.cancelShortcut = hotkey.cancelShortcut
        }
        do {
            // A colliding stored value leaves the mode unarmed rather than stealing a key
            // another action owns; Settings shows why.
            try hotkey.setConversationShortcut(ConversationPolicy.effectiveShortcut(
                d.conversationShortcut, dictation: hotkey.dictationShortcut,
                cancel: hotkey.cancelShortcut))
        } catch {
            shortcutIssues.append(error.localizedDescription)
        }
        do {
            try hotkey.setPasteLastShortcut(PasteLastPolicy.effectiveShortcut(
                d.pasteLastShortcut, dictation: hotkey.dictationShortcut,
                cancel: hotkey.cancelShortcut, conversation: hotkey.conversationShortcut))
        } catch {
            shortcutIssues.append(error.localizedDescription)
        }
        if !shortcutIssues.isEmpty {
            hotkeyIssue = shortcutIssues.joined(separator: " ")
        } else if hotkeyArmed {
            hotkeyIssue = nil
        }
        hotkey.setDeferredSubmitOnStopEnabled(
            d.autoPasteIntoFocus && state == .listening && conversation == nil)
        audio.configure(vadEnabled: d.vadEnabled, silenceSeconds: d.vadSilenceSeconds,
                        sensitivity: d.vadSensitivity, inputDeviceUID: d.inputDeviceUID)
        syncLocalMCPServer()
    }

    // MARK: - Local MCP

    @ObservationIgnored private let localMCPServer = LocalMCPServer()
    /// False until AppDelegate has passed its XCTest/self-test gates. `configureComponents` already
    /// runs from `init`, which is too early to open a socket in those harnesses.
    @ObservationIgnored private var localMCPPermitted = false
    @ObservationIgnored private var localMCPFailures = 0
    @ObservationIgnored private var localMCPRetryTask: Task<Void, Never>?

    /// Called by AppDelegate once normal startup is certain.
    func permitLocalMCPServer() {
        localMCPPermitted = true
        localMCPServer.onStateChange = { [weak self] isListening in
            // The main queue, not a Task: "open" and "lost" must arrive in the order they happened.
            DispatchQueue.main.async {
                MainActor.assumeIsolated { self?.localMCPStateDidChange(isListening: isListening) }
            }
        }
        syncLocalMCPServer()
    }

    private var localMCPWanted: Bool {
        localMCPPermitted && !isTerminating && LocalMCPServer.shouldListen(settings.data)
    }

    private func localMCPStateDidChange(isListening: Bool) {
        // Late news from a listener that has been switched off meanwhile.
        guard localMCPWanted else { return }
        localMCPListening = isListening
        localMCPPortUnavailable = !isListening
        localMCPRetryTask?.cancel()
        guard !isListening else {
            localMCPFailures = 0
            return
        }
        localMCPFailures += 1
        let delay = LocalMCPServer.retryDelay(afterFailures: localMCPFailures)
        localMCPRetryTask = Task { [weak self] in
            guard (try? await Task.sleep(for: .seconds(delay), tolerance: .seconds(delay / 4))) != nil else { return }
            self?.syncLocalMCPServer()
        }
    }

    /// The listener follows the AI-agent switches: up only while they grant some access, and
    /// never while quitting. Idempotent, so every settings push may call it.
    private func syncLocalMCPServer() {
        localMCPServer.setGrantedScopes(LocalMCPService.scopes(for: settings.data))
        guard localMCPWanted else {
            // Whatever the last report said: a listener may still be opening.
            localMCPServer.stop()
            localMCPRetryTask?.cancel()
            localMCPFailures = 0
            localMCPListening = false
            localMCPPortUnavailable = false
            return
        }
        if localMCPToken == nil {
            do {
                localMCPToken = try LocalMCPToken.loadOrCreate()
            } catch {
                // Without a token the listener could only reject everything; stay closed.
                Logger(subsystem: "com.dictari.app", category: "mcp")
                    .error("could not create MCP token: \(error.localizedDescription, privacy: .public)")
                localMCPListening = false
                return
            }
        }
        guard let token = localMCPToken else { return }
        // Does nothing while a listener is already up or opening.
        localMCPServer.start(token: token)
    }

    /// Re-push settings into components (call after the user edits preferences).
    func applySettings() {
        configureComponents()
        applyAppearance?()
        pill.refresh()   // live-apply pill position / visibility / style
    }

    /// The microphone choice changed. Prepare its audio graph now, so the next dictation does not
    /// pay for it at the key press.
    func microphoneChoiceDidChange() {
        applySettings()
        if !state.isActive { rearmAudio() }
    }

    /// Reload the persisted active model without discarding the current engine until the
    /// replacement is ready. This is also the first-run download path.
    func reloadModel() async {
        guard !mediaLibrary.isBusy, !state.isActive, quarantinedInferenceGeneration == nil,
              quarantineRebuildTask == nil, !modelPreparationLease.isActive else { return }
        await prepareModel(settings.activeModel, activateOnSuccess: true)
    }

    /// Build the backend a descriptor asks for. Parakeet and Cohere run through FluidAudio,
    /// Whisper through WhisperKit, and the user's own server through a loopback request.
    static func makeEngine(for desc: ModelDescriptor) -> any TranscriptionEngine {
        switch desc.backend {
        case .parakeet:
            return ParakeetEngine(displayName: desc.displayName, variant: desc.parakeetVariant ?? .v3)
        case .cohere: return CohereEngine(displayName: desc.displayName)
        case .localServer: return LocalServerEngine(configuration: desc.server)
        case .whisperKit: return WhisperKitEngine(modelName: desc.whisperKitName)
        }
    }

    /// Make a (downloaded or to-be-downloaded) model active only after its fresh engine is
    /// completely ready. A failed or cancelled candidate leaves both the setting and the live
    /// transcriber untouched.
    func setActiveModel(_ desc: ModelDescriptor) async {
        // Whole descriptors, not ids: every local server has the same id.
        if settings.activeModel == desc, modelState == .ready {
            // Selecting the still-active model is also how the user can retract a queued switch.
            // Preserve that intent while another candidate is still warming so its later callback
            // cannot silently reinstate the obsolete selection.
            if modelPreparationTask != nil || modelPreparationLease.isActive
                || pendingModel != nil || preparedModelActivation != nil {
                stagePendingModel(desc)
                if preparedModelActivation?.descriptor != desc {
                    preparedModelActivation = nil
                }
            } else {
                clearPendingModel()
            }
            return
        }
        guard !mediaLibrary.isBusy, !state.isActive, activeInference == nil,
              quarantinedInferenceGeneration == nil, quarantineRebuildTask == nil,
              modelPreparationTask == nil, !modelPreparationLease.isActive else {
            stagePendingModel(desc)
            if preparedModelActivation?.descriptor != desc {
                preparedModelActivation = nil
            }
            return
        }
        if let prepared = preparedModelActivation, prepared.descriptor == desc {
            preparedModelActivation = nil
            clearPendingModel()
            commitPreparedModel(prepared)
            return
        }
        preparedModelActivation = nil
        clearPendingModel()
        await prepareModel(desc, activateOnSuccess: true)
    }

    /// Try the server described by the settings form, and with `activate` switch to it. The same
    /// check guards both: a server that does not answer never replaces a model that works.
    /// Returns how long the server took.
    func checkLocalServer(_ draft: LocalServerDraft, activate: Bool) async throws -> Duration {
        let (configuration, keySource) = try draft.resolved(against: settings.data.localServer)
        let elapsed = try await LocalServerClient.check(configuration, key: keySource)
        guard activate else { return elapsed }
        try Task.checkCancellation()
        if case .new(let key) = keySource { try LocalServerKeychain.save(key, for: configuration.endpoint) }
        await setActiveModel(.localServer(configuration))
        return elapsed
    }

    /// Applies the last model selected during a recording after that recording has released its
    /// engine. Multiple taps collapse to the final ID and never warm competing engines.
    @discardableResult
    private func modelLifecycleDidChange() -> ModelActivationDrainResult {
        // A descriptor may be queued while another candidate is still warming. Let that operation
        // finish first; its completion is another lifecycle edge and cannot lose the pending bit.
        let drainResult: ModelActivationDrainResult
        if modelPreparationTask != nil || modelPreparationLease.isActive
            || quarantineRebuildTask != nil {
            drainResult = .blocked
        } else if !modelActivationLifecycle.hasPending {
            drainResult = .noPending
        } else if modelActivationLifecycle.lifecycleChanged(
            dictationState: state,
            mediaIsBusy: mediaLibrary.isBusy,
            hasActiveInference: activeInference != nil,
            hasQuarantinedInference: quarantinedInferenceGeneration != nil,
            currentEngineIsReady: modelState == .ready
        ) == .drainExactlyOnce {
            activatePendingModelIfNeeded()
            drainResult = .drained
        } else {
            drainResult = .blocked
        }

        performQuarantineReplacement(quarantineReplacementGate.command(after: drainResult))
        refreshRetryOffer()
        return drainResult
    }

    /// Called only after `modelActivationLifecycle` consumed the edge. This function performs one
    /// commit or schedules one preparation; completion callbacks deliver any later edge.
    private func activatePendingModelIfNeeded() {
        guard let descriptor = pendingModel else { return }

        if let prepared = preparedModelActivation, prepared.descriptor == descriptor {
            clearPendingModel()
            preparedModelActivation = nil
            commitPreparedModel(prepared)
            return
        }

        preparedModelActivation = nil
        clearPendingModel()
        if settings.activeModel == descriptor, modelState == .ready,
           !quarantineReplacementGate.replacementRequired { return }
        guard modelPreparationLease.reserveDispatch() else {
            stagePendingModel(descriptor)
            return
        }
        Task { @MainActor [weak self] in
            guard let self else { return }
            let started = await self.prepareModel(
                descriptor,
                activateOnSuccess: true,
                ownsPreparationDispatch: true
            )
            if !started {
                self.modelPreparationLease.cancelDispatch()
                self.modelLifecycleDidChange()
            }
        }
    }

    private func stagePendingModel(_ descriptor: ModelDescriptor) {
        pendingModel = descriptor
        modelActivationLifecycle.stage()
    }

    private func clearPendingModel() {
        pendingModel = nil
        modelActivationLifecycle.clear()
    }

    /// Download + warm a model WITHOUT changing the active one. Drives per-row progress.
    func downloadModel(_ desc: ModelDescriptor) async {
        await prepareModel(desc, activateOnSuccess: false)
    }

    /// Cancel the one in-flight model operation. The row stays in a short "Cancelling" state
    /// until the engine has unwound, then the files of a new download are removed.
    func cancelModelDownload() {
        guard let task = modelPreparationTask,
              modelPreparationID != nil,
              let modelID = modelDownloadState.modelID,
              let purpose = modelDownloadState.purpose,
              modelDownloadState.isInProgress
        else { return }

        modelPreparationCancellationRequested = true
        modelDownloadState = .cancelling(modelID: modelID, purpose: purpose)
        task.cancel()
    }

    /// One transactional path for initial load, model switching and library downloads.
    /// `activateOnSuccess` is the commit point: until then, the existing active engine and
    /// persisted id remain exactly as they were.
    @discardableResult
    private func prepareModel(
        _ desc: ModelDescriptor,
        activateOnSuccess: Bool,
        ownsPreparationDispatch: Bool = false
    ) async -> Bool {
        guard modelPreparationTask == nil, quarantineRebuildTask == nil else { return false }
        guard modelPreparationLease.beginPreparation(
            ownsReservedDispatch: ownsPreparationDispatch
        ) else { return false }

        let operationID = UUID()
        let previousModelState = modelState
        let (wasDownloaded, bytesBefore) = ModelFiles.cachedStatus(desc)
        let wasActive = settings.data.activeModelID == desc.id

        let candidate = Self.makeEngine(for: desc)
        let purpose: ModelPreparationPurpose = activateOnSuccess ? .activate : .download
        modelPreparationID = operationID
        modelPreparationCancellationRequested = false
        modelPreparationIsQuickLoad = wasDownloaded && activateOnSuccess
        modelDownloadState = .downloading(
            modelID: desc.id,
            progress: wasDownloaded ? nil : 0,
            purpose: purpose
        )
        if wasActive { modelState = .loading(wasDownloaded ? nil : 0) }

        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.runModelPreparation(
                desc,
                candidate: candidate,
                activateOnSuccess: activateOnSuccess,
                hadFiles: bytesBefore > 0,
                wasActive: wasActive,
                previousModelState: previousModelState,
                purpose: purpose,
                operationID: operationID
            )
        }
        modelPreparationTask = task
        await task.value
        return true
    }

    private func runModelPreparation(
        _ desc: ModelDescriptor,
        candidate: any TranscriptionEngine,
        activateOnSuccess: Bool,
        hadFiles: Bool,
        wasActive: Bool,
        previousModelState: ModelState,
        purpose: ModelPreparationPurpose,
        operationID: UUID
    ) async {
        do {
            try await candidate.warmUp { [weak self] progress in
                Task { @MainActor in
                    self?.reportModelProgress(progress, for: desc.id, operationID: operationID,
                                              updatesActiveState: wasActive)
                }
            }
            // Some dependency loaders finish successfully even after their caller is cancelled.
            // Cancellation is still authoritative: never commit that candidate afterward.
            try Task.checkCancellation()

            guard modelPreparationID == operationID else { return }
            ModelFiles.invalidateStatusCache()
            if activateOnSuccess {
                // A newer tap wins over the operation that just completed. Otherwise commit only
                // when no recording/inference can still be tied to the existing engine.
                if let pendingModel, pendingModel != desc {
                    preparedModelActivation = nil
                } else {
                    let prepared = PreparedModelActivation(descriptor: desc, engine: candidate)
                    switch PreparedModelActivationPolicy.resolve(
                        dictationState: state,
                        mediaIsBusy: mediaLibrary.isBusy,
                        hasActiveInference: activeInference != nil,
                        hasQuarantinedInference: quarantinedInferenceGeneration != nil,
                        currentEngineIsReady: modelState == .ready
                    ) {
                    case .activateNow:
                        clearPendingModel()
                        preparedModelActivation = nil
                        commitPreparedModel(prepared)
                    case .deferUntilIdle:
                        if pendingModel == nil { stagePendingModel(desc) }
                        if pendingModel == desc { preparedModelActivation = prepared }
                    }
                }
            } else if wasActive {
                modelState = previousModelState
            }
            finishModelPreparation(operationID: operationID, state: .idle)
        } catch {
            guard modelPreparationID == operationID else { return }
            let cancelled = modelPreparationCancellationRequested
                || Task.isCancelled
                || ModelDownloadFailure.isCancellation(error)
            let failure = ModelDownloadFailure(model: desc, purpose: purpose, error: error)

            if failure.discardsFiles(hadFiles: hadFiles, cancelled: cancelled) {
                ModelFiles.delete(desc)
            }
            ModelFiles.invalidateStatusCache()

            if wasActive {
                if cancelled || previousModelState == .ready {
                    modelState = previousModelState
                } else {
                    modelState = .failed(failure.message)
                }
            }

            // A failed activation candidate is not automatically retried from its own pending
            // intent. Once the task releases its warm-up lease, a quarantined active engine gets
            // its one required rebuild instead; a later user action can retry the candidate.
            if activateOnSuccess, pendingModel == desc {
                clearPendingModel()
            }

            if cancelled {
                finishModelPreparation(operationID: operationID, state: .idle)
            } else {
                NSLog("Dictari model preparation failed for %@: %@",
                      desc.id, error.localizedDescription)
                finishModelPreparation(operationID: operationID, state: .failed(failure))
            }
        }
    }

    private func reportModelProgress(
        _ progress: Double,
        for modelID: String,
        operationID: UUID,
        updatesActiveState: Bool
    ) {
        guard modelPreparationID == operationID,
              case .downloading(let activeID, _, let purpose) = modelDownloadState,
              activeID == modelID
        else { return }

        let clamped = min(max(progress, 0), 1)
        modelDownloadState = .downloading(
            modelID: modelID,
            progress: clamped,
            purpose: purpose
        )
        if updatesActiveState { modelState = .loading(clamped) }
    }

    private func finishModelPreparation(operationID: UUID, state: ModelDownloadState) {
        guard modelPreparationID == operationID else { return }
        modelDownloadState = state
        modelPreparationTask = nil
        modelPreparationLease.finishPreparation()
        modelPreparationID = nil
        modelPreparationCancellationRequested = false
        modelLifecycleDidChange()
    }

    private func commitPreparedModel(_ prepared: PreparedModelActivation) {
        transcriber = prepared.engine
        if let server = prepared.descriptor.server {
            // A key nothing refers to any more: it was removed, or belonged to another address.
            if let old = settings.data.localServer, old.keyRevision != nil,
               server.keyRevision == nil || server.endpoint.origin != old.endpoint.origin {
                LocalServerKeychain.delete(for: old.endpoint)
            }
            settings.data.localServer = server
        }
        settings.data.activeModelID = prepared.descriptor.id
        modelState = .ready
        quarantineReplacementGate.freshEngineCommitted()
    }

    /// Delete a model's files. Of the active model, only what an interrupted download left.
    func deleteModel(_ desc: ModelDescriptor) {
        if desc.id == settings.data.activeModelID {
            guard modelPreparationTask == nil, modelState != .ready, !ModelFiles.isDownloaded(desc) else { return }
        }
        if pendingModel?.id == desc.id { clearPendingModel() }
        if preparedModelActivation?.descriptor.id == desc.id { preparedModelActivation = nil }
        ModelFiles.delete(desc)
        ModelFiles.invalidateStatusCache()
    }

    private func wireHotkey() {
        hotkey.onAvailabilityChanged = { [weak self] unavailability in
            guard let self else { return }
            self.hotkeyUnavailability = unavailability
            let available = unavailability == nil
            // A new Secure Event Input owner changes only the status text, not the pill.
            guard available != self.hotkeyArmed else { return }
            self.hotkeyArmed = available
            guard !self.isTerminating else { return }
            if PillPresentationPolicy.shouldShow(
                alwaysShowPill: self.settings.data.alwaysShowPill,
                dictationIsActive: self.state.isActive
            ) {
                self.pill.show()
            } else {
                if !self.pillExpanded { self.pill.hide(force: true) }
            }
        }
        hotkey.onRevisionActivate = { [weak self] in self?.handleActivate(revise: true, fromShortcut: true) }
        hotkey.onActivate = { [weak self] in self?.handleActivate(fromShortcut: true) }
        hotkey.onConversationActivate = { [weak self] in self?.handleConversationShortcut() }
        hotkey.onPasteLast = { [weak self] in self?.pasteLastDictation() }
        hotkey.onDeactivate = { [weak self] in self?.handleDeactivate() }
        hotkey.onCancel = { [weak self] in self?.handleCancelShortcut() }

        audio.onLevel = { [weak self] level in
            guard let self else { return }
            // Live typing must not lose sight of a key the user pressed just before the stop
            // shortcut: the system remembers only the latest one.
            if let typed = self.liveTyping?.planner.typed, !typed.isEmpty { UserInputMonitor.shared.sample() }
            self.appendLevel(level)
        }
        // A Bluetooth microphone wakes late: the cue means "speak now", so it waits for that.
        audio.onInputLive = { [weak self] in self?.playStartSound() }
        audio.onInputSilence = { [weak self] silent in self?.inputIsSilent = silent }
        audio.onAutoStop = { [weak self] in self?.handleAutoStop() }
        audio.onSamples = { [weak self] samples, offset in
            guard let self else { return }
            if let streamingSession = self.streamingSession {
                streamingSession.stream.append(samples)
            } else {
                self.backgroundSession?.append(samples, at: offset)
            }
        }
    }

    // MARK: - Hotkey handlers

    /// Around the recording of a new shortcut in Settings. Not during a dictation, which would lose
    /// the keys that end it.
    func pauseShortcuts() { if !state.isActive { hotkey.pause() } }
    func resumeShortcuts() { hotkey.resume() }

    /// `fromShortcut` is false for a click on the pill, which always means what it says.
    private func handleActivate(revise: Bool = false, fromShortcut: Bool = false) {
        // While a conversation runs, the dictation and correction shortcuts mean "stop" too.
        switch ConversationPolicy.activation(
            revise ? .revisionShortcut : .dictationShortcut,
            state: state, conversationActive: conversation != nil
        ) {
        case .endConversation: endConversation(); return
        case .ignore: return
        case .ordinary, .startConversation, .stopDictation: break
        }
        let activationAt = DictationStageTiming.enabled ? ContinuousClock.now : nil
        switch settings.data.interactionMode {
        case .toggle:
            switch ToggleHotkeyAction.resolve(
                for: state,
                sinceAutoStop: fromShortcut ? silenceStopAt?.duration(to: .now) : nil
            ) {
            case .start: startDictation(revise: revise, activationAt: activationAt)
            case .stop: stopDictation()
            case .ignore: break
            }
        case .pushToTalk:
            if !state.isActive {
                startDictation(revise: revise, activationAt: activationAt, whileHeld: fromShortcut)
            }
        }
    }

    private func handleDeactivate() {
        // Push-to-talk key release ends the session. A conversation is always a toggle: a
        // release (of the dictation key that just stopped it, say) must not act on it.
        if settings.data.interactionMode == .pushToTalk, case .listening = state, conversation == nil {
            stopDictation()
        }
    }

    var canStartMedia: Bool {
        !mediaLibrary.isBusy && !state.isActive && retryingRecoveryID == nil && activeInference == nil
            && quarantinedInferenceGeneration == nil && modelState == .ready
            && !pillRefinement.isBusy && !textRefinement.isBusy
    }

    func transcribeMediaFile(_ url: URL) {
        guard canStartMedia else { return }
        mediaLibrary.startFile(url, engine: transcriber, language: settings.data.defaultLanguage, corrector: vocabulary.corrector)
    }

    func recordMeeting(application: SCRunningApplication, microphone: Bool) {
        guard canStartMedia else { return }
        mediaLibrary.startMeeting(application: application, microphone: microphone, engine: transcriber,
                                  language: settings.data.defaultLanguage, corrector: vocabulary.corrector)
    }

    func analyzeMeetingSpeakers(_ document: MediaDocument) {
        guard canStartMedia else { return }
        mediaLibrary.analyzeSpeakers(document)
    }

    func resumeMedia(_ document: MediaDocument) {
        guard canStartMedia else { return }
        mediaLibrary.resume(document, engine: transcriber, corrector: vocabulary.corrector)
    }

    // MARK: - Dictation lifecycle

    /// `whileHeld`: a push-to-talk press, whose release is what stops it.
    func startDictation(revise: Bool = false, activationAt: ContinuousClock.Instant? = nil,
                        conversation conversationMode: Bool = false, whileHeld: Bool = false) {
        switch DictationStartPolicy.resolve(
            state: state, mediaIsBusy: mediaLibrary.isBusy, conversationActive: conversation != nil,
            revise: revise, editorRevisionIsRunning: textRefinement.isBusy
        ) {
        case .start: break
        case .ignore: return
        case .refuseRevision:
            setState(.error(String(localized: "A revision is still finishing. Try again shortly.",
                                   comment: "Error when a text revision is already running")))
            pill.show()
            scheduleHide(after: FeedbackTiming.errorHoldSeconds)
            return
        }
        hideTask?.cancel()
        idleHideTask?.cancel()
        collapseTask?.cancel()
        activeDeliveryRecoveryID = nil
        pillExpanded = false
        // Permission is re-checked every time — the user may have revoked it in System
        // Settings — but the granted case checks synchronously and starts inline. Wrapping the
        // whole start in a Task queued it behind whatever the main actor was already doing
        // (a settings pane mid-layout, a stats recompute), and that wait clips the first
        // syllable. Only the never-asked case still takes the async prompt path.
        if audio.permissionGranted {
            beginAuthorizedDictation(revise: revise, activationAt: activationAt,
                                     conversation: conversationMode)
        } else {
            Task {
                let granted = await audio.requestPermission()
                refreshPermissions()
                guard granted else {
                    setState(.error(String(localized: "Microphone access needed",
                                           comment: "Permission status: Microphone is not granted")))
                    pill.show()
                    scheduleHide(after: FeedbackTiming.errorHoldSeconds)
                    return
                }
                // A second press during the prompt asked twice.
                guard !state.isActive, conversation == nil else { return }
                // The key was let go to answer the prompt: nothing would stop this recording.
                guard !whileHeld || hotkey.isDictationKeyHeld else {
                    scheduleHide(after: 0)
                    return
                }
                beginAuthorizedDictation(revise: revise, activationAt: activationAt,
                                         conversation: conversationMode)
            }
        }
    }

    private func beginAuthorizedDictation(revise: Bool, activationAt: ContinuousClock.Instant?,
                                          conversation conversationMode: Bool = false) {
        activeStageTiming = DictationStageTiming.enabled
            ? DictationStageTiming(activationAt: activationAt, startAt: ContinuousClock.now)
            : nil
        levels.reset()
        let modelWasReadyAtStart = modelState == .ready
        // Hypotheses are only worth their compute when live typing will consume them. The
        // legacy `realtimeTranscriptionEnabled` flag fed an Accessibility preview that no longer
        // exists, so it no longer opens a stream on its own.
        //
        // A conversation is always batch. Each segment is transcribed once, at its pause, by a
        // job that waits for the previous segment's job; an incremental session would hold an
        // inference lease from the moment capture resumes and so overlap the previous segment's
        // final decode on the same engine. Batch also rules out live typing (it needs a stream),
        // which could not coexist with pastes landing between turns.
        let transcriptionMode = conversationMode ? .batch : RecordingTranscriptionMode.select(
            realtimeEnabled: settings.data.liveTypingEnabled
                && settings.data.autoPasteIntoFocus,
            modelReady: modelWasReadyAtStart,
            supportsStreaming: transcriber.supportsStreaming,
            supportsBackground: transcriber.supportsBackgroundTranscription
        )
        var context = RecordingTranscriptionContext(
            engine: transcriber,
            preferences: settings.data.dictationPreferences(for: nil),
            modelID: settings.activeModel.id,
            modelWasReadyAtStart: modelWasReadyAtStart,
            autoPasteIntoFocus: settings.data.autoPasteIntoFocus,
            transcriptionMode: transcriptionMode
        )
        // Decided before the engine starts: the incremental feed is configured once per
        // session, so this cannot be turned on halfway through.
        audio.streamsSamples = context.transcriptionMode.streamsSamples
        if conversationMode {
            // Before `.listening`: `setState` reads it to keep the Return reservation off.
            conversation = ConversationSession(segmentStart: ContinuousClock.now)
            conversationActive = true
            conversationCopiedTranscript = ""
        }
        // Make capture visible before the engine can open the device. The UI may lead the
        // microphone by a moment; the microphone must never lead the privacy indicator.
        setState(.listening)
        pill.show()
        activeStageTiming?.pillShowReturnedAt = ContinuousClock.now
        do {
            if conversationMode {
                try audio.start(autoStopAfterSilence: ConversationPolicy.silenceSeconds(
                    vadEnabled: settings.data.vadEnabled,
                    configuredSeconds: settings.data.vadSilenceSeconds))
            } else {
                try audio.start()
            }
            // Resolve once after capture starts: no workspace lookup on the mic-start path.
            // Switching apps or profiles later must not change audio already being recorded.
            sessionApp = injector.frontAppInfo()
            context.preferences = settings.data.dictationPreferences(for: sessionApp.bundleID)
            context.writingRule = settings.data.writingRule(for: sessionApp.bundleID)
            // No generative rewrite per segment: it would put a model round trip between each
            // pause and its paste, and a conversation's turns are delivered as spoken.
            context.revisionAction = conversationMode ? nil : DictationRevisionPolicy.action(
                explicitCorrection: revise, rule: context.writingRule
            )
            context.applicationBundleID = sessionApp.bundleID
            recordingContext = context
            if context.autoPasteIntoFocus {
                injector.prepareForDictation()
            }
            openIncrementalSession(
                mode: context.transcriptionMode,
                engine: context.engine,
                language: context.language
            )
            beginLiveTypingIfEligible(context: context)
            sessionStart = ContinuousClock.now
            conversation?.segmentStart = sessionStart
            // Otherwise `onInputLive` plays it once the microphone has woken up.
            if audio.inputIsLive { playStartSound() }
        } catch {
            activeStageTiming = nil
            closeIncrementalSession()
            clearConversation()
            setState(.error(String(localized: "Couldn't start recording", comment: "Pill error")))
            pill.show()
            scheduleHide(after: FeedbackTiming.errorHoldSeconds)
        }
    }

    func stopDictation() {
        // A conversation owns every stop request while it listens: the pill's finish button,
        // a shortcut press and the termination path all end it the same way.
        if conversation != nil {
            if state == .listening { endConversation() }
            return
        }
        let context = recordingContext ?? RecordingTranscriptionContext(
            engine: transcriber,
            preferences: settings.data.dictationPreferences(for: sessionApp.bundleID),
            modelID: settings.activeModel.id,
            modelWasReadyAtStart: modelState == .ready,
            autoPasteIntoFocus: settings.data.autoPasteIntoFocus,
            transcriptionMode: .batch
        )
        // Without Accessibility the injector copies to the clipboard on its own.
        // Quitting mid-dictation keeps the words (History + clipboard) but never pastes into
        // whatever happens to be focused while the app is going away.
        let shouldAutoPaste = context.autoPasteIntoFocus && !isTerminating
        let claimedSubmitToken = hotkey.claimDeferredSubmitWindow(
            openIfMissing: shouldAutoPaste
        )
        guard case .listening = state else {
            discardDeferredSubmit(claimedSubmitToken)
            return
        }
        let submitToken = shouldAutoPaste ? claimedSubmitToken : nil
        if !shouldAutoPaste { discardDeferredSubmit(claimedSubmitToken) }
        deferredSubmitToken = submitToken
        recordingContext = nil
        let stopTime = ContinuousClock.now
        var stageTiming = activeStageTiming
        activeStageTiming = nil
        stageTiming?.stopAt = stopTime
        let samples = audio.stop()
        stageTiming?.audioStoppedAt = ContinuousClock.now
        audio.streamsSamples = false
        retireLivePartialPresentation()
        var willFinalizeIncrementalSession = false
        // Every early exit releases the recording's inference lease, even a mis-tap or
        // proximity rejection. A native call that ignores cancellation remains quarantined.
        defer {
            if !willFinalizeIncrementalSession {
                closeIncrementalSession()
            }
        }
        // Read the measured loudness before any early return, so every recorded entry
        // carries it — including the ones rejected as too far or silent, which are exactly
        // the entries you need the number for.
        lastSpeechLevel = audio.lastSpeechLevel
        // Rebuild the graph so the next dictation starts instantly — but on a later main-actor
        // turn, not inline: `prearm()` costs 1–20 ms and an inline defer would pay it before
        // the transcription task below is even scheduled, straight out of the stop→inject budget.
        defer { Task { self.rearmAudio() } }
        var maxAmp: Float = 0
        if !samples.isEmpty {
            vDSP_maxmgv(samples, 1, &maxAmp, vDSP_Length(samples.count))
        }
        // A system clock adjustment must not change the minimum-duration decision or
        // saved duration. Keep the interval even when a failed capture returns no samples.
        let recorded = sessionStart.duration(to: stopTime).components
        let duration = Double(recorded.seconds) + Double(recorded.attoseconds) / 1e18

        // Discard accidental taps silently. Recording them produced runs of blank
        // zero-second history entries that told the user nothing, and a quick open-and-close
        // flashed a "too far" / "no audio" rejection for something that was never a dictation.
        let filter = settings.data.proximityFilter ?? .off
        guard !AccidentalSession.isAccidental(
            duration: duration, peak: maxAmp, speechLevel: lastSpeechLevel,
            minimumSpeechLevel: filter.minimumSpeechLevel,
            sampleCount: samples.count, minimumSamples: context.engine.minimumSamples,
            inputDelivered: audio.inputIsLive
        ) else {
            discardDeferredSubmit(submitToken)
            setState(.idle)
            scheduleHide(after: 0.0)
            return
        }

        // From this point on the recording is valuable, even if a signal/proximity heuristic
        // rejects it incorrectly. Start exactly one atomic safety copy before any such branch;
        // every outcome below reuses this task instead of creating a second competing record.
        setState(.transcribing)
        let recoveryTask = saveRecovery(
            samples: samples,
            duration: duration,
            language: context.language,
            modelID: context.modelID
        )
        pendingRecoveryTask = recoveryTask

        // Guard against silent capture (mic muted / wrong input device / no signal):
        // feeding Whisper digital silence makes it hallucinate ("Thank you", "Grazie").
        // Surface a clear hint instead, while keeping the original capture recoverable in case
        // the fixed threshold classified a quiet but valid long dictation incorrectly.
        guard !samples.isEmpty, maxAmp >= AccidentalSession.silencePeak else {
            discardDeferredSubmit(submitToken)
            record(text: "", duration: duration, latency: 0, tag: "no audio", language: context.language)
            // Exact zero means the input never delivered a signal, not that somebody spoke softly:
            // there is nothing in that recording to come back to, and only the user could delete it.
            finishWithSavedRecovery(recoveryTask, message: "No audio from the mic", failure: .noAudio,
                                    request: DeliveryRequest(context), keepsRecording: maxAmp > 0)
            return
        }

        // Coarse whole-session loudness guard. It intentionally does not claim to identify a
        // speaker: a close quiet voice and a distant loud voice can measure the same. Settings
        // explains the limitation and exposes the exact 0...1 measurement used here.
        if lastSpeechLevel < filter.minimumSpeechLevel {
            discardDeferredSubmit(submitToken)
            record(text: "", duration: duration, latency: 0, tag: "too far", language: context.language)
            finishWithSavedRecovery(recoveryTask, message: "Too far from the mic", failure: .tooFar,
                                    request: DeliveryRequest(context))
            return
        }

        // Only transcribe once a model is ready (see `engineForDelivery`, which also waits for one
        // that is about to be). With none coming, say so now.
        guard stopEngineDecision(for: context) != .unavailable else {
            discardDeferredSubmit(submitToken)
            record(text: "", duration: duration, latency: 0, tag: "failed", language: context.language)
            finishWithSavedRecovery(recoveryTask, message: "Model still loading", shown: modelFailureReason,
                                    failure: .modelNotReady, request: DeliveryRequest(context))
            return
        }
        let backgroundSession = self.backgroundSession
        let streamingSession = self.streamingSession
        // Only an incremental session opened a lease at recording start. Reading the slot
        // unconditionally was equivalent while nothing could overlap a recording's stop; in a
        // conversation the previous segment's batch inference may still own it.
        let recordingInference = backgroundSession != nil || streamingSession != nil
            ? activeInference : nil
        willFinalizeIncrementalSession = true
        playStopSound()

        let job = DeliveryJob(
            role: .dictation, context: context, samples: samples, duration: duration,
            stopTime: stopTime, shouldAutoPaste: shouldAutoPaste, submitToken: submitToken,
            recoveryTask: recoveryTask, backgroundSession: backgroundSession,
            streamingSession: streamingSession, recordingInference: recordingInference,
            stageTiming: stageTiming
        )
        transcriptionTask = Task { [weak self] in await self?.deliverTranscription(job) }
    }

    /// Everything one captured recording needs from stop to History. An ordinary dictation and
    /// every conversation segment go through the same `deliverTranscription`, so inference
    /// leases, vocabulary, spoken formatting, injection and recovery behave identically; `role`
    /// only decides who owns the pill and the dictation state.
    private struct DeliveryJob {
        let role: DeliveryRole
        let context: RecordingTranscriptionContext
        let samples: [Float]
        let duration: Double
        let stopTime: ContinuousClock.Instant
        let shouldAutoPaste: Bool
        let submitToken: DeferredSubmitToken?
        let recoveryTask: Task<UUID?, Never>
        let backgroundSession: BackgroundTranscriptionSession?
        let streamingSession: ActiveStreamingSession?
        let recordingInference: ActiveInference?
        let stageTiming: DictationStageTiming?
        /// Set when the pill's Try again runs a saved recording once more.
        var retriedRecording: DictationRecovery? = nil
        /// When it was spoken.
        var retriedRecordingDate: Date? { retriedRecording?.createdAt }
    }

    private enum DeliveryRole: Equatable {
        /// Owns the dictation state and the pill for its outcome, as it always has.
        case dictation
        /// Leaves the state `.listening` (the conversation keeps capturing) and reports its
        /// outcome to the conversation instead.
        case conversationSegment(conversationID: UUID, index: Int)

        var segment: (conversationID: UUID, index: Int)? {
            if case .conversationSegment(let id, let index) = self { return (id, index) }
            return nil
        }
    }

    private func deliverTranscription(_ job: DeliveryJob) async {
        let context = job.context
        let samples = job.samples
        let duration = job.duration
        let stopTime = job.stopTime
        let submitToken = job.submitToken
        let recoveryTask = job.recoveryTask
        // Read before the first suspension: the next recording overwrites it.
        let speechLevel = lastSpeechLevel
        // Frozen with the recording: a settings change applies to the next dictation, never
        // halfway through this one.
        let sessionLanguage = context.language
        let backgroundSession = job.backgroundSession
        let streamingSession = job.streamingSession
        let recordingInference = job.recordingInference
        let segment = job.role.segment
        do {
            var stageTiming = job.stageTiming
            var timingOutcome: DictationStageTiming.Outcome = .interrupted
            defer { stageTiming?.emitDelivery(mode: context.transcriptionMode, outcome: timingOutcome) }
            defer { self.discardDeferredSubmit(submitToken) }
            // Persistence and inference deliberately race. Any failed/interrupted path joins the
            // atomic commit before reporting recovery, while confirmed delivery deletes only an
            // already-committed record. Thus a normal disk delay cannot sit on stop→inference.
            guard !Task.isCancelled else { return }
            let readyEngine = await self.engineForDelivery(of: context, conversationID: segment?.conversationID)
            // The user may have cancelled while the model was loading.
            guard !Task.isCancelled else { return }
            guard let sessionEngine = readyEngine else {
                self.record(text: "", duration: duration, latency: 0, tag: "failed",
                            language: sessionLanguage,
                            retryOf: job.retriedRecordingDate)
                if let segment {
                    self.conversationSegmentFailed(segment, recoveryTask: recoveryTask,
                                                   message: "Model not ready", shown: self.modelFailureReason,
                                                   endsConversation: true)
                } else {
                    self.finishWithSavedRecovery(recoveryTask,
                                                 message: "Model still loading", shown: self.modelFailureReason,
                                                 failure: .modelNotReady, request: DeliveryRequest(context),
                                                 retrying: job.retriedRecording)
                }
                return
            }
            stageTiming?.inferenceTaskStartedAt = ContinuousClock.now
            let activeInference = recordingInference ?? self.beginInference(engine: sessionEngine)
            let engine = activeInference.engine
            do {
                let generation = activeInference.generation
                stageTiming?.inferenceAwaitStartedAt = ContinuousClock.now
                let output = try await TranscriptionDeadline.run(
                    for: engine.inferenceLimit(sampleCount: samples.count),
                    onOperationFinished: { [weak self] in
                        // Incremental sessions own their lifecycle callback from recording
                        // start, including cancellation before the user stops.
                        guard backgroundSession == nil, streamingSession == nil else { return }
                        Task { @MainActor [weak self] in
                            self?.inferenceOperationDidFinish(generation)
                        }
                    }
                ) {
                    // The detailed variants return the exact text the plain calls did, plus
                    // per-word confidence for the corrector and History.
                    if let streamingSession {
                        return try await streamingSession.stream.finishDetailed(samples: samples)
                    }
                    if let backgroundSession {
                        return try await backgroundSession.finishDetailed(samples: samples)
                    }
                    return try await engine.transcribeDetailed(samples: samples, language: sessionLanguage)
                }
                stageTiming?.transcriptReadyAt = ContinuousClock.now
                // The user may have cancelled while transcription was in flight.
                guard !Task.isCancelled, self.finishInference(activeInference) else {
                    self.pendingRecoveryTask = nil
                    return
                }
                self.backgroundSession = nil
                self.streamingSession = nil
                self.retireLivePartialPresentation()
                // Vocabulary correction belongs to the transcript. Optional generative revision
                // only changes delivery; history retains this original for comparison/recovery.
                // Confident words get exactly the strict rules; only words the engine itself
                // was unsure of may take the looser, sound-alike vocabulary match.
                let confidenceCorrection = self.vocabulary.correct(output)
                // Spoken commands ("virgola", "a capo") are opt-in: converting words to
                // punctuation silently rewrites prose for anyone who didn't ask for it.
                let trimmed = DictationText.finish(
                    confidenceCorrection.text, sessionLanguage: sessionLanguage,
                    spokenLanguages: self.settings.data.effectiveSpokenLanguages,
                    spokenCommands: self.settings.data.spokenCommandsEnabled
                )
                // A line break said on its own is delivered, but there is nothing in it to
                // revise, show, list in History or keep a recording for.
                let hasWords = DictationText.hasWords(trimmed)
                if let segment, ConversationPolicy.discardsTranscript(trimmed) {
                    // A gap the model heard nothing in (a cough, a breath): not a failure in a
                    // conversation, and not worth a History row or a retained recording.
                    self.deleteSavedRecovery(recoveryTask)
                    self.conversationSegmentFinished(segment, result: .discarded)
                    return
                }
                // A recording that is already in History is never a mis-tap, and line breaks alone
                // are no transcript of it: only the user deletes it.
                let isRetry = job.retriedRecording != nil
                let isNoiseWord = segment == nil && AccidentalSession.isNoiseWord(
                    output.text, duration: duration, speechLevel: speechLevel)
                if !isRetry, isNoiseWord
                    || AccidentalSession.isAccidental(duration: duration, transcriptIsEmpty: trimmed.isEmpty) {
                    // Nothing said in a brief open-and-close: close as quietly as a mis-tap.
                    self.pendingRecoveryTask = nil
                    self.deleteSavedRecovery(recoveryTask)
                    self.setState(.idle)
                    self.scheduleHide(after: 0.0)
                    return
                }
                if trimmed.isEmpty || (isRetry && !hasWords) {
                    self.record(text: "", duration: duration, latency: 0, tag: "no speech",
                                language: sessionLanguage,
                                retryOf: job.retriedRecordingDate)
                    self.finishWithSavedRecovery(recoveryTask, message: "No speech detected", failure: .noSpeech,
                                                 request: DeliveryRequest(context),
                                                 retrying: job.retriedRecording)
                    return
                }
                let originalText = context.preferences.format(trimmed)
                // Located in the final History text, after formatting, so offsets index exactly
                // what History stores. nil when the engine gave no scores at all. Evaluated at
                // record time, which on the success path is after the paste has landed.
                let uncertainSpans = { () -> [UncertainSpan]? in
                    output.hasConfidence
                        ? UncertainSpan.locate(confidenceCorrection.uncertainWords, in: originalText)
                        : nil
                }
                var deliveryText = originalText
                if let action = context.revisionAction, hasWords {
                    self.isRevising = true
                    do {
                        // One model request at a time. The pill's preview that this dictation
                        // superseded needs a moment to let go; one open in Settings may finish.
                        guard await BoundedWait.until(within: Self.revisionSlotWaitLimit, {
                            !self.textRefinement.isBusy && !self.pillRefinement.isBusy
                        }) else {
                            throw WritingError.unavailable(String(localized: "A revision is still finishing. Try again shortly.",
                                                                          comment: "Error when a text revision is already running"))
                        }
                        let revised = try await self.pillRefinement.reviseBeforeInsertion(trimmed, action: action)
                        try Task.checkCancellation()
                        deliveryText = context.preferences.format(
                            DictationText.restoringLineBreaks(of: trimmed, around: revised))
                    } catch {
                        self.isRevising = false
                        guard !Task.isCancelled else { return }
                        self.lastTranscript = originalText
                        self.record(text: originalText, duration: duration, latency: 0,
                                    tag: "revision failed", language: sessionLanguage,
                                    uncertainSpans: uncertainSpans(),
                                    retryOf: job.retriedRecordingDate)
                        self.markRecoveryOutcome(recoveryTask, description: error.localizedDescription,
                                                 transcript: originalText)
                        self.pendingRecoveryTask = nil
                        self.setState(.error(error.localizedDescription))
                        self.scheduleHide(after: FeedbackTiming.errorHoldSeconds)
                        return
                    }
                    self.isRevising = false
                }
                if hasWords { self.lastTranscript = deliveryText }
                // Quitting meanwhile: never paste into whatever happens to be focused while the
                // app is going away (the same rule `stopDictation` applies).
                let shouldAutoPaste = job.shouldAutoPaste && !self.isTerminating
                var kind: DictationState.SuccessKind
                // Persisted in English: `HistoryTimeline` matches recovery descriptions by text.
                // Screens translate them through `DictationRecovery.displayFailureDescription`.
                var recoveryDescription: String
                var delivery: InjectionDelivery?
                var submitWasPosted = false
                // Live typing owns delivery only when it already wrote text; otherwise (nil)
                // the ordinary paste below runs exactly as without the feature.
                let liveDelivery = await self.finishLiveTyping(finalText: deliveryText)
                if Task.isCancelled {
                    self.pendingRecoveryTask = nil
                    return
                }
                if let liveDelivery {
                    stageTiming?.deliveryReturnedAt = ContinuousClock.now
                    switch liveDelivery {
                    case .typed:
                        kind = .inserted
                        recoveryDescription = "Typed live into the focused field"
                        let submitCompletion = self.completeDeferredSubmit(submitToken, inputWasPosted: true)
                        submitWasPosted = submitCompletion == .posted
                        if submitCompletion == .replayFailed {
                            kind = .submitFailed
                            recoveryDescription = "Typed live; check the text before pressing Return"
                        }
                    case .interrupted:
                        // Never finish into a field whose caret may have moved: the partial text
                        // stays as it is, and the pill offers the whole final transcript.
                        _ = self.completeDeferredSubmit(submitToken, inputWasPosted: false)
                        kind = .copiedToClipboard
                        recoveryDescription = self.writeClipboard(deliveryText)
                            ? "Live typing interrupted; transcript copied"
                            : "Live typing interrupted; copy failed"
                    }
                } else if shouldAutoPaste {
                    // The field focused at delivery time is the target; see TextInjector.
                    do {
                        let resolvedDelivery = await self.injector.injectDelivery(
                            deliveryText,
                            textIsPreprocessed: true
                        )
                        stageTiming?.deliveryReturnedAt = ContinuousClock.now
                        delivery = resolvedDelivery
                        if Task.isCancelled {
                            self.pendingRecoveryTask = nil
                            return
                        }
                        if resolvedDelivery.initialResult == .cancelled {
                            self.pendingRecoveryTask = nil
                            return
                        }
                        switch resolvedDelivery.initialResult {
                        case .pasteUnverified:
                            kind = .pastedUnverified
                            recoveryDescription = "Paste could not be verified"
                            let submitCompletion = self.completeDeferredSubmit(submitToken, inputWasPosted: true)
                            submitWasPosted = submitCompletion == .posted
                            if submitCompletion == .replayFailed {
                                kind = .submitFailed
                                recoveryDescription = "Paste unverified; check the text before pressing Return"
                            }
                        case .copiedToClipboard:
                            kind = .copiedToClipboard
                            recoveryDescription = "Could not insert; transcript copied"
                            _ = self.completeDeferredSubmit(submitToken, inputWasPosted: false)
                        case .secureFieldBlocked:
                            kind = .copiedToClipboard
                            recoveryDescription = "Secure field blocked insertion; transcript copied"
                            _ = self.completeDeferredSubmit(submitToken, inputWasPosted: false)
                        case .clipboardWriteFailed:
                            _ = self.completeDeferredSubmit(submitToken, inputWasPosted: false)
                            let elapsed = stopTime.duration(to: .now).components
                            let latency = Int(elapsed.seconds * 1_000
                                + elapsed.attoseconds / 1_000_000_000_000_000)
                            self.record(text: originalText, duration: duration, latency: latency,
                                        tag: "clipboard failed", language: sessionLanguage,
                                        uncertainSpans: uncertainSpans(),
                                        retryOf: job.retriedRecordingDate)
                            self.markRecoveryOutcome(
                                recoveryTask,
                                description: "Clipboard write failed",
                                transcript: originalText
                            )
                            if let segment {
                                self.conversationSegmentFinished(
                                    segment, result: .failed(String(localized: "Copy failed — transcript saved in History", comment: "Pill error")))
                                return
                            }
                            self.pendingRecoveryTask = nil
                            self.setState(.error(String(localized: "Copy failed — transcript saved in History", comment: "Pill error")))
                            self.scheduleHide(after: FeedbackTiming.errorHoldSeconds)
                            return
                        case .cancelled:
                            return
                        }
                    }
                } else {
                    guard self.writeClipboard(deliveryText) else {
                        let elapsed = stopTime.duration(to: .now).components
                        let latency = Int(elapsed.seconds * 1_000
                            + elapsed.attoseconds / 1_000_000_000_000_000)
                        self.record(text: originalText, duration: duration, latency: latency,
                                    tag: "clipboard failed", language: sessionLanguage,
                                    uncertainSpans: uncertainSpans(),
                                    retryOf: job.retriedRecordingDate)
                        self.markRecoveryOutcome(
                            recoveryTask,
                            description: "Clipboard write failed",
                            transcript: originalText
                        )
                        if let segment {
                            self.conversationSegmentFinished(
                                segment, result: .failed(String(localized: "Copy failed — transcript saved in History", comment: "Pill error")))
                            return
                        }
                        self.pendingRecoveryTask = nil
                        self.setState(.error(String(localized: "Copy failed — transcript saved in History", comment: "Pill error")))
                        self.scheduleHide(after: FeedbackTiming.errorHoldSeconds)
                        return
                    }
                    kind = .copiedToClipboard
                    stageTiming?.deliveryReturnedAt = ContinuousClock.now
                    recoveryDescription = "Transcribed and copied"
                }
                let elapsed = stopTime.duration(to: .now).components
                let latency = Int(elapsed.seconds * 1_000 + elapsed.attoseconds / 1_000_000_000_000_000)
                // Success UI first, bookkeeping after: the history encode has no business
                // sitting between the paste landing and the pill confirming it.
                // Linger on the transcript box so it's readable; the paste confirmation is brief.
                // Only the transcript box needs reading time; the two confirmations don't.
                if let segment {
                    // The pill keeps listening; only text with nowhere to go changes it.
                    self.conversationSegmentFinished(segment, result: .delivered(kind, text: deliveryText))
                } else if hasWords {
                    self.showSuccess(kind)
                } else {
                    // The cards would show the previous transcript: the new line speaks for itself.
                    self.setState(.idle)
                    self.scheduleHide(after: 0)
                }
                stageTiming?.feedbackReturnedAt = ContinuousClock.now
                timingOutcome = switch kind {
                case .inserted: .liveInserted
                case .pastedUnverified: .pasteCallReturned
                case .submitFailed: .submitFailed
                case .copiedToClipboard: .clipboard
                }
                guard hasWords else {
                    self.pendingRecoveryTask = nil
                    self.deleteSavedRecovery(recoveryTask)
                    return
                }
                if segment == nil, context.revisionAction == nil {
                    self.offerPillWriting(context.writingRule, recordedApp: context.applicationBundleID, kind: kind)
                }
                let spans = uncertainSpans()
                self.lastTranscriptUncertainty = spans.map { UncertainTranscript(text: originalText, spans: $0) }
                self.record(text: originalText, duration: duration, latency: latency,
                            tag: context.revisionAction == nil ? nil : "revised",
                            language: sessionLanguage, uncertainSpans: spans,
                            retryOf: job.retriedRecordingDate)
                self.pendingRecoveryTask = nil
                if shouldAutoPaste {
                    let deliveryToken = UUID()
                    // A segment must not take the dictation-level promotion slot; its own
                    // late verification is routed to the conversation below.
                    if segment == nil { self.activeDeliveryRecoveryID = deliveryToken }
                    let initialPersistence = self.markRecoveryOutcome(
                        recoveryTask,
                        description: recoveryDescription,
                        transcript: deliveryText
                    )
                    let mayPromoteDelivery = kind != .submitFailed
                    if let delivery, delivery.hasDeferredVerification, mayPromoteDelivery {
                        let verificationTiming = stageTiming
                        Task { @MainActor [weak self] in
                            // The failure-safe state must reach disk before confirmed delivery
                            // removes the PCM; that ordering cannot turn a failed paste into a
                            // missing recovery.
                            guard await initialPersistence.value != nil,
                                  let outcome = await delivery.verificationOutcome(),
                                  let self else { return }
                            verificationTiming?.emitReceiptObserved(
                                at: ContinuousClock.now,
                                outcome: outcome
                            )
                            if outcome == .confirmed { self.deleteSavedRecovery(recoveryTask) }
                            if let segment {
                                // The conversation pill is still listening; a paste that did not
                                // land joins the conversation's transcript card instead.
                                if AppFeedbackPresentation.successAfterPostedInputVerification(
                                    outcome, submitWasPosted: submitWasPosted
                                ) == .copiedToClipboard {
                                    self.conversationSegmentDidNotLand(segment, text: deliveryText)
                                }
                                return
                            }
                            guard self.activeDeliveryRecoveryID == deliveryToken,
                                  let refinedKind = AppFeedbackPresentation.successAfterPostedInputVerification(
                                      outcome, submitWasPosted: submitWasPosted
                                  )
                            else { return }
                            let presentation = LateVerificationPresentation.resolve(
                                state: self.state, refined: refinedKind)
                            guard presentation != .ignore else { return }
                            // This refinement invalidates the original unverified-paste hide token;
                            // route it through the shared helper so the confirmed checkmark cannot
                            // remain on screen indefinitely.
                            self.showSuccess(refinedKind)
                            // With "Always show" off the window left with the "pasted" pill, and a
                            // new state alone does not bring it back.
                            if presentation == .reopen { self.pill.show() }
                        }
                    }
                } else {
                    // A deliberate clipboard-only dictation has reached its requested endpoint;
                    // it should not leave a recovery duplicate behind.
                    self.deleteSavedRecovery(recoveryTask)
                }
            } catch {
                timingOutcome = Self.isTimeout(error) ? .inferenceTimeout : .failed
                if Task.isCancelled {
                    self.pendingRecoveryTask = nil
                    return
                }
                self.streamingSession?.stream.cancel()
                self.streamingSession = nil
                self.retireLivePartialPresentation()
                self.backgroundSession?.cancel()
                self.backgroundSession = nil
                if Self.isTimeout(error) {
                    guard self.replaceTimedOutInference(activeInference) else {
                        self.pendingRecoveryTask = nil
                        return
                    }
                } else if !self.finishInference(activeInference) {
                    self.pendingRecoveryTask = nil
                    return
                }
                self.record(text: "", duration: duration, latency: 0, tag: "failed",
                            language: sessionLanguage,
                            retryOf: job.retriedRecordingDate)
                if let segment {
                    // A timed-out engine is quarantined above, and a local server that failed
                    // rarely comes back within a pause. Later segments would fail the same way, so
                    // the conversation ends rather than keep capturing into errors.
                    self.conversationSegmentFailed(segment, recoveryTask: recoveryTask,
                                                   message: error.localizedDescription,
                                                   endsConversation: Self.isTimeout(error) || error is LocalServerError)
                    return
                }
                self.finishWithSavedRecovery(recoveryTask, message: error.localizedDescription,
                                             failure: .transcription, request: DeliveryRequest(context),
                                             retrying: job.retriedRecording)
            }
        }
    }

    /// Select one incremental owner for the frozen recording mode. Realtime is best-effort:
    /// a cold/unsupported stream silently falls back to the completed-phrase optimization,
    /// then to the unchanged batch path. Two sessions are never opened for one recording.
    private func openIncrementalSession(
        mode: RecordingTranscriptionMode,
        engine: any TranscriptionEngine,
        language: String
    ) {
        guard audio.streamsSamples else { return }
        switch mode {
        case .realtime:
            if openStreamingSession(
                engine: engine,
                language: language
            ) { return }
            if RecordingTranscriptionMode.fallbackAfterStreamingFailure(
                supportsBackground: engine.supportsBackgroundTranscription
            ) == .background {
                openBackgroundSession(engine: engine, language: language)
            } else {
                audio.streamsSamples = false
            }
        case .background:
            openBackgroundSession(engine: engine, language: language)
        case .batch:
            audio.streamsSamples = false
        }
    }

    @discardableResult
    private func openStreamingSession(
        engine: any TranscriptionEngine,
        language: String
    ) -> Bool {
        guard streamingSession == nil, backgroundSession == nil else { return false }
        let stream: any TranscriptionStream
        do {
            stream = try engine.startStream(language: language)
        } catch {
            return false
        }

        let inference = beginInference(engine: engine)
        let inferenceGeneration = inference.generation
        let previewGeneration = liveTranscriptionFence.begin()
        stream.installTerminationHandler { [weak self] in
            Task { @MainActor [weak self] in
                self?.inferenceOperationDidFinish(inferenceGeneration)
            }
        }
        streamingSession = ActiveStreamingSession(
            previewGeneration: previewGeneration,
            stream: stream
        )
        livePartialTask?.cancel()
        livePartialTask = Task { [weak self, stream] in
            for await update in stream.updates {
                guard !Task.isCancelled, let self else { return }
                guard self.liveTranscriptionFence.accepts(
                    update,
                    generation: previewGeneration,
                    isListening: self.state == .listening
                ) else { continue }
                self.liveTypingDidReceive(update.text, generation: previewGeneration)
            }
        }
        return true
    }

    /// Background decoding is independent of pill visibility. The session's engine and
    /// language are frozen before the first audio is forwarded, just like batch dictation.
    private func openBackgroundSession(engine: any TranscriptionEngine, language: String) {
        guard audio.streamsSamples, streamingSession == nil, backgroundSession == nil else { return }
        let inference = beginInference(engine: engine)
        let generation = inference.generation
        backgroundSession = BackgroundTranscriptionSession(
            engine: engine, language: language,
            onFinished: { [weak self] in
                Task { @MainActor [weak self] in
                    self?.inferenceOperationDidFinish(generation)
                }
            }
        )
    }

    private func retireLivePartialPresentation() {
        liveTranscriptionFence.invalidate()
        livePartialTask?.cancel()
        livePartialTask = nil
    }

    private func closeIncrementalSession() {
        retireLivePartialPresentation()
        endLiveTyping()
        audio.streamsSamples = false
        if let session = streamingSession {
            streamingSession = nil
            if session.stream.cancelAndReportInference() {
                replaceActiveInferenceAfterCancellation()
            } else if let inference = activeInference {
                // No native operation owns this engine, so no reload is necessary.
                finishInference(inference)
            }
            return
        }
        guard let session = backgroundSession else { return }
        backgroundSession = nil
        if session.cancel() {
            replaceActiveInferenceAfterCancellation()
        } else if let inference = activeInference {
            // No native operation owns this engine, so no reload is necessary.
            finishInference(inference)
        }
    }

    // MARK: - Live typing
    //
    // Opt-in (Settings → Text Injection → Live Typing). While the user speaks, stable words
    // are typed into the focused field as Backspace + Unicode key events; at stop the
    // authoritative final transcript is reconciled with one minimal edit, and the normal paste
    // does not run. Safety policy (`LiveTypingPolicy`): the session stops writing for good the
    // moment the user presses a key or clicks, another app comes to the front, Secure Event
    // Input turns on, or the start-time focus probe says "password field" / "not a text box".
    // Writes wait while a modifier is held. An interrupted session leaves what it typed and
    // shows the copy pill with the full final transcript; a session that never typed anything
    // falls back to the ordinary paste. Backspace can only ever remove this session's own text
    // (`LiveTypingPlanner` invariant).

    private func beginLiveTypingIfEligible(context: RecordingTranscriptionContext) {
        endLiveTyping()
        guard settings.data.liveTypingEnabled,
              context.autoPasteIntoFocus,
              // A revision rewrites the transcript after stop; typing the raw words first
              // would only flash text that is about to be replaced.
              context.revisionAction == nil,
              let stream = streamingSession,
              let processIdentifier = sessionApp.processIdentifier,
              liveTyper.isAvailable,
              !liveTyper.secureInputEnabled()
        else { return }
        let generation = stream.previewGeneration
        liveTyping = LiveTypingSession(
            generation: generation,
            processIdentifier: processIdentifier,
            inputBaseline: UserInputMonitor.shared.snapshot,
            capitalize: context.preferences.capitalize
        )
        // One Accessibility probe per session, off the main actor; nothing is typed until it
        // answers. The paste path's own delivery-time probe is untouched.
        liveTypingProbeTask = Task { [weak self, liveTyper] in
            let focus = await liveTyper.focusClass(processIdentifier: processIdentifier)
            guard let self, !Task.isCancelled, self.liveTyping?.generation == generation else { return }
            self.liveTyping?.focus = focus
        }
    }

    private func liveTypingDidReceive(_ hypothesis: String, generation: UInt) {
        guard var session = liveTyping, session.generation == generation,
              session.abortReason == nil else { return }
        // The same transcript transforms the final path applies first, so a stable word is
        // typed in its final spelling and the stop-time edit stays small.
        var display = vocabulary.corrector.correct(hypothesis)
        if session.capitalize { display = SentenceCase.capitalizingFirst(display) }
        let proposal = session.planner.propose(partial: display)
        switch LiveTypingPolicy.decide(liveTypingConditions(for: session)) {
        case .abort(let reason):
            session.abortReason = reason
            Self.liveTypingLog.notice("live typing stopped: \(reason.rawValue, privacy: .public)")
        case .hold:
            break
        case .write:
            if let proposal {
                if liveTyper.post(proposal) {
                    session.planner.commit(proposal)
                } else {
                    session.abortReason = .postFailed
                    Self.liveTypingLog.notice("live typing stopped: could not create key events")
                }
            }
        }
        liveTyping = session
    }

    /// Reconciles the field with the authoritative transcript. Nil means live typing wrote
    /// nothing (or removed its own text), so the ordinary delivery path owns this transcript.
    private func finishLiveTyping(finalText: String) async -> LiveTypingDelivery? {
        guard let session = liveTyping else { return nil }
        liveTypingProbeTask?.cancel()
        liveTypingProbeTask = nil
        guard !session.planner.typed.isEmpty else {
            liveTyping = nil
            return nil
        }
        guard session.abortReason == nil else {
            liveTyping = nil
            return .interrupted
        }
        // The stop shortcut usually has a modifier (⌥Space); a Backspace with ⌥ down would
        // delete a word. Normally free: the final decode outlasts the key release.
        _ = await liveTyper.awaitModifierRelease(budget: .milliseconds(600))
        guard !Task.isCancelled else {
            // Escape during finalization: `cancelDictation` could not see this session.
            revertLiveTypingIfSafe()
            liveTyping = nil
            return .interrupted
        }
        liveTyping = nil
        let decision = LiveTypingPolicy.decide(liveTypingConditions(for: session))
        guard decision == .write else {
            Self.liveTypingLog.notice("live typing not finalized: \(String(describing: decision), privacy: .public)")
            return .interrupted
        }
        guard let edit = session.planner.finalEdit(for: finalText) else {
            // The final contains a line break (spoken "new line", the Notes profile). As a key
            // event that is Return, which sends chat messages. Remove the live text and let the
            // ordinary paste deliver the whole transcript instead.
            return liveTyper.post(session.planner.revertEdit) ? nil : .interrupted
        }
        return liveTyper.post(edit) ? .typed : .interrupted
    }

    /// Escape: remove what this session typed, but only while it is provably still ours.
    private func revertLiveTypingIfSafe() {
        guard let session = liveTyping, session.abortReason == nil,
              !session.planner.typed.isEmpty,
              LiveTypingPolicy.decide(liveTypingConditions(for: session)) == .write
        else { return }
        guard liveTyper.post(session.planner.revertEdit) else { return }
        liveTyping?.planner.commit(session.planner.revertEdit)
    }

    private func endLiveTyping() {
        liveTypingProbeTask?.cancel()
        liveTypingProbeTask = nil
        liveTyping = nil
    }

    /// Local calls only (no Accessibility IPC): cheap enough for every hypothesis.
    private func liveTypingConditions(for session: LiveTypingSession) -> LiveTypingConditions {
        LiveTypingConditions(
            userInputSinceStart: UserInputMonitor.shared.hasInput(since: session.inputBaseline),
            frontmostAppUnchanged: liveTyper.frontmostProcessIdentifier() == session.processIdentifier,
            secureInputEnabled: liveTyper.secureInputEnabled(),
            focus: session.focus,
            modifiersHeld: liveTyper.modifiersHeld()
        )
    }

    func cancelDictation() {
        guard state.isActive else { return }
        switch ConversationPolicy.cancel(
            conversationActive: conversation != nil, state: state,
            pendingSegments: conversation?.chain.pendingCount ?? 0
        ) {
        case .discardCurrentAndFinishPending:
            discardConversationSegmentAndFinish()
            return
        case .cancelNow, .ordinary:
            break
        }
        var undoable = undoableRecording()
        // Everything still queued in a conversation is abandoned with the rest; the running
        // inference (if any) is quarantined below exactly as for an ordinary dictation.
        conversation?.chain.cancelAll()
        let recoveryTasksToDiscard = (conversation?.chain.unfinishedSafetyCopies ?? [])
            + [pendingRecoveryTask].compactMap { $0 }
        clearConversation()
        discardDeferredSubmit(deferredSubmitToken)
        transcriptionTask?.cancel()
        isRevising = false
        revertLiveTypingIfSafe()
        if liveTyping?.planner.typed.isEmpty == false { undoable?.request.fieldHoldsLiveText = true }
        closeIncrementalSession()
        replaceActiveInferenceAfterCancellation()
        pendingRecoveryTask = nil
        let discarded = undoable.flatMap(discardKeepingForUndo)
        audio.cancel()
        recordingContext = nil
        rearmAudio()
        setState(.cancelled)
        for task in recoveryTasksToDiscard { discardRecoveryAfterExplicitCancellation(task) }
        discardedRecording = discarded
        presentOutcome(for: discarded == nil ? 0 : PillOffer.undoDiscard.holdSeconds)
    }

    // MARK: - Undo and Try again on the pill

    /// The recording being cancelled, when it is one that Undo is offered for.
    private func undoableRecording() -> (duration: Double, request: DeliveryRequest)? {
        guard let recordingContext else { return nil }
        let recorded = sessionStart.duration(to: .now).components
        let duration = Double(recorded.seconds) + Double(recorded.attoseconds) / 1e18
        guard DiscardedRecordingPolicy.offersUndo(
            state: state, conversationActive: conversation != nil, duration: duration
        ) else { return nil }
        return (duration, DeliveryRequest(recordingContext))
    }

    /// Ends the capture like a stop instead of a cancel, to hold on to what it heard.
    private func discardKeepingForUndo(
        _ recording: (duration: Double, request: DeliveryRequest)
    ) -> DiscardedRecording? {
        let samples = audio.stop()
        var peak: Float = 0
        if !samples.isEmpty { vDSP_maxmgv(samples, 1, &peak, vDSP_Length(samples.count)) }
        guard DiscardedRecordingPolicy.isWorthKeeping(peak: peak) else { return nil }
        return DiscardedRecording(samples: samples, duration: recording.duration,
                                  speechLevel: audio.lastSpeechLevel, request: recording.request)
    }

    /// Schedules the end of an outcome that may carry a `pillOffer`.
    private func presentOutcome(for seconds: Double) {
        pointerPredatesOffer = true
        retryWasOffered = pillOffer == .retryTranscription
        scheduleHide(after: seconds)
    }

    /// The model can come back while its failure is still on the pill. The button then appears by
    /// itself, and gets its full time from there.
    private func refreshRetryOffer() {
        guard failedDictation != nil, pillVisible else { return }
        let isOffered = pillOffer == .retryTranscription
        guard isOffered != retryWasOffered else { return }
        retryWasOffered = isOffered
        // Also when the button goes away: with nothing left to click, the pointer's exit would
        // not restart a countdown it had paused.
        copiedPillHoverPaused = false
        scheduleHide(after: isOffered ? PillOffer.retryTranscription.holdSeconds : FeedbackTiming.errorHoldSeconds)
    }

    /// Undo: from here on it is the dictation it would have been, safety copy first. When no engine
    /// comes back in time the copy stays in History, like any other failure.
    func undoDiscard() {
        guard pillOffer == .undoDiscard, let discarded = discardedRecording else { return }
        let undoneAt = ContinuousClock.now
        hideTask?.cancel()
        idleHideTask?.cancel()
        activeDeliveryRecoveryID = nil
        lastSpeechLevel = discarded.speechLevel
        setState(.transcribing)
        pill.show()
        let recoveryTask = saveRecovery(
            samples: discarded.samples, duration: discarded.duration,
            language: discarded.request.preferences.language, modelID: settings.activeModel.id
        )
        pendingRecoveryTask = recoveryTask
        guard !mediaLibrary.isBusy else {
            // A file or a meeting took the engine in these few seconds.
            finishWithSavedRecovery(recoveryTask, message: "Transcription did not finish",
                                    failure: .transcription, request: discarded.request)
            return
        }
        let job = redeliveryJob(discarded.request, samples: discarded.samples, duration: discarded.duration,
                                requestedAt: undoneAt, recoveryTask: recoveryTask)
        transcriptionTask = Task { [weak self] in await self?.deliverTranscription(job) }
    }

    /// Try again on the failure pill. The user is still in the app they dictated into, so the text
    /// goes there; History's Retry copies it instead.
    func retryFailedDictation() {
        guard pillOffer == .retryTranscription, let failed = failedDictation else { return }
        retryRecovery(failed.recovery, destination: .focusedField(failed.request))
    }

    /// The same delivery as a dictation, on the engine that is ready now: vocabulary, spoken
    /// formatting and the app's format, the focus checks, and a recording that is deleted only
    /// once the text is known to have landed.
    private func redeliveryJob(_ request: DeliveryRequest, samples: [Float], duration: Double,
                               requestedAt: ContinuousClock.Instant,
                               recoveryTask: Task<UUID?, Never>) -> DeliveryJob {
        let pastes = settings.data.autoPasteIntoFocus && !request.fieldHoldsLiveText
        return DeliveryJob(
            role: .dictation,
            context: RecordingTranscriptionContext(
                engine: transcriber,
                applicationBundleID: request.applicationBundleID,
                writingRule: request.writingRule,
                revisionAction: request.revisionAction,
                fieldHoldsLiveText: request.fieldHoldsLiveText,
                preferences: request.preferences,
                modelID: settings.activeModel.id,
                // Makes `engineForDelivery` look for an engine, and wait for one being rebuilt.
                modelWasReadyAtStart: false,
                autoPasteIntoFocus: pastes,
                transcriptionMode: .batch
            ),
            samples: samples, duration: duration, stopTime: requestedAt,
            shouldAutoPaste: pastes, submitToken: nil,
            recoveryTask: recoveryTask, backgroundSession: nil, streamingSession: nil,
            recordingInference: nil, stageTiming: nil
        )
    }

    // MARK: - Paste Last Dictation

    var latestTranscript: String {
        PasteLastPolicy.text(lastTranscript: lastTranscript, history: history.entries)
    }

    /// nil when the shortcut is off or collides with another one.
    var pasteLastShortcut: Shortcut? {
        let d = settings.data
        return PasteLastPolicy.effectiveShortcut(d.pasteLastShortcut, dictation: d.dictationShortcut,
                                                 cancel: d.cancelShortcut, conversation: d.conversationShortcut)
    }

    /// Set from the request until the keys are posted.
    @ObservationIgnored private var pasteLastTask: Task<Void, Never>?

    /// The menu item and its shortcut: the last text once more, into whatever has focus now, with
    /// the same focus and password checks and clipboard restore as a dictation. It pastes also when
    /// automatic insertion is off, because here the user asked for it. Not a new dictation: nothing
    /// is added to History or to the statistics.
    func pasteLastDictation() {
        let text = latestTranscript
        guard !isTerminating, pasteLastTask == nil,
              PasteLastPolicy.isAvailable(state: state, text: text) else { return }
        // The pill's cards show `lastTranscript`; after a relaunch the text came from History.
        if lastTranscript != text { lastTranscript = text }
        // Every new session replaces it, so a result that arrives late leaves that session's pill alone.
        let token = UUID()
        activeDeliveryRecoveryID = token
        pasteLastTask = Task { [weak self] in
            guard let self else { return }
            let delivery = await self.injector.injectDelivery(text, textIsPreprocessed: true)
            self.pasteLastTask = nil
            guard self.activeDeliveryRecoveryID == token else { return }
            switch delivery.initialResult {
            case .pasteUnverified:
                self.presentPasteLast(.pastedUnverified, reveals: true)
            case .copiedToClipboard, .secureFieldBlocked:
                self.presentPasteLast(.copiedToClipboard, reveals: true)
            case .clipboardWriteFailed:
                guard self.pillOffer != .undoDiscard else { return }
                self.setState(.error(String(localized: "Copy failed — transcript remains in History", comment: "Pill error")))
                self.pill.show()
                self.scheduleHide(after: FeedbackTiming.errorHoldSeconds)
            case .cancelled:
                return
            }
            guard let outcome = await delivery.verificationOutcome(),
                  self.activeDeliveryRecoveryID == token,
                  let refined = AppFeedbackPresentation.successAfterPostedInputVerification(outcome)
            else { return }
            let presentation = PasteLastPolicy.latePresentation(state: self.state, refined: refined)
            guard presentation != .ignore else { return }
            self.presentPasteLast(refined, reveals: presentation == .reopen)
        }
    }

    private func presentPasteLast(_ kind: DictationState.SuccessKind, reveals: Bool) {
        guard PasteLastPolicy.takesPill(from: pillOffer, writingVisible: pillWritingVisible, for: kind) else { return }
        idleHideTask?.cancel()
        collapseTask?.cancel()
        pillExpanded = false
        if pillWritingVisible {
            pillWritingVisible = false
            pillWritingExpanded = false
            pillRefinement.clear()
        }
        showSuccess(kind)
        if reveals { pill.show() }
    }

    /// Toggle the idle pill's Dynamic-Island menu (Play / Quit). Only meaningful when idle.
    func togglePillMenu() {
        guard case .idle = state else { return }
        pillExpanded.toggle()
        syncCancelClaim()
        if pillExpanded {
            idleHideTask?.cancel()
            pill.show()
            collapseTask?.cancel()
            collapseTask = Task { [weak self] in
                // No Record/Quit tap within 2.5s → animate back to the normal pill.
                try? await Task.sleep(for: .seconds(2.5))
                guard let self, !Task.isCancelled else { return }
                self.collapsePillMenu()
            }
        } else {
            collapseTask?.cancel()
            armIdleHide()
        }
    }

    func collapsePillMenu() {
        collapseTask?.cancel()
        pillExpanded = false
        syncCancelClaim()
        armIdleHide()
    }

    /// Point at where the app lives. Called when onboarding finishes.
    func revealInMenuBar() {
        menuBar.revealMenu()
    }

    func setSettingsForeground(_ active: Bool) { pill.setSettingsForeground(active) }

    func openSettings() {
        collapsePillMenu()
        NSApp.activate(ignoringOtherApps: true)
        presentSettings?()
    }

    func quit() { NSApp.terminate(nil) }

    /// AppKit can keep the process alive while settings/history flush. Unregister the global
    /// shortcuts before that wait so a quitting Dictari never keeps a combination from other apps.
    func beginTermination() {
        guard !isTerminating else { return }
        isTerminating = true
        discardedRecording = nil
        pasteLastTask?.cancel()
        hideTask?.cancel()
        idleHideTask?.cancel()
        collapseTask?.cancel()
        hotkey.stop()
        hotkeyArmed = false
        pill.hide(force: true)
        syncLocalMCPServer()
    }

    /// Quitting while listening used to drop the recording on the floor (25 Sep 2026: a long
    /// dictation lost to a quit). Stop it normally so it is transcribed, recorded in History
    /// and copied, then let termination continue. Bounded so a stuck model cannot block quit.
    func finishDictationForTermination() async {
        if case .listening = state { stopDictation() }
        guard let task = transcriptionTask else { return }
        guard await !BoundedWait.finishes(task, within: .seconds(20)) else { return }
        // The words are not in History yet, so the audio on disk is the only copy of them.
        let safetyCopies = (conversation?.chain.unfinishedSafetyCopies ?? [])
            + [pendingRecoveryTask].compactMap { $0 }
        for copy in safetyCopies { _ = await BoundedWait.finishes(copy, within: .seconds(2)) }
    }

    /// A failed persistence flush keeps the app open; restore services only after the user elects
    /// to stay, never during the termination attempt itself.
    func cancelTermination() {
        guard isTerminating else { return }
        isTerminating = false
        ensureHotkey()
        pill.refresh()
        // Quitting took Undo away and stopped its countdown, and the pill's menu opens only at rest.
        if state == .cancelled { scheduleHide(after: 0) }
        syncLocalMCPServer()
    }

    // MARK: - Helpers

    /// False when the pasteboard rejected the text: the caller must not lose it.
    private func writeClipboard(_ text: String) -> Bool {
        injector.copyToClipboard(text)
    }

    /// Close one generation-owned Return window without submitting. Calling this from a stale
    /// task is harmless: both the hotkey gate and the local token comparison reject it.
    private func discardDeferredSubmit(_ token: DeferredSubmitToken?) {
        guard let token else { return }
        hotkey.closeDeferredSubmitWindow(token)
        if deferredSubmitToken == token { deferredSubmitToken = nil }
    }

    /// Consume at most one Return pressed while transcription was pending. Synthetic input is
    /// emitted only after paste/type events were posted; clipboard-only fallbacks discard it.
    @discardableResult
    private func completeDeferredSubmit(
        _ token: DeferredSubmitToken?,
        inputWasPosted: Bool
    ) -> DeferredSubmitCompletion {
        guard let token else { return .noRequest }
        let completion = hotkey.completeDeferredSubmitWindow(
            token,
            inputWasPosted: inputWasPosted,
            replay: { [injector] keyCode in injector.synthesizeSubmitKey(keyCode) }
        )
        if deferredSubmitToken == token { deferredSubmitToken = nil }
        return completion
    }

    private func appendLevel(_ level: Float) {
        levels.append(level)
    }

    /// A bounded support snapshot with no transcript, clipboard or focused-app data.
    func diagnosticsSnapshot() -> LocalDiagnosticsSnapshot {
        LocalDiagnosticsSnapshot(
            distributionChannel: "Direct",
            appVersion: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
                ?? "unknown",
            buildNumber: Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String
                ?? "unknown",
            automaticInsertionSupported: true,
            automaticInsertionEnabled: settings.data.autoPasteIntoFocus,
            accessibilityGranted: permissions.accessibility,
            microphoneGranted: permissions.microphone,
            hotkeyArmed: hotkeyArmed,
            modelState: diagnosticModelState,
            modelIdentifier: settings.activeModel.id,
            injectionMethod: permissions.accessibility
                ? settings.data.injectionMethod.rawValue
                : "clipboard",
            realtimeTranscriptionEnabled: settings.data.realtimeTranscriptionEnabled ?? false
        )
    }

    private var diagnosticModelState: String {
        switch modelState {
        case .idle: "idle"
        case .loading: "loading"
        case .ready: "ready"
        case .failed: "failed"
        }
    }

    private func recordOperationalDiagnostic(_ diagnosticState: LocalOperationalDiagnosticState) {
        let event = LocalOperationalDiagnosticEvent(
            recordedAt: Date(),
            state: diagnosticState,
            snapshot: diagnosticsSnapshot()
        )
        let diagnostics = diagnostics
        Task.detached(priority: .utility) {
            _ = try? await diagnostics.record(event)
        }
    }

    private func operationalDiagnosticState(
        for state: DictationState
    ) -> LocalOperationalDiagnosticState {
        switch state {
        case .idle: .idle
        case .listening: .listening
        case .transcribing: .transcribing
        case .success(.inserted): .inserted
        case .success(.pastedUnverified): .pastedUnverified
        case .success(.submitFailed): .submitFailed
        case .success(.copiedToClipboard): .copiedToClipboard
        case .error: .error
        case .cancelled: .cancelled
        }
    }

    private func setState(_ new: DictationState) {
        scheduledTransitionGate.invalidate()
        if new != state || !new.isTranscriptCardCandidate { copiedPillHoverPaused = false }
        // Both belong to the outcome that is leaving; whoever sets the next one adds its own after
        // this. It is also what releases a discarded recording, whichever way its pill ends.
        if discardedRecording != nil { discardedRecording = nil }
        if failedDictation != nil { failedDictation = nil }
        if inputIsSilent { inputIsSilent = false }
        if new != state || new != .success(.copiedToClipboard) {
            transcriptExpanded = false
        }
        if case .success = new { } else {
            pillWritingVisible = false
            pillWritingExpanded = false
            pillRefinement.clear()
        }
        let previous = state
        state = new
        if new != previous {
            recordOperationalDiagnostic(operationalDiagnosticState(for: new))
        }
        // A conversation's stop press delivers no transcript of its own to submit after, and
        // each pause is not a stop the user made: no Return reservation while one runs.
        hotkey.setDeferredSubmitOnStopEnabled(
            settings.data.autoPasteIntoFocus && new == .listening && conversation == nil
        )
        syncCancelClaim()
        modelLifecycleDidChange()
    }

    private func showSuccess(_ kind: DictationState.SuccessKind) {
        setState(.success(kind))
        if pillWritingVisible {
            if kind == .inserted { pillWritingStatus = Self.writingStatusInserted }
        } else {
            scheduleHide(after: insertedTranscriptVisible
                ? InsertedTranscriptPolicy.holdSeconds
                : SuccessFeedbackTiming.hideDelay(for: kind))
        }
    }

    /// Escape means "stop what the pill is doing": cancel a dictation, dismiss the copied
    /// transcript, or fold the idle menu. The key is registered only while one of these applies.
    private func handleCancelShortcut() {
        switch CancelShortcutPolicy.target(state: state, idleMenuExpanded: pillExpanded) {
        case .cancelDictation: cancelDictation()
        case .dismissCopiedPill: dismissCopiedPill()
        case .collapseIdleMenu: collapsePillMenu()
        case .none: break
        }
    }

    /// The copied pill's ✕ and Escape. Hides immediately through the normal exit path.
    func dismissCopiedPill() {
        guard transcriptCardVisible else { return }
        copiedPillHoverPaused = false
        pillRefinement.cancel()
        scheduleHide(after: 0)
    }

    /// Hiding resets hover without touching the auto-hide, which `pillPointerDidChange` would re-arm.
    func clearPillPointer() {
        if pillPointerInside { pillPointerInside = false }
        // Undo is the exception. Hidden while hovered, it would never see the pointer leave, and the
        // discarded recording would stay in memory with no pill to show for it.
        if copiedPillHoverPaused, discardedRecording != nil {
            copiedPillHoverPaused = false
            scheduleHide(after: 0)
        }
    }

    /// Reported by PillController when the pointer crosses the drawn pill's edge. Hovering the
    /// copied pill pauses its auto-hide so Copy/Expand/Close stay reachable; leaving re-arms it.
    /// Undo and Try again hold the same way.
    func pillPointerDidChange(inside: Bool) {
        if pillPointerInside != inside { pillPointerInside = inside }
        // The controller reports after every state change, so a pointer that is elsewhere clears it.
        if !inside { pointerPredatesOffer = false }
        let offer = pillOffer
        switch TranscriptPillPolicy.hoverAction(
            hasControls: transcriptCardVisible || offer != nil,
            writingVisible: pillWritingVisible,
            pointerInside: inside,
            pausedByHover: copiedPillHoverPaused,
            pointerWasAlreadyThere: offer != nil && pointerPredatesOffer
        ) {
        case .pause:
            copiedPillHoverPaused = true
            hideTask?.cancel()
        case .resume:
            copiedPillHoverPaused = false
            scheduleHide(after: pointerHoldSeconds())
        case .none:
            break
        }
    }

    /// The cancel shortcut is registered only while there is something to cancel — it
    /// defaults to a bare Escape, and holding that claim permanently would remove Escape
    /// from every other application on the machine. See `HotkeyManager.setDictating`.
    private func syncCancelClaim() {
        do {
            try hotkey.setDictating(CancelShortcutPolicy.claimsShortcut(
                state: state, idleMenuExpanded: pillExpanded
            ))
            if hotkeyArmed { hotkeyIssue = nil }
        } catch {
            hotkeyIssue = error.localizedDescription
        }
    }

    /// Called by PillController so the content and the window animate as one.
    func setPillVisible(_ visible: Bool) {
        guard pillVisible != visible else { return }
        pillVisible = visible
    }

    func deleteHistoryEntry(_ entry: HistoryEntry) {
        if PasteLastPolicy.forgets(lastTranscript: lastTranscript, deleting: entry, history: history.entries) {
            lastTranscript = ""
            lastTranscriptUncertainty = nil
        }
        history.delete(entry)
    }

    func clearTranscriptionHistory() {
        history.clear()
        lastTranscript = ""
        lastTranscriptUncertainty = nil
        // An explicit clear also retires the transient copy. Do not cancel an active recording
        // or transcription; its new result can populate the next entry when it finishes.
        if case .success = state {
            setState(.idle)
            scheduleHide(after: 0)
        }
    }

    /// The fallback already owns a clipboard copy, but an explicit repeat action gives the user
    /// visible certainty and also recovers from another app replacing the pasteboard meanwhile.
    func copyLastTranscriptFromPill() {
        guard transcriptCardVisible, !lastTranscript.isEmpty else { return }
        guard writeClipboard(lastTranscript) else {
            setState(.error(String(localized: "Copy failed — transcript remains in History", comment: "Pill error")))
            pill.show()
            scheduleHide(after: FeedbackTiming.errorHoldSeconds)
            return
        }
        // The click itself happens under the pointer; keep the hover pause rather than
        // starting a countdown the user is still inside.
        guard !copiedPillHoverPaused else { return }
        scheduleHide(after: pointerHoldSeconds())
    }

    /// The conversation card's Copy: the whole conversation's unpasted text, not one segment.
    func copyConversationTranscript() {
        guard conversationActive, !conversationCopiedTranscript.isEmpty else { return }
        copyConversation(conversationCopiedTranscript)
    }

    private func copyConversation(_ text: String) {
        conversationCopyRefusedAt = writeClipboard(text) ? nil : injector.pasteboard.changeCount
    }

    func toggleTranscriptExpansion() {
        guard transcriptCardVisible,
              TranscriptPillPolicy.canExpand(lastTranscript) else { return }
        transcriptExpanded.toggle()
        guard !copiedPillHoverPaused else { return }
        scheduleHide(after: pointerHoldSeconds())
    }

    private func scheduleHide(after delay: Double) {
        hideTask?.cancel()
        let transitionToken = scheduledTransitionGate.token
        hideTask = Task { [weak self] in
            if delay > 0 { try? await Task.sleep(for: .seconds(delay)) }
            guard let self, !Task.isCancelled,
                  self.scheduledTransitionGate.isCurrent(transitionToken) else { return }
            if self.settings.data.alwaysShowPill {
                self.setState(.idle)
                self.armIdleHide()
            } else {
                // Fade the current presentation, then retire its state. Removing the card
                // first left an empty host, making the window's exit animation invisible.
                self.pill.hide()
                do { try await Task.sleep(for: .milliseconds(Int(Motion.pillExitMilliseconds))) }
                catch { return }
                guard !Task.isCancelled,
                      self.scheduledTransitionGate.isCurrent(transitionToken) else { return }
                self.setState(.idle)
            }
        }
    }

    /// Auto-hide the (idle) pill after 10s of inactivity so it never lingers.
    private func armIdleHide() {
        idleHideTask?.cancel()
        guard hotkeyArmed else { return }
        idleHideTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(10))
            guard let self, !Task.isCancelled, case .idle = self.state else { return }
            self.pill.hide(force: true)
        }
    }

    /// Rebuild the audio graph after a session so the next start is as cheap as the first.
    private func rearmAudio() {
        audio.prearm()
    }

    /// - Parameter retried: when the recording was spoken, if this is its Try again. The entry then
    ///   takes that date, and another failure adds none: the first one is already listed.
    private func record(text: String, duration: Double, latency: Int, tag: String?, language: String? = nil,
                        uncertainSpans: [UncertainSpan]? = nil, retryOf retried: Date? = nil) {
        if retried != nil, text.isEmpty { return }
        let words = text.split(whereSeparator: \.isWhitespace).count
        var language = language ?? settings.data.defaultLanguage
        // Record what was actually spoken, not the literal "auto": without it, drift towards
        // the wrong language could not even be measured from History.
        if SpokenLanguages.isAuto(language), !text.isEmpty,
           let detected = SpokenLanguages.detected(in: text, among: settings.data.effectiveSpokenLanguages) {
            language = detected
        }
        let entry = HistoryEntry(date: retried ?? Date(), text: text, durationSeconds: duration,
                                 wordCount: words, latencyMs: latency,
                                 appName: sessionApp.name, appBundleID: sessionApp.bundleID,
                                 language: language, tag: tag,
                                 speechLevel: lastSpeechLevel, uncertainSpans: uncertainSpans,
                                 storedAt: retried == nil ? nil : Date())
        history.add(entry)
        history.purge(retentionMinutes: settings.data.effectiveRetention.minutes)
    }

    /// "Keep History" for an app that stays open for days: `HistoryRetentionTimer` calls this.
    private func applyHistoryRetention() {
        history.purge(retentionMinutes: settings.data.effectiveRetention.minutes)
        pruneRecoveries()
    }

    /// The user changed "Keep History".
    func historyRetentionDidChange() {
        applyHistoryRetention()
        historyRetentionTimer.start(retentionMinutes: settings.data.effectiveRetention.minutes)
    }

    // MARK: - Conversation mode
    //
    // One shortcut press starts capture with auto-stop on silence forced on. Each pause hands the
    // finished segment to `deliverTranscription` (the same path as an ordinary stop: vocabulary,
    // spoken formatting, paste, History, recovery) and capture simply continues — the audio
    // engine is never stopped between turns, so nothing said right after a pause is lost and the
    // next turn costs no start-up time. Segments are delivered strictly in speaking order through
    // `OrderedSegmentChain`. The state stays `.listening` for the whole conversation; the next
    // press of any Dictari shortcut (or the pill's finish button) ends it, Escape discards the
    // turn in progress. Decisions are in `ConversationPolicy`.

    private func handleConversationShortcut() {
        switch ConversationPolicy.activation(.conversationShortcut, state: state,
                                             conversationActive: conversation != nil) {
        case .startConversation: startDictation(conversation: true)
        case .endConversation: endConversation()
        case .stopDictation: stopDictation()
        case .ordinary, .ignore: break
        }
    }

    private func handleAutoStop() {
        switch ConversationPolicy.autoStop(conversationActive: conversation != nil, state: state,
                                           captureContinues: audio.canCutSegment) {
        case .ordinary:
            // Not after a microphone change, where dictating again at once is the natural move.
            if settings.data.vadEnabled, audio.canCutSegment { silenceStopAt = .now }
            stopDictation()
        case .deliverSegmentAndContinue: cutConversationSegment()
        case .endConversation: endConversation()
        }
    }

    /// A pause: hand over what was said and keep listening. Deliberately does no work beyond
    /// the cut itself and scheduling the segment, so capture of the next turn is never delayed.
    private func cutConversationSegment() {
        guard var session = conversation, state == .listening, let context = recordingContext else { return }
        let cutTime = ContinuousClock.now
        let samples = audio.cutSegment()
        lastSpeechLevel = audio.lastSpeechLevel
        let segmentStart = session.segmentStart
        let index = session.nextSegmentIndex
        session.segmentStart = cutTime
        session.nextSegmentIndex += 1
        conversation = session
        enqueueConversationSegment(samples: samples, from: segmentStart, to: cutTime,
                                   index: index, context: context, session: session)
        // The user may have moved to another app between turns. Ask a Chromium/Electron app for
        // its accessibility tree now, as recording start does, so the next turn's delivery-time
        // focus check sees a real text box. After the enqueue: it never delays this cut.
        if context.autoPasteIntoFocus { injector.prepareForDictation() }
    }

    /// The next shortcut press (or the finish button): deliver the turn in progress, play the
    /// stop cue once, and present the conversation's outcome after its last segment.
    private func endConversation() {
        guard var session = conversation, state == .listening else { return }
        let context = recordingContext
        recordingContext = nil
        // An armed Return window cannot belong to any delivery here (see `setState`).
        if let stale = hotkey.claimDeferredSubmitWindow(openIfMissing: false) {
            hotkey.closeDeferredSubmitWindow(stale)
        }
        let stopTime = ContinuousClock.now
        let samples = audio.stop()
        lastSpeechLevel = audio.lastSpeechLevel
        closeIncrementalSession()
        // As in `stopDictation`: rebuild the graph on a later turn, off the stop→inject path.
        Task { self.rearmAudio() }
        playStopSound()
        let index = session.nextSegmentIndex
        session.nextSegmentIndex += 1
        conversation = session
        if let context {
            enqueueConversationSegment(samples: samples, from: session.segmentStart, to: stopTime,
                                       index: index, context: context, session: session)
        }
        finishConversationAfterPendingSegments(session)
    }

    /// Escape while a conversation listens: the turn in progress is discarded; turns that already
    /// reached their pause are the user's finished words and still land.
    private func discardConversationSegmentAndFinish() {
        guard let session = conversation else { return }
        recordingContext = nil
        if let stale = hotkey.claimDeferredSubmitWindow(openIfMissing: false) {
            hotkey.closeDeferredSubmitWindow(stale)
        }
        audio.cancel()
        closeIncrementalSession()
        rearmAudio()
        finishConversationAfterPendingSegments(session)
    }

    private func finishConversationAfterPendingSegments(_ session: ConversationSession) {
        guard session.chain.pendingCount > 0 else {
            presentConversationEnd(session.id)
            return
        }
        // Capture is over; the pill shows the remaining turns being delivered, and the busy
        // state keeps a new dictation from overlapping them on the engine.
        setState(.transcribing)
        let id = session.id
        transcriptionTask = session.chain.enqueue { [weak self] in
            guard !Task.isCancelled else { return }
            self?.presentConversationEnd(id)
        }
    }

    private func enqueueConversationSegment(
        samples: [Float],
        from start: ContinuousClock.Instant,
        to stop: ContinuousClock.Instant,
        index: Int,
        context: RecordingTranscriptionContext,
        session: ConversationSession
    ) {
        let recorded = start.duration(to: stop).components
        let duration = Double(recorded.seconds) + Double(recorded.attoseconds) / 1e18
        var maxAmp: Float = 0
        if !samples.isEmpty {
            vDSP_maxmgv(samples, 1, &maxAmp, vDSP_Length(samples.count))
        }
        let filter = settings.data.proximityFilter ?? .off
        guard ConversationPolicy.segmentDisposition(
            duration: duration, peak: maxAmp, speechLevel: lastSpeechLevel,
            minimumSpeechLevel: filter.minimumSpeechLevel,
            sampleCount: samples.count, minimumSamples: context.engine.minimumSamples
        ) == .transcribe else { return }

        // Same safety copy as an ordinary stop, started now so it overlaps the wait for
        // earlier segments rather than the inference.
        let recoveryTask = saveRecovery(samples: samples, duration: duration,
                                        language: context.language, modelID: context.modelID)
        let job = DeliveryJob(
            role: .conversationSegment(conversationID: session.id, index: index),
            context: context, samples: samples, duration: duration, stopTime: stop,
            shouldAutoPaste: context.autoPasteIntoFocus && !isTerminating,
            submitToken: nil, recoveryTask: recoveryTask,
            backgroundSession: nil, streamingSession: nil, recordingInference: nil,
            stageTiming: nil
        )
        transcriptionTask = session.chain.enqueue(safetyCopy: recoveryTask) { [weak self] in
            await self?.deliverTranscription(job)
        }
    }

    private func conversationSegmentFinished(_ segment: (conversationID: UUID, index: Int),
                                             result: ConversationSegmentResult) {
        guard var session = conversation, session.id == segment.conversationID else { return }
        session.outcome.record(result, index: segment.index)
        conversation = session
        if case .delivered(.copiedToClipboard, _) = result { publishConversationTranscript() }
    }

    /// A posted paste that AX later proved did not land.
    private func conversationSegmentDidNotLand(_ segment: (conversationID: UUID, index: Int),
                                               text: String) {
        guard var session = conversation, session.id == segment.conversationID else {
            // The conversation already ended and presented: behave like an ordinary late failed
            // paste, reopening the pill with Copy unless something newer owns it.
            switch state {
            case .success(.pastedUnverified), .success(.inserted), .idle: break
            default: return
            }
            lastTranscript = text
            lastTranscriptUncertainty = nil
            pill.show()
            guard writeClipboard(text) else {
                setState(.error(String(localized: "Copy failed — transcript saved in History", comment: "Pill error")))
                scheduleHide(after: FeedbackTiming.errorHoldSeconds)
                return
            }
            showSuccess(.copiedToClipboard)
            return
        }
        session.outcome.recordFailedLanding(text, index: segment.index)
        conversation = session
        publishConversationTranscript()
    }

    /// Keeps the clipboard holding the whole unpasted conversation, not only its latest turn,
    /// and grows the pill card with it.
    private func publishConversationTranscript() {
        // Line breaks alone are nothing to show or copy.
        guard let session = conversation, session.outcome.copiedTranscript.hasWords else { return }
        let text = session.outcome.copiedTranscript.text
        guard text != conversationCopiedTranscript else { return }
        conversationCopiedTranscript = text
        lastTranscript = text
        lastTranscriptUncertainty = nil
        copyConversation(text)
    }

    private func conversationSegmentFailed(_ segment: (conversationID: UUID, index: Int),
                                           recoveryTask: Task<UUID?, Never>,
                                           message: String, shown: String? = nil, endsConversation: Bool) {
        // The retryable copy is kept and labelled, as `finishWithSavedRecovery` does, but the
        // listening state is left alone: the conversation reports failures once, at its end.
        Task { @MainActor [weak self] in
            guard let id = await recoveryTask.value else { return }
            let recovery = await Self.updateRecovery(
                id, state: .transcriptionFailed, description: message, transcript: nil
            )
            guard let self else { return }
            if let recovery { self.upsertRecovery(recovery) } else { self.refreshRecoveries() }
        }
        guard var session = conversation, session.id == segment.conversationID else { return }
        session.outcome.record(.failed(shown ?? DictationRecovery.localizedFailureDescription(message)),
                               index: segment.index)
        if endsConversation { session.engineRetired = true }
        conversation = session
        if endsConversation, state == .listening { endConversation() }
    }

    private func presentConversationEnd(_ id: UUID) {
        guard let session = conversation, session.id == id else { return }
        let copyRefusedAt = conversationCopyRefusedAt
        clearConversation()
        switch ConversationPolicy.endPresentation(session.outcome) {
        case .copied(let text):
            lastTranscript = text
            lastTranscriptUncertainty = nil
            // Try once more, unless the user has copied something else since.
            if let copyRefusedAt,
               injector.pasteboard.changeCount != copyRefusedAt || !writeClipboard(text) {
                setState(.error(String(localized: "Copy failed — transcript saved in History", comment: "Pill error")))
                scheduleHide(after: FeedbackTiming.errorHoldSeconds)
                return
            }
            showSuccess(.copiedToClipboard)
            // Open where the conversation card left off: a long transcript stays expanded,
            // with the expanded hold, instead of collapsing to its first line.
            if TranscriptPillPolicy.canExpand(text) {
                transcriptExpanded = true
                scheduleHide(after: TranscriptPillPolicy.holdSeconds(transcriptExpanded: true))
            }
        case .success(let kind):
            showSuccess(kind)
        case .error(let message):
            setState(.error(message))
            scheduleHide(after: FeedbackTiming.errorHoldSeconds)
        case .quiet:
            setState(.idle)
            scheduleHide(after: 0)
        }
    }

    private func clearConversation() {
        conversation = nil
        conversationActive = false
        conversationCopiedTranscript = ""
        conversationCopyRefusedAt = nil
    }

    // MARK: - The engine for a finished recording

    /// Long enough for a load from disk or a rebuild; the pill shows "transcribing" meanwhile.
    private static let engineWaitLimit: Duration = .seconds(20)
    private static let revisionSlotWaitLimit: Duration = .seconds(5)

    /// The active engine may take an utterance right now. `transcribe` before the end of the
    /// warm-up would break the invariant that makes `WhisperKitEngine`'s `nonisolated(unsafe)`
    /// pipe sound, so a new engine counts only once `modelState` says so.
    private var currentEngineIsReady: Bool {
        modelState == .ready && activeInference == nil && quarantinedInferenceGeneration == nil
            && !quarantineReplacementGate.replacementRequired && quarantineRebuildTask == nil
    }

    /// Some task will make an engine ready within seconds. The steps hand over to one another, so
    /// each has to be named: a cancelled call still returning, the rebuild that follows it, a
    /// candidate waiting to be activated, a load from disk. A download can take minutes and holds
    /// up all the others.
    private var engineIsBeingPrepared: Bool {
        if modelPreparationTask != nil { return modelPreparationIsQuickLoad }
        return quarantinedInferenceGeneration != nil || quarantineReplacementGate.replacementRequired
            || quarantineRebuildTask != nil || preparedModelActivation != nil
            || modelPreparationLease.state == .dispatching
    }

    private func stopEngineDecision(for context: RecordingTranscriptionContext) -> StopEngineDecision {
        StopEngineDecision.resolve(
            wasReadyAtStart: context.modelWasReadyAtStart,
            currentEngineIsReady: currentEngineIsReady,
            engineIsBeingPrepared: engineIsBeingPrepared
        )
    }

    /// Why there is no model, when loading it failed. Telling the user to wait would be false.
    private var modelFailureReason: String? {
        if case .failed(let reason) = modelState { return reason }
        return nil
    }

    /// The engine a finished recording is decoded with, or nil when there is none. Returns at once
    /// for a recording that began on a ready engine. `conversationID` is nil for a dictation.
    private func engineForDelivery(
        of context: RecordingTranscriptionContext, conversationID: UUID?
    ) async -> (any TranscriptionEngine)? {
        if let conversationID {
            // Checked when a segment's turn in the chain comes, not when it was captured: an
            // earlier one may have timed out and quarantined the engine meanwhile.
            guard let session = conversation, session.id == conversationID, !session.engineRetired else { return nil }
        }
        guard !context.modelWasReadyAtStart else {
            // A segment waited behind earlier ones: its engine must still be the healthy, idle,
            // current one. A quarantined engine is never handed another utterance.
            guard conversationID != nil else { return context.engine }
            return activeInference == nil && quarantinedInferenceGeneration == nil
                && Self.engineID(transcriber) == Self.engineID(context.engine) ? context.engine : nil
        }
        _ = await BoundedWait.until(within: Self.engineWaitLimit) { self.stopEngineDecision(for: context) != .wait }
        return stopEngineDecision(for: context) == .currentEngine ? transcriber : nil
    }

    // MARK: - Inference isolation

    private static func engineID(_ engine: any TranscriptionEngine) -> ObjectIdentifier {
        ObjectIdentifier(engine)
    }

    private func beginInference(engine: (any TranscriptionEngine)? = nil) -> ActiveInference {
        nextInferenceGeneration &+= 1
        let active = ActiveInference(engine: engine ?? transcriber,
                                     generation: nextInferenceGeneration)
        activeInference = active
        return active
    }

    /// Returns false for an orphaned callback after cancellation, timeout or model replacement.
    @discardableResult
    private func finishInference(_ inference: ActiveInference) -> Bool {
        guard let activeInference,
              activeInference.generation == inference.generation,
              Self.engineID(activeInference.engine) == Self.engineID(inference.engine)
        else { return false }
        self.activeInference = nil
        finalizedInferenceGeneration = max(finalizedInferenceGeneration, inference.generation)
        finishedInferenceOperations.remove(inference.generation)
        modelLifecycleDidChange()
        return true
    }

    private func replaceActiveInferenceAfterCancellation() {
        guard let activeInference else { return }
        quarantineInference(activeInference)
    }

    @discardableResult
    private func replaceTimedOutInference(_ inference: ActiveInference) -> Bool {
        guard let activeInference,
              activeInference.generation == inference.generation,
              Self.engineID(activeInference.engine) == Self.engineID(inference.engine)
        else { return false }
        quarantineInference(inference)
        return true
    }

    /// A native backend can ignore Swift cancellation. Keep at most one such call alive and do
    /// not allocate/warm another model until the operation's detached task really returns.
    private func quarantineInference(_ inference: ActiveInference) {
        activeInference = nil
        if finishedInferenceOperations.remove(inference.generation) != nil {
            finalizedInferenceGeneration = max(finalizedInferenceGeneration, inference.generation)
            rebuildEngineAfterQuarantine()
            return
        }
        quarantinedInferenceGeneration = inference.generation
        modelState = .failed(String(localized: "Transcription engine is finishing cancelled work",
                                    comment: "Status while a cancelled transcription is still running"))
    }

    /// Called by the detached native-operation task, not by the deadline race. A callback may
    /// arrive just before the timeout handler, so remember that ordering and let quarantine
    /// consume it synchronously instead of getting stuck in a false busy state.
    private func inferenceOperationDidFinish(_ generation: UInt) {
        guard generation > finalizedInferenceGeneration else { return }
        if quarantinedInferenceGeneration == generation {
            quarantinedInferenceGeneration = nil
            finalizedInferenceGeneration = generation
            rebuildEngineAfterQuarantine()
        } else {
            finishedInferenceOperations.insert(generation)
        }
    }

    private func rebuildEngineAfterQuarantine() {
        // Arm the obligation before draining: a synchronous candidate commit clears it, while an
        // in-flight preparation keeps it latched without starting a competing warm-up.
        _ = quarantineReplacementGate.quarantineReleased()
        modelLifecycleDidChange()
    }

    private func performQuarantineReplacement(_ command: QuarantineModelReplacementGate.Command) {
        guard command == .rebuildActive else { return }
        // Never reuse an engine after cancellation/timeout: a native decoder may have left
        // mutable state half-finished. Rebuild only now, after its operation released PCM/model.
        let descriptor = settings.activeModel
        let replacement = Self.makeEngine(for: descriptor)
        transcriber = replacement
        // In the same turn as the swap: the new engine is cold until its warm-up has finished.
        modelState = .loading(nil)
        quarantineRebuildTask = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.warmModel(replacement)
            self.quarantineRebuildTask = nil
            self.modelLifecycleDidChange()
        }
    }

    private static func isTimeout(_ error: Error) -> Bool {
        guard let error = error as? TranscriptionError else { return false }
        if case .timedOut = error { return true }
        return false
    }

    // MARK: - Recovery

    /// Start saving the original PCM before inference so a model failure still leaves a retryable
    /// capture. Disk work stays off the main actor and overlaps inference; every terminal outcome
    /// joins the atomic commit before it claims whether the safety copy exists.
    private func saveRecovery(samples: [Float], duration: Double, language: String,
                              modelID: String) -> Task<UUID?, Never> {
        let app = sessionApp
        return Task.detached(priority: .userInitiated) {
            guard let recovery = try? DictationRecoveryStore(rootURL: AppPaths.recoveries).save(
                samples: samples,
                durationSeconds: duration,
                language: language,
                modelID: modelID,
                appName: app.name,
                appBundleID: app.bundleID,
                state: .transcriptionFailed,
                failureDescription: "Transcription did not finish"
            ) else { return nil }
            return recovery.id
        }
    }

    /// Error paths wait for persistence because their user-facing outcome must accurately say
    /// whether a retryable copy was saved. The task is often already complete on inference errors.
    /// The pill only has room for a few words, so a saved copy is implied (it is the normal case,
    /// visible in History) and only a failed save gets its own message.
    ///
    /// `message` is persisted, in English. `shown` is a more precise text for the pill, already
    /// translated and true only now: why the model did not load. `retrying` keeps the reason it was
    /// saved with, because `HistoryTimeline` pairs it with its History row by that text.
    private func finishWithSavedRecovery(_ task: Task<UUID?, Never>, message: String, shown: String? = nil,
                                         failure: DictationFailure, request: DeliveryRequest,
                                         keepsRecording: Bool = true, retrying: DictationRecovery? = nil) {
        transcriptionTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                self.pendingRecoveryTask = nil
            }
            guard let id = await task.value, !Task.isCancelled else {
                if !Task.isCancelled {
                    self.setState(.error(String(localized: "Recording couldn't be saved", comment: "Pill error")))
                    self.scheduleHide(after: 2.5)
                }
                return
            }
            var saved: DictationRecovery?
            if keepsRecording {
                let recovery = await Self.updateRecovery(
                    id, state: .transcriptionFailed,
                    description: retrying?.failureDescription ?? message, transcript: nil
                )
                guard !Task.isCancelled else { return }
                saved = recovery
                if let recovery { self.upsertRecovery(recovery) } else { self.refreshRecoveries() }
            } else {
                self.deleteSavedRecovery(task)
            }
            self.setState(.error(shown ?? DictationRecovery.localizedFailureDescription(message)))
            if failure.isWorthRetrying, let saved { self.failedDictation = (saved, request) }
            self.presentOutcome(for: PillOffer.failureHoldSeconds(
                isRetryable: self.failedDictation != nil,
                engineIsFree: self.engineIsFreeForRetry,
                engineIsBeingPrepared: self.engineIsBeingPrepared
            ))
        }
    }

    /// Persist an unverified/blocked delivery after the success UI. The original PCM remains
    /// until a confirmed delivery explicitly removes it.
    @discardableResult
    private func markRecoveryOutcome(
        _ task: Task<UUID?, Never>,
        description: String,
        transcript: String
    ) -> Task<UUID?, Never> {
        Task { @MainActor [weak self] in
            guard let self, let id = await task.value else { return nil }
            let recovery = await Self.updateRecovery(
                id,
                state: .injectionFailed,
                description: description,
                transcript: transcript
            )
            guard let recovery else {
                // The original PCM is already durable. If this metadata transition fails, leave
                // it in the recovery list instead of claiming the safety copy was lost.
                self.refreshRecoveries()
                return id
            }
            // The upsert already reflects the only record this transition changed; a full
            // re-list here decoded every metadata file on each unverified delivery.
            self.upsertRecovery(recovery)
            return id
        }
    }

    /// For a recording with nothing left to recover: its text was delivered, or nothing was said in
    /// it (a mis-tap, a pause in a conversation, a microphone that sent only zeros). Interrupted
    /// sessions never call this, so their initial `.transcriptionFailed` record remains recoverable.
    private func deleteSavedRecovery(_ task: Task<UUID?, Never>?) {
        guard let task else { return }
        Task { @MainActor [weak self] in
            guard let self, let id = await task.value else { return }
            if await Self.deleteRecovery(id) {
                self.removeRecoveryFromSnapshot(id)
            } else {
                self.refreshRecoveries()
            }
        }
    }

    /// Escape is an explicit discard command in the product contract. The safety write may already
    /// be committing off-main, so join it and remove the finished record rather than merely dropping
    /// our task reference and leaving hidden PCM until the next launch.
    private func discardRecoveryAfterExplicitCancellation(_ task: Task<UUID?, Never>?) {
        guard let task else { return }
        Task { @MainActor [weak self] in
            guard let self, let id = await task.value else { return }
            if await Self.deleteRecovery(id) {
                self.removeRecoveryFromSnapshot(id)
            } else {
                // If deletion fails, surface the still-durable capture instead of hiding it.
                self.refreshRecoveries()
            }
        }
    }

    /// Reloaded on launch and after a failed filesystem operation. Metadata only; PCM stays on
    /// disk until the user retries a specific recovery. The same off-main scan applies the
    /// retention policy, so launch trims transcribed recordings without a second directory pass.
    private func refreshRecoveries() {
        recoveryLoadGeneration &+= 1
        let generation = recoveryLoadGeneration
        let protected = Set([retryingRecoveryID].compactMap { $0 })
        let retentionMinutes = settings.data.effectiveRetention.minutes
        Task { @MainActor [weak self] in
            let listing = await Self.loadRecoveries(protecting: protected, historyRetentionMinutes: retentionMinutes)
            guard let self, self.recoveryLoadGeneration == generation else { return }
            self.recoveries = listing.recoveries
            self.recoveryLoadWarning = listing.warning
            self.recoveriesRevision &+= 1
        }
    }

    private func upsertRecovery(_ recovery: DictationRecovery) {
        recoveriesRevision &+= 1
        recoveries.removeAll { $0.id == recovery.id }
        recoveries.insert(recovery, at: 0)
        recoveries.sort { $0.createdAt > $1.createdAt }
        pruneRecoveries(keeping: recovery.id)
    }

    /// Unverified deliveries (Terminal, Electron) add a recording per dictation. Decide from the
    /// in-memory snapshot — it mirrors disk since launch — and delete off-main; rows leave the
    /// snapshot only once their directory is actually gone. The record just written and one being
    /// retried are protected so an action on an old recording never deletes it underneath the user.
    private func pruneRecoveries(keeping id: UUID? = nil) {
        let protected = Set([id, retryingRecoveryID].compactMap { $0 })
        let prune = DictationRecoveryRetentionPolicy.idsToPrune(
            recoveries, now: Date(), protecting: protected,
            maximumAge: DictationRecoveryRetentionPolicy.maximumAge(
                historyRetentionMinutes: settings.data.effectiveRetention.minutes)
        )
        guard !prune.isEmpty else { return }
        Task { @MainActor [weak self] in
            let removed = await Self.deleteRecoveries(prune)
            guard let self, !removed.isEmpty else { return }
            let removedSet = Set(removed)
            self.recoveriesRevision &+= 1
            self.recoveries.removeAll { removedSet.contains($0.id) }
        }
    }

    private func removeRecoveryFromSnapshot(_ id: UUID) {
        recoveriesRevision &+= 1
        recoveries.removeAll { $0.id == id }
    }

    func deleteRecovery(_ recovery: DictationRecovery) {
        Task { @MainActor [weak self] in
            guard await Self.deleteRecovery(recovery.id) else { return }
            self?.removeRecoveryFromSnapshot(recovery.id)
        }
    }

    /// Where the text of a saved recording goes.
    private enum RecoveryDestination {
        /// History's Retry: Dictari's own window is in front, there is no field to paste into.
        case clipboard
        case focusedField(DeliveryRequest)
    }

    func retryRecovery(_ recovery: DictationRecovery) {
        retryRecovery(recovery, destination: .clipboard)
    }

    private func retryRecovery(_ recovery: DictationRecovery, destination: RecoveryDestination) {
        guard recovery.state != .metadataDamaged else { return }
        switch RecoveryRetryPolicy.resolve(
            state: state, mediaIsBusy: mediaLibrary.isBusy,
            retryIsRunning: retryingRecoveryID != nil, engineIsReady: currentEngineIsReady
        ) {
        case .retry: break
        case .ignore: return
        case .modelNotReady:
            setState(.error(modelFailureReason ?? DictationRecovery.localizedFailureDescription("Model still loading")))
            pill.show()
            scheduleHide(after: FeedbackTiming.errorHoldSeconds)
            return
        }
        let retryStart = ContinuousClock.now
        hideTask?.cancel()
        idleHideTask?.cancel()
        collapseTask?.cancel()
        activeDeliveryRecoveryID = nil
        pillExpanded = false
        retryingRecoveryID = recovery.id
        setState(.transcribing)
        pill.show()
        transcriptionTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.retryingRecoveryID = nil }
            guard let payload = await Self.loadRecovery(recovery.id) else {
                self.refreshRecoveries()
                if !Task.isCancelled {
                    self.setState(.error(String(localized: "Saved recording unavailable", comment: "Pill error")))
                    self.scheduleHide(after: FeedbackTiming.errorHoldSeconds)
                }
                return
            }
            guard !Task.isCancelled else { return }
            if case .focusedField(let request) = destination {
                // `pendingRecoveryTask` stays empty: Escape gives up this attempt, not a recording
                // that was already in History.
                var job = self.redeliveryJob(
                    request, samples: payload.samples, duration: payload.recovery.durationSeconds,
                    requestedAt: retryStart, recoveryTask: Task { recovery.id }
                )
                job.retriedRecording = payload.recovery
                await self.deliverTranscription(job)
                return
            }
            defer { self.transcriptionTask = nil }
            let activeInference = self.beginInference()
            let engine = activeInference.engine
            do {
                let generation = activeInference.generation
                let output = try await TranscriptionDeadline.run(
                    for: engine.inferenceLimit(sampleCount: payload.samples.count),
                    onOperationFinished: { [weak self] in
                        Task { @MainActor [weak self] in
                            self?.inferenceOperationDidFinish(generation)
                        }
                    }
                ) {
                    try await engine.transcribeDetailed(
                        samples: payload.samples, language: payload.recovery.language
                    )
                }
                guard !Task.isCancelled, self.finishInference(activeInference) else { return }
                let confidenceCorrection = self.vocabulary.correct(output)
                // The same text steps as a dictation. The target app is unknown, so its profile's
                // ending is left out.
                let trimmed = DictationText.finish(
                    confidenceCorrection.text, sessionLanguage: payload.recovery.language,
                    spokenLanguages: self.settings.data.effectiveSpokenLanguages,
                    spokenCommands: self.settings.data.spokenCommandsEnabled
                )
                // Line breaks alone are no transcript: they must not cost the recording.
                guard DictationText.hasWords(trimmed) else {
                    // The reason stays the first one: `HistoryTimeline` pairs the History row by it.
                    let updated = await Self.updateRecovery(
                        recovery.id, state: .transcriptionFailed,
                        description: payload.recovery.failureDescription, transcript: payload.recovery.transcript
                    )
                    guard !Task.isCancelled else { return }
                    if let updated {
                        self.upsertRecovery(updated)
                    }
                    self.setState(.error(String(localized: "No speech detected", comment: "Dictation failure: nothing was said")))
                    self.scheduleHide(after: FeedbackTiming.errorHoldSeconds)
                    return
                }
                guard let updated = await Self.markTranscribed(recovery.id, transcript: trimmed) else {
                    self.setState(.error(String(localized: "Couldn't save recovered text", comment: "Pill error")))
                    self.scheduleHide(after: FeedbackTiming.errorHoldSeconds)
                    return
                }
                guard !Task.isCancelled else { return }
                self.upsertRecovery(updated)
                let elapsed = retryStart.duration(to: .now).components
                let retryLatency = Int(elapsed.seconds * 1_000 + elapsed.attoseconds / 1_000_000_000_000_000)
                let recoveredSpans = output.hasConfidence
                    ? UncertainSpan.locate(confidenceCorrection.uncertainWords, in: trimmed)
                    : nil
                self.recordRecoveredText(
                    trimmed, from: payload.recovery, latency: retryLatency,
                    uncertainSpans: recoveredSpans
                )
                guard self.writeClipboard(trimmed) else {
                    let failed = await Self.updateRecovery(
                        recovery.id,
                        state: .injectionFailed,
                        description: "Clipboard write failed",
                        transcript: trimmed
                    )
                    guard !Task.isCancelled else { return }
                    if let failed { self.upsertRecovery(failed) }
                    self.setState(.error(String(localized: "Copy failed — transcript saved in History", comment: "Pill error")))
                    self.scheduleHide(after: FeedbackTiming.errorHoldSeconds)
                    return
                }
                self.lastTranscript = trimmed
                self.lastTranscriptUncertainty = recoveredSpans.map { UncertainTranscript(text: trimmed, spans: $0) }
                self.showSuccess(.copiedToClipboard)
                // The failed dictation is now represented by durable text in History and on the
                // clipboard. Keep PCM only if deletion itself fails; it no longer needs to be a
                // permanent duplicate after a successful recovery.
                if await Self.deleteRecovery(recovery.id) {
                    self.removeRecoveryFromSnapshot(recovery.id)
                }
            } catch {
                guard !Task.isCancelled else { return }
                if Self.isTimeout(error) {
                    guard self.replaceTimedOutInference(activeInference) else { return }
                } else if !self.finishInference(activeInference) {
                    return
                }
                let updated = await Self.updateRecovery(
                    recovery.id, state: .transcriptionFailed,
                    description: payload.recovery.failureDescription, transcript: payload.recovery.transcript
                )
                guard !Task.isCancelled else { return }
                if let updated {
                    self.upsertRecovery(updated)
                }
                self.setState(.error(error.localizedDescription))
                self.scheduleHide(after: FeedbackTiming.errorHoldSeconds)
            }
        }
    }

    private func recordRecoveredText(
        _ text: String,
        from recovery: DictationRecovery,
        latency: Int,
        uncertainSpans: [UncertainSpan]? = nil
    ) {
        let entry = HistoryEntry(
            date: recovery.createdAt, text: text, durationSeconds: recovery.durationSeconds,
            wordCount: text.split(whereSeparator: \.isWhitespace).count, latencyMs: latency,
            appName: recovery.appName, appBundleID: recovery.appBundleID,
            language: recovery.language, tag: nil, speechLevel: nil,
            uncertainSpans: uncertainSpans,
            // "Keep History" counts from now: the recording can be older than the limit, and its
            // audio is about to go. No purge here for the same reason.
            storedAt: Date()
        )
        history.add(entry)
    }

    private nonisolated static func loadRecoveries(
        protecting protected: Set<UUID>, historyRetentionMinutes: Int
    ) async -> DictationRecoveryListing {
        await Task.detached(priority: .utility) {
            do {
                let recoveries = try DictationRecoveryStore(rootURL: AppPaths.recoveries)
                    .applyRetention(protecting: protected, historyRetentionMinutes: historyRetentionMinutes).remaining
                return DictationRecoveryListing(recoveries: recoveries, warning: nil)
            } catch {
                return DictationRecoveryListing(
                    recoveries: [],
                    warning: String(localized: "Recovery recordings could not be read. No saved audio was deleted.",
                                    comment: "Load warning")
                )
            }
        }.value
    }

    private nonisolated static func loadRecovery(_ id: UUID) async -> DictationRecoveryPayload? {
        await Task.detached(priority: .utility) {
            try? DictationRecoveryStore(rootURL: AppPaths.recoveries).load(id)
        }.value
    }

    private nonisolated static func updateRecovery(
        _ id: UUID,
        state: DictationRecoveryState,
        description: String,
        transcript: String?
    ) async -> DictationRecovery? {
        await Task.detached(priority: .utility) {
            try? DictationRecoveryStore(rootURL: AppPaths.recoveries).update(
                id, state: state, failureDescription: description, transcript: transcript
            )
        }.value
    }

    private nonisolated static func markTranscribed(
        _ id: UUID,
        transcript: String
    ) async -> DictationRecovery? {
        await Task.detached(priority: .utility) {
            try? DictationRecoveryStore(rootURL: AppPaths.recoveries)
                .markTranscribed(id, transcript: transcript)
        }.value
    }

    private nonisolated static func deleteRecoveries(_ ids: [UUID]) async -> [UUID] {
        await Task.detached(priority: .utility) {
            guard let store = try? DictationRecoveryStore(rootURL: AppPaths.recoveries) else { return [] }
            return store.delete(ids)
        }.value
    }

    private nonisolated static func deleteRecovery(_ id: UUID) async -> Bool {
        await Task.detached(priority: .utility) {
            guard let store = try? DictationRecoveryStore(rootURL: AppPaths.recoveries) else { return false }
            do {
                try store.delete(id)
                return true
            } catch {
                return false
            }
        }.value
    }

    // Pre-loaded, pooled earcons. See SoundCues for why this is not `NSSound(named:)?.play()`:
    // that hands back one shared instance, so back-to-back dictations silently lost their cue.
    private func playStartSound() { cues.playStart() }
    private func playStopSound() { cues.playStop() }
}

/// Optional per-dictation timing. Only monotonic instants and closed outcomes are retained;
/// formatting/logging happens in one utility task after the delivery path has returned.
/// Set DICTARI_STAGE_TIMING=1 before launch to collect these local, content-free records.
private struct DictationStageTiming: Sendable {
    enum Outcome: String, Sendable {
        case interrupted, liveInserted, pasteCallReturned, submitFailed, clipboard
        case inferenceTimeout, failed
    }

    static let enabled = ProcessInfo.processInfo.environment["DICTARI_STAGE_TIMING"] == "1"
    private static let log = Logger(subsystem: "com.dictari.app", category: "dictation-stage-timing")

    let activationAt: ContinuousClock.Instant?
    let startAt: ContinuousClock.Instant
    var pillShowReturnedAt: ContinuousClock.Instant?
    var stopAt: ContinuousClock.Instant?
    var audioStoppedAt: ContinuousClock.Instant?
    var inferenceTaskStartedAt: ContinuousClock.Instant?
    var inferenceAwaitStartedAt: ContinuousClock.Instant?
    var transcriptReadyAt: ContinuousClock.Instant?
    var deliveryReturnedAt: ContinuousClock.Instant?
    var feedbackReturnedAt: ContinuousClock.Instant?

    private static func milliseconds(
        from start: ContinuousClock.Instant?,
        to end: ContinuousClock.Instant?
    ) -> Int {
        guard let start, let end else { return -1 }
        let components = start.duration(to: end).components
        return Int(components.seconds * 1_000 + components.attoseconds / 1_000_000_000_000_000)
    }

    func emitDelivery(mode: RecordingTranscriptionMode, outcome: Outcome) {
        let modeName: String = switch mode {
        case .batch: "batch"
        case .background: "background-finalization"
        case .realtime: "realtime-finalization"
        }
        let outcomeName = outcome.rawValue
        let handlerToPillShowReturn = Self.milliseconds(from: activationAt, to: pillShowReturnedAt)
        let startToPillShowReturn = Self.milliseconds(from: startAt, to: pillShowReturnedAt)
        let stopToAudioStopped = Self.milliseconds(from: stopAt, to: audioStoppedAt)
        let audioStoppedToInferenceTask = Self.milliseconds(from: audioStoppedAt, to: inferenceTaskStartedAt)
        let stopToInferenceAwait = Self.milliseconds(from: stopAt, to: inferenceAwaitStartedAt)
        let inferenceAwait = Self.milliseconds(from: inferenceAwaitStartedAt, to: transcriptReadyAt)
        let transcriptReadyToDeliveryReturn = Self.milliseconds(from: transcriptReadyAt, to: deliveryReturnedAt)
        let stopToDeliveryReturn = Self.milliseconds(from: stopAt, to: deliveryReturnedAt)
        let stopToFeedbackReturn = Self.milliseconds(from: stopAt, to: feedbackReturnedAt)

        Task.detached(priority: .utility) {
            Self.log.notice(
                "mode=\(modeName, privacy: .public) outcome=\(outcomeName, privacy: .public) handlerToPillShowReturnMs=\(handlerToPillShowReturn, privacy: .public) startToPillShowReturnMs=\(startToPillShowReturn, privacy: .public) stopToAudioStoppedMs=\(stopToAudioStopped, privacy: .public) audioStoppedToInferenceTaskMs=\(audioStoppedToInferenceTask, privacy: .public) stopToInferenceAwaitMs=\(stopToInferenceAwait, privacy: .public) inferenceOrFinalizationAwaitMs=\(inferenceAwait, privacy: .public) transcriptReadyToDeliveryReturnMs=\(transcriptReadyToDeliveryReturn, privacy: .public) stopToDeliveryReturnMs=\(stopToDeliveryReturn, privacy: .public) stopToFeedbackReturnMs=\(stopToFeedbackReturn, privacy: .public)"
            )
        }
    }

    /// The coordinator observes this only after its recovery write; it is not the exact time
    /// at which the target app consumed the paste or the AX verification itself completed.
    func emitReceiptObserved(at observedAt: ContinuousClock.Instant, outcome: InjectionVerificationOutcome) {
        let outcomeName: String = switch outcome {
        case .confirmed: "confirmed"
        case .unobservable: "unobservable"
        case .failed: "failed"
        }
        let deliveryReturnToReceiptObserved = Self.milliseconds(from: deliveryReturnedAt, to: observedAt)
        let stopToReceiptObserved = Self.milliseconds(from: stopAt, to: observedAt)
        Task.detached(priority: .utility) {
            Self.log.notice(
                "receiptOutcome=\(outcomeName, privacy: .public) deliveryReturnToReceiptObservedAfterPersistenceMs=\(deliveryReturnToReceiptObserved, privacy: .public) stopToReceiptObservedAfterPersistenceMs=\(stopToReceiptObserved, privacy: .public)"
            )
        }
    }
}
