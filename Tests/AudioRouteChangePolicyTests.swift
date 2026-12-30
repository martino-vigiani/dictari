import XCTest

/// Pure decisions behind surviving AirPods / USB microphone route changes. The AVAudioEngine
/// side (notification delivery, the engine stopping itself) needs real hardware switching and
/// is not reproducible in the host-less harness.
final class AudioRouteChangePolicyTests: XCTestCase {

    // MARK: AudioRouteChangeAction

    func testRouteChangeWhileRecordingFinishesTheSession() {
        XCTAssertEqual(
            AudioRouteChangeAction.decide(isRecording: true, finishAlreadyRequested: false),
            .finishRecording
        )
    }

    func testBurstOfRouteChangesRequestsTheFinishOnlyOnce() {
        XCTAssertEqual(
            AudioRouteChangeAction.decide(isRecording: true, finishAlreadyRequested: true),
            .ignore
        )
    }

    func testRouteChangeWhileIdleRebuildsTheGraph() {
        XCTAssertEqual(
            AudioRouteChangeAction.decide(isRecording: false, finishAlreadyRequested: false),
            .rebuildIdleGraph
        )
        // A stale latch from a session that already ended must not suppress the rebuild.
        XCTAssertEqual(
            AudioRouteChangeAction.decide(isRecording: false, finishAlreadyRequested: true),
            .rebuildIdleGraph
        )
    }

    // MARK: TapFormatDecision

    func testMatchingFormatsTapWithTheOutputFormat() {
        XCTAssertEqual(
            TapFormatDecision.decide(hardwareSampleRate: 48_000, hardwareChannels: 1,
                                     outputSampleRate: 48_000, outputChannels: 1,
                                     alreadyRebuilt: false),
            .useOutputFormat
        )
    }

    func testNoDeviceIsAnErrorNotACrash() {
        for rebuilt in [false, true] {
            XCTAssertEqual(
                TapFormatDecision.decide(hardwareSampleRate: 0, hardwareChannels: 0,
                                         outputSampleRate: 48_000, outputChannels: 1,
                                         alreadyRebuilt: rebuilt),
                .noInputDevice
            )
            XCTAssertEqual(
                TapFormatDecision.decide(hardwareSampleRate: 24_000, hardwareChannels: 0,
                                         outputSampleRate: 24_000, outputChannels: 1,
                                         alreadyRebuilt: rebuilt),
                .noInputDevice
            )
        }
    }

    /// The exact shape of the crash: AirPods switch to 24 kHz while the prepared graph's
    /// output side still says 48 kHz.
    func testStaleOutputRateRebuildsBeforeTapping() {
        XCTAssertEqual(
            TapFormatDecision.decide(hardwareSampleRate: 24_000, hardwareChannels: 1,
                                     outputSampleRate: 48_000, outputChannels: 1,
                                     alreadyRebuilt: false),
            .rebuildGraph
        )
    }

    func testStillStaleAfterRebuildFallsBackToTheHardwareFormat() {
        XCTAssertEqual(
            TapFormatDecision.decide(hardwareSampleRate: 24_000, hardwareChannels: 1,
                                     outputSampleRate: 48_000, outputChannels: 1,
                                     alreadyRebuilt: true),
            .useHardwareFormat
        )
        XCTAssertEqual(
            TapFormatDecision.decide(hardwareSampleRate: 48_000, hardwareChannels: 2,
                                     outputSampleRate: 0, outputChannels: 0,
                                     alreadyRebuilt: true),
            .useHardwareFormat
        )
    }

    func testNoInputDeviceHasAUserFacingMessage() {
        let message = AudioCaptureError.noInputDevice.errorDescription ?? ""
        XCTAssertTrue(message.contains("microphone"), message)
    }
}

/// The first-moments check that rescues a session from an AirPods input that accepted the
/// capture but delivers nothing (see `SilentInputDecision`).
final class SilentInputDecisionTests: XCTestCase {

    private func decide(
        bluetooth: Bool = true, builtIn: Bool = true, fellBack: Bool = false,
        samples: Int, peak: Float
    ) -> SilentInputDecision {
        SilentInputDecision.decide(inputIsBluetooth: bluetooth, builtInMicrophoneAvailable: builtIn,
                                   alreadyFellBack: fellBack, samplesReceived: samples, peakMagnitude: peak)
    }

