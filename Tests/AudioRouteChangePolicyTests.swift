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

    func testWiredOrBuiltInInputIsNeverSwitched() {
        XCTAssertEqual(decide(bluetooth: false, samples: 0, peak: 0), .keepListening)
    }

    func testNoBuiltInMicrophoneKeepsListening() {
        XCTAssertEqual(decide(builtIn: false, samples: 0, peak: 0), .keepListening)
    }

    func testFallsBackAtMostOncePerSession() {
        XCTAssertEqual(decide(fellBack: true, samples: 0, peak: 0), .keepListening)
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

/// Dictari must not hold a Bluetooth microphone between dictations (see `IdleInputDecision`).
final class IdleInputDecisionTests: XCTestCase {
    func testPreparesOnlyWhenNoBluetoothMicrophoneIsInvolved() {
        XCTAssertEqual(IdleInputDecision.decide(defaultInputIsBluetooth: false, chosenInputIsBluetooth: false), .prepare)
        XCTAssertEqual(IdleInputDecision.decide(defaultInputIsBluetooth: true, chosenInputIsBluetooth: false), .stayClosed)
        XCTAssertEqual(IdleInputDecision.decide(defaultInputIsBluetooth: false, chosenInputIsBluetooth: true), .stayClosed)
        XCTAssertEqual(IdleInputDecision.decide(defaultInputIsBluetooth: true, chosenInputIsBluetooth: true), .stayClosed)
    }
}
