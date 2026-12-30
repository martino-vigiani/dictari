import Foundation

/// Errors `AudioCaptureEngine.start()` raises for capture problems the user can act on.
enum AudioCaptureError: LocalizedError, Equatable {
    /// The input node reports a zero sample rate or no channels: no microphone is connected,
    /// or the one just selected is still switching (AirPods moving to their headset profile).
    case noInputDevice
    /// The audio converter to 16 kHz mono could not be built for the device's format.
    case unsupportedInputFormat
    /// `AVAudioEngine.start()` failed even on a freshly built graph.
    case engineFailedToStart(String)

    var errorDescription: String? {
        switch self {
        case .noInputDevice:
            return String(localized: "No microphone available. Connect one or choose another input in Settings.",
                          comment: "Microphone error")
        case .unsupportedInputFormat:
            return String(localized: "This microphone's audio format isn't supported.", comment: "Microphone error")
        case .engineFailedToStart(let reason):
            return String(localized: "The microphone couldn't start: \(reason)",
                          comment: "Microphone error; the argument is the system reason")
        }
    }
}

/// What `AudioCaptureEngine` does when `AVAudioEngineConfigurationChange` arrives.
///
/// The notification means the hardware route changed (AirPods or a USB microphone connected or
/// disconnected, the default input switched, a sample-rate change). AVAudioEngine has already
/// stopped itself by then, so a running session's tap is silent from that moment on, and a
/// prepared-but-idle graph still carries the old device's format.
enum AudioRouteChangeAction: Equatable, Sendable {
    /// A session is recording: keep everything captured so far and end the session through
    /// the ordinary auto-stop path, so the coordinator transcribes what the user already said.
    case finishRecording
    /// Nothing is recording: throw the stale graph away and prepare a fresh one for the new
    /// route, so the next `start()` neither fails nor trips the tap's format assertion.
    case rebuildIdleGraph
    /// Already handled: the session was told to finish and is waiting for `stop()`. Route
    /// changes arrive in bursts, and the coordinator must see exactly one stop request.
    case ignore

    static func decide(isRecording: Bool, finishAlreadyRequested: Bool) -> AudioRouteChangeAction {
        guard isRecording else { return .rebuildIdleGraph }
        return finishAlreadyRequested ? .ignore : .finishRecording
    }
}

/// Picks the format to install the input tap with, from the two formats the input node reports.
///
/// `installTap` raises an Objective-C exception (`format.sampleRate == hwFormat.sampleRate`),
/// which Swift cannot catch, whenever the tap format's rate differs from the hardware's. After a
/// route change the node's *output* format can still describe the previous device while its
/// *input* format (the hardware side) already describes the new one, so the output format alone
/// is not safe to trust.
enum TapFormatDecision: Equatable, Sendable {
    /// No usable input: surface `AudioCaptureError.noInputDevice` instead of crashing.
    case noInputDevice
    /// The output format agrees with the hardware; tap with it (the normal case).
    case useOutputFormat
    /// The output format is stale. Rebuild the graph once, then decide again.
    case rebuildGraph
    /// Still mismatched after a rebuild: tap with the hardware format, the one the assertion
    /// checks against.
    case useHardwareFormat

    static func decide(
        hardwareSampleRate: Double,
        hardwareChannels: UInt32,
        outputSampleRate: Double,
        outputChannels: UInt32,
        alreadyRebuilt: Bool
    ) -> TapFormatDecision {
        guard hardwareSampleRate > 0, hardwareChannels > 0 else { return .noInputDevice }
        if outputSampleRate == hardwareSampleRate, outputChannels > 0 { return .useOutputFormat }
        return alreadyRebuilt ? .useHardwareFormat : .rebuildGraph
    }
}

/// What to do when a session's first moments show whether the microphone is really delivering.
///
/// With AirPods, macOS can accept the capture and then never feed it: on 17/12/2026 one AirPod
/// out of the ear left coreaudiod logging `HFPInputShimDevice StartIO without owning airpod`
/// while `AVAudioEngine.start()` succeeded, no configuration change arrived, and three dictations
/// in a row recorded nothing. No error ever reaches the app, so the only signal is the audio
/// itself: no buffers at all, or buffers of exact digital zero. A real microphone in a silent
/// room never produces exact zero (its noise floor is always above it), so this cannot fire on a
/// user who simply has not started speaking yet.
enum SilentInputDecision: Equatable, Sendable {
    /// The input is live: leave the session alone.
    case keepListening
    /// Nothing is arriving and switching is not possible, or did not help: say so and go on
    /// recording. A muted or noise-gated input can still wake up, so this is never the end.
    case reportSilence
    /// The Bluetooth input is dead: carry on this session on the Mac's built-in microphone.
    /// The user's choice ("System Default" or a named device) is untouched; the next session
    /// follows it again, unless `DeadInputMemory` has seen it fail repeatedly.
    case fallBackToBuiltInMicrophone