    func testBluetoothInputThatDeliversNothingFallsBack() {
        XCTAssertEqual(decide(samples: 0, peak: 0), .fallBackToBuiltInMicrophone)
    }

    func testBluetoothInputThatDeliversExactZerosFallsBack() {
        XCTAssertEqual(decide(samples: 6_400, peak: 0), .fallBackToBuiltInMicrophone)
    }

    func testQuietButLiveInputKeepsListening() {
        // A silent room on a real microphone: noise floor around -80 dBFS, never exact zero.
        XCTAssertEqual(decide(samples: 6_400, peak: 0.0001), .keepListening)
    }

    func testWiredOrBuiltInInputIsNeverSwitchedOnlyReported() {
        XCTAssertEqual(decide(bluetooth: false, samples: 0, peak: 0), .reportSilence)
        XCTAssertEqual(decide(bluetooth: false, samples: 6_400, peak: 0), .reportSilence)
    }

    func testNoBuiltInMicrophoneReportsTheSilence() {
        XCTAssertEqual(decide(builtIn: false, samples: 0, peak: 0), .reportSilence)
    }

    func testFallsBackAtMostOncePerSessionThenReports() {
        XCTAssertEqual(decide(fellBack: true, samples: 0, peak: 0), .reportSilence)
    }

    /// Somebody who is still thinking must not be told that the microphone is silent.
    func testAQuietRoomIsNeverReported() {
        for bluetooth in [true, false] {
            for fellBack in [true, false] {
                XCTAssertEqual(decide(bluetooth: bluetooth, fellBack: fellBack, samples: 6_400, peak: 0.0001),
                               .keepListening)
            }
        }
    }
}

/// `RealtimeState`'s probe: what the first-moments check reads.
final class RealtimeInputProbeTests: XCTestCase {

    func testProbeReportsSampleCountAndPeakUntilReset() {
        let state = RealtimeState(sampleCapacity: 16_000, frameLevelCapacity: 100)
        XCTAssertEqual(state.inputProbe().samples, 0)

        let zeros = [Float](repeating: 0, count: 160)
        zeros.withUnsafeBufferPointer { state.append(samples: $0.baseAddress!, count: 160) }
        XCTAssertEqual(state.inputProbe().samples, 160)
        XCTAssertEqual(state.inputProbe().peak, 0)

        var quiet = [Float](repeating: 0, count: 160)
        quiet[7] = -0.002
        quiet.withUnsafeBufferPointer { state.append(samples: $0.baseAddress!, count: 160) }
        XCTAssertEqual(state.inputProbe().samples, 320)
        XCTAssertEqual(state.inputProbe().peak, 0.002, accuracy: 1e-7)

        state.reset()
        XCTAssertEqual(state.inputProbe().samples, 0)
        XCTAssertEqual(state.inputProbe().peak, 0)
    }

    func testCuttingASegmentDoesNotResetTheProbe() {
        let state = RealtimeState(sampleCapacity: 16_000, frameLevelCapacity: 100)
        let tone = [Float](repeating: 0.1, count: 160)
        tone.withUnsafeBufferPointer { state.append(samples: $0.baseAddress!, count: 160) }
        _ = state.cutSegment(vadEnabled: false)
        XCTAssertEqual(state.inputProbe().samples, 160)
    }
}

/// Which microphone the next session opens, and when it is worth speaking into.
final class InputSelectionPolicyTests: XCTestCase {

    private let airPods: UInt32 = 42

    // MARK: DeadInputMemory

    /// Regression: with one AirPod out of the ear, every dictation lost its first two seconds.
    func testARepeatedlyDeadInputIsSkippedForAWhile() {
        var memory = DeadInputMemory()
        XCTAssertFalse(memory.shouldSkip(airPods, at: 1000))
        memory.noteDead(airPods, at: 1000)
        XCTAssertFalse(memory.shouldSkip(airPods, at: 1001), "one failure may be a slow wake")
        memory.noteDead(airPods, at: 1010)
        XCTAssertTrue(memory.shouldSkip(airPods, at: 1011))
        XCTAssertFalse(memory.shouldSkip(7, at: 1011), "another input is not affected")
        XCTAssertFalse(memory.shouldSkip(nil, at: 1011))
    }

