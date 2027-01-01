import XCTest
import os

/// Windows of 7 samples that start every 5, so the audio can be written out by hand.
final class WindowedTranscriptionTests: XCTestCase {
    private let recording = (0..<40).map(Float.init)

    func testFullWindowsAreDecodedWhileSpeakingAndTheWholeRecordingAtStop() async throws {
        let decoder = FakeWindowDecoder()
        let session = decoder.session()
        feed(session, recording[..<18], by: 3)
        try await decoder.waitForCalls(3)
        let text = try await session.finishDetailed(samples: Array(recording[..<20])).text
        XCTAssertEqual(decoder.calls.map(\.count), [7, 12, 17, 20])
        XCTAssertEqual(decoder.calls.last, Array(recording[..<20]))
        XCTAssertEqual(text, "20")
        XCTAssertEqual(decoder.finished, 1)
    }

    func testAShortDictationIsDecodedOnceAtStop() async throws {
        let decoder = FakeWindowDecoder()
        let session = decoder.session()
        feed(session, recording[..<6], by: 2)
        _ = try await session.finishDetailed(samples: Array(recording[..<6]))
        XCTAssertEqual(decoder.calls.map(\.count), [6])
    }

    func testWindowsPastTheLimitWaitForStop() async throws {
        let decoder = FakeWindowDecoder()
        let session = decoder.session(limit: 2)
        feed(session, recording[...], by: 4)
        try await decoder.waitForCalls(2)
        _ = try await session.finishDetailed(samples: recording)
        XCTAssertEqual(decoder.calls.map(\.count), [7, 12, 40])
    }

    func testAMissingCallbackStopsTheEarlyWorkButNotTheText() async throws {
        let decoder = FakeWindowDecoder()
        let session = decoder.session()
        session.append(Array(recording[..<7]), at: 0)
        try await decoder.waitForCalls(1)
        session.append(Array(recording[10..<30]), at: 10)
        let text = try await session.finishDetailed(samples: recording).text
        XCTAssertEqual(decoder.calls.map(\.count), [7, 40])
        XCTAssertEqual(text, "40")
    }

    func testAnEarlyFailureIsRetriedAtStop() async throws {
        let decoder = FakeWindowDecoder(failsFirst: true)
        let session = decoder.session()
        feed(session, recording[..<18], by: 18)
        try await decoder.waitForCalls(1)
        let text = try await session.finishDetailed(samples: Array(recording[..<18])).text
        XCTAssertEqual(decoder.calls.map(\.count), [7, 18])
        XCTAssertEqual(text, "18")
    }

    func testAFailureAtStopIsReported() async throws {
        let decoder = FakeWindowDecoder(failsFirst: true)
        let session = decoder.session()
        do {
            _ = try await session.finishDetailed(samples: Array(recording[..<5]))
            XCTFail("expected an error")
        } catch let error as TranscriptionError {
            guard case .inferenceFailed = error else { return XCTFail("\(error)") }
        }
    }

    func testCancellingReportsWhetherTheEngineIsBusy() async throws {
        let idle = FakeWindowDecoder()
        XCTAssertFalse(idle.session().cancel())

        let busy = FakeWindowDecoder(holdsFirst: true)
        let session = busy.session()
        feed(session, recording[..<18], by: 18)
        try await busy.waitForCalls(1)
        XCTAssertTrue(session.cancel())
        busy.release()
        do {
            _ = try await session.finishDetailed(samples: recording)
            XCTFail("expected CancellationError")
        } catch is CancellationError {}
        XCTAssertEqual(busy.calls.count, 1, "nothing may start after a cancel")
        XCTAssertEqual(busy.finished, 1)
    }

    private func feed(_ session: WindowedTranscriptionSession, _ samples: ArraySlice<Float>, by step: Int) {
        for start in stride(from: 0, to: samples.count, by: step) {
            session.append(Array(samples[start..<min(start + step, samples.count)]), at: start)
        }
    }
}

private final class FakeWindowDecoder: Sendable {
    private struct State {
        var calls: [[Float]] = []
        var finished = 0
        var released = false
    }
    private let state = OSAllocatedUnfairLock(initialState: State())
    private let failsFirst: Bool
    private let holdsFirst: Bool

    init(failsFirst: Bool = false, holdsFirst: Bool = false) {
        self.failsFirst = failsFirst
        self.holdsFirst = holdsFirst
    }

    var calls: [[Float]] { state.withLock { $0.calls } }
    var finished: Int { state.withLock { $0.finished } }
    func release() { state.withLock { $0.released = true } }

    func session(limit: Int = 32) -> WindowedTranscriptionSession {
        WindowedTranscriptionSession(
            windows: .init(length: 7, hop: 5, limit: limit),
            decode: { [self] samples in
                let count = state.withLock { st in
                    st.calls.append(samples)
                    return st.calls.count
                }
                if count == 1, failsFirst { throw TranscriptionError.inferenceFailed("test") }
                // Ignores cancellation, like a native model call.
                while count == 1, holdsFirst, !state.withLock({ $0.released }) { await Task.yield() }
                return .unscored("\(samples.count)")
            },
            onFinished: { [self] in state.withLock { $0.finished += 1 } }
        )
    }

    func waitForCalls(_ count: Int) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while calls.count < count {
            guard ContinuousClock.now < deadline else { return XCTFail("only \(calls.count) calls of \(count)") }
            try await Task.sleep(for: .milliseconds(1))
        }
    }
}