    static func decide(
        inputIsBluetooth: Bool,
        builtInMicrophoneAvailable: Bool,
        alreadyFellBack: Bool,
        samplesReceived: Int,
        peakMagnitude: Float
    ) -> SilentInputDecision {
        guard samplesReceived == 0 || peakMagnitude == 0 else { return .keepListening }
        return inputIsBluetooth && builtInMicrophoneAvailable && !alreadyFellBack
            ? .fallBackToBuiltInMicrophone : .reportSilence
    }
}

/// Remembers a Bluetooth input that keeps being dead, so the dictations that follow start on the
/// built-in microphone instead of each losing its first two seconds again.
///
/// Deliberately short and hard to trip. Putting the AirPod back in the ear changes nothing macOS
/// reports, so a long memory would pin the user to the wrong microphone; and one failure may
/// only be a slow wake. After the lifetime the input is tried again, and one more failure is then
/// enough to skip it for another round.
struct DeadInputMemory: Equatable, Sendable {
    static let failuresNeeded = 2
    static let lifetimeSeconds: TimeInterval = 120

    private var device: UInt32?
    private var failures = 0
    private var lastFailure: TimeInterval = 0

    /// `time` is on the system uptime clock.
    mutating func noteDead(_ device: UInt32, at time: TimeInterval) {
        failures = device == self.device ? failures + 1 : 1
        self.device = device
        lastFailure = time
    }

    func shouldSkip(_ candidate: @autoclosure () -> UInt32?, at time: TimeInterval) -> Bool {
        guard failures >= Self.failuresNeeded, let device,
              time - lastFailure < Self.lifetimeSeconds else { return false }
        return candidate() == device
    }
}

/// Whether what the user says is being heard yet.
///
/// AirPods Pro deliver exact zeros until their call link is up, 0.6 s after `start()`, so a start
/// cue played at once invites the user to speak into nothing. Any other microphone is heard from
/// the first buffer.
enum InputLiveness {
    static func isLive(inputIsBluetooth: Bool, peakMagnitude: Float, waitIsOver: Bool) -> Bool {
        !inputIsBluetooth || peakMagnitude > 0 || waitIsOver
    }
}

/// Whether the engine has to be replaced before the next session can use the input the user wants.
///
/// Setting a device on the engine's input is one way: with nothing chosen ("System Default", or a
/// chosen microphone that is gone) the engine would go on recording from the last device it was
/// given. Setting the default device explicitly is not an option either, because it can deliver
/// silence (see `applyInputDevice`), so only a new engine follows the default again.
enum InputBindingDecision {
    static func needsFreshGraph(boundDevice: UInt32?, wantedDevice: UInt32?) -> Bool {
        boundDevice != nil && wantedDevice == nil
    }
}

/// Whether the audio graph may be prepared while nobody is dictating.
///
/// With a Bluetooth microphone, an `AVAudioEngine` whose input node merely exists (never started)
/// makes macOS move the headphones from their music profile to the call profile, for every app.
/// On 23/12/2026 that left AirPods Pro in call quality while Chrome played, with nothing recording.
///
/// Before the user has allowed the microphone, reading the input node makes macOS ask for it on the
/// spot and blocks the main thread until the answer: at first launch that froze the app under a
/// prompt covering the onboarding page that explains it.
enum IdleInputDecision: Equatable, Sendable {
    /// Prepare the graph: the next dictation starts without the setup cost.
    case prepare
    /// Hold no input at all until a dictation starts.
    case stayClosed

    /// The default input counts even when the user chose another microphone: the input node
    /// binds to the default first and is moved to the chosen one afterwards.
    static func decide(
        microphoneAllowed: Bool,
        defaultInputIsBluetooth: Bool,
        chosenInputIsBluetooth: Bool
    ) -> IdleInputDecision {
        !microphoneAllowed || defaultInputIsBluetooth || chosenInputIsBluetooth ? .stayClosed : .prepare
    }
}