    /// Nothing tells Dictari that the AirPod is back in the ear, so it has to be tried again.
    func testADeadInputIsTriedAgainAfterTheLifetime() {
        var memory = DeadInputMemory()
        memory.noteDead(airPods, at: 1000)
        memory.noteDead(airPods, at: 1010)
        XCTAssertTrue(memory.shouldSkip(airPods, at: 1010 + DeadInputMemory.lifetimeSeconds - 1))
        let retry = 1010 + DeadInputMemory.lifetimeSeconds
        XCTAssertFalse(memory.shouldSkip(airPods, at: retry))
        memory.noteDead(airPods, at: retry + 2)
        XCTAssertTrue(memory.shouldSkip(airPods, at: retry + 3), "still dead: one more failure is enough")
    }

    func testFailuresOfDifferentInputsDoNotAddUp() {
        var memory = DeadInputMemory()
        memory.noteDead(7, at: 1000)
        memory.noteDead(airPods, at: 1010)
        XCTAssertFalse(memory.shouldSkip(airPods, at: 1011))
        XCTAssertFalse(memory.shouldSkip(7, at: 1011))
    }

    // MARK: InputLiveness

    func testABluetoothInputIsLiveOnlyOnceItDeliversSound() {
        XCTAssertFalse(InputLiveness.isLive(inputIsBluetooth: true, peakMagnitude: 0, waitIsOver: false))
        XCTAssertTrue(InputLiveness.isLive(inputIsBluetooth: true, peakMagnitude: 0.0001, waitIsOver: false))
        XCTAssertTrue(InputLiveness.isLive(inputIsBluetooth: true, peakMagnitude: 0, waitIsOver: true),
                      "a dead input must not swallow the start cue for good")
    }

    func testAnyOtherInputIsLiveAtOnce() {
        XCTAssertTrue(InputLiveness.isLive(inputIsBluetooth: false, peakMagnitude: 0, waitIsOver: false))
    }

    // MARK: InputBindingDecision

    /// Regression: back on "System Default", dictations kept recording from the previous choice.
    func testGoingBackToTheSystemDefaultNeedsAFreshEngine() {
        XCTAssertTrue(InputBindingDecision.needsFreshGraph(boundDevice: 7, wantedDevice: nil))
    }

    func testAnyOtherChoiceKeepsThePreparedEngine() {
        XCTAssertFalse(InputBindingDecision.needsFreshGraph(boundDevice: nil, wantedDevice: nil))
        XCTAssertFalse(InputBindingDecision.needsFreshGraph(boundDevice: nil, wantedDevice: 7))
        XCTAssertFalse(InputBindingDecision.needsFreshGraph(boundDevice: 7, wantedDevice: 7))
        XCTAssertFalse(InputBindingDecision.needsFreshGraph(boundDevice: 7, wantedDevice: 8))
    }
}

/// Dictari must not hold a Bluetooth microphone between dictations, nor touch any microphone before
/// the user allows it (see `IdleInputDecision`).
final class IdleInputDecisionTests: XCTestCase {
    private func decide(allowed: Bool = true, defaultBluetooth: Bool, chosenBluetooth: Bool) -> IdleInputDecision {
        IdleInputDecision.decide(
            microphoneAllowed: allowed,
            defaultInputIsBluetooth: defaultBluetooth,
            chosenInputIsBluetooth: chosenBluetooth
        )
    }

    func testPreparesOnlyWhenNoBluetoothMicrophoneIsInvolved() {
        XCTAssertEqual(decide(defaultBluetooth: false, chosenBluetooth: false), .prepare)
        XCTAssertEqual(decide(defaultBluetooth: true, chosenBluetooth: false), .stayClosed)
        XCTAssertEqual(decide(defaultBluetooth: false, chosenBluetooth: true), .stayClosed)
        XCTAssertEqual(decide(defaultBluetooth: true, chosenBluetooth: true), .stayClosed)
    }

    func testNeverPreparesBeforeTheMicrophoneIsAllowed() {
        for (defaultBluetooth, chosenBluetooth) in [(false, false), (true, false), (false, true), (true, true)] {
            XCTAssertEqual(
                decide(allowed: false, defaultBluetooth: defaultBluetooth, chosenBluetooth: chosenBluetooth),
                .stayClosed
            )
        }
    }
}
