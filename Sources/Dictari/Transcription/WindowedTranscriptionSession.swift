// WindowedTranscriptionSession.swift
// Dictari — decodes the full windows of a long dictation while the user is still speaking.
//
// Cohere reads long audio in 35 s windows that start every 30 s and joins them on the 5 s they
// share. A window that is full does not change any more, so it can be decoded at once and kept;
// at stop only the last, partial one is left. The text is the one a single pass over the whole
// recording gives, because it is the same windows and the same join. Nothing is cut at a pause
// and nothing under 35 s is decoded early, so no scrap of silence is ever read on its own.

import Foundation
import os

/// Work done on a dictation before it ends. `finishDetailed` returns the text of the whole
/// recording whatever happened to that work, so the coordinator treats every kind alike.
protocol IncrementalTranscriptionSession: AnyObject, Sendable {
    /// `offset` is the position of `samples` in the recording.
    func append(_ samples: [Float], at offset: Int)
    /// `samples` is the whole recording, the only audio the text may come from.
    func finishDetailed(samples: [Float]) async throws -> TranscriptionOutput
    /// Returns whether a native call still owns the engine.
    @discardableResult func cancel() -> Bool
}

extension BackgroundTranscriptionSession: IncrementalTranscriptionSession {}

final class WindowedTranscriptionSession: IncrementalTranscriptionSession, @unchecked Sendable {
    /// Decodes a recording, or as much of it as there is, and remembers its full windows.
    typealias Decode = @Sendable (_ samples: [Float]) async throws -> TranscriptionOutput

    struct Windows: Sendable {
        var length = 35 * 16_000
        var hop = 30 * 16_000
        /// How many are decoded early. The decoder must be able to remember them all: past its
        /// limit it would forget the first ones and read everything again at every step.
        var limit: Int
    }

    private struct State {
        var samples: [Float] = []
        var readyWindows = 0
        var feedBroken = false
        var accepting = true
        var cancelled = false
        var inferenceRunning = false
        var finalSamples: [Float]?
    }

    private let state = OSAllocatedUnfairLock(initialState: State())
    private let windows: Windows
    private let wake: AsyncStream<Void>.Continuation
    private let worker = OSAllocatedUnfairLock<Task<TranscriptionOutput, Error>?>(initialState: nil)

    init(windows: Windows, decode: @escaping Decode, onFinished: @escaping @Sendable () -> Void) {
        self.windows = windows
        let (signals, wake) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        self.wake = wake
        let task = Task.detached(priority: .userInitiated) { [self] in
            defer { onFinished() }
            return try await run(signals, decode: decode)
        }
        worker.withLock { $0 = task }
    }

    func append(_ samples: [Float], at offset: Int) {
        let filledAWindow = state.withLock { st in
            guard st.accepting, !st.feedBroken, st.readyWindows < windows.limit else { return false }
            guard offset == st.samples.count else {
                // Windows decoded from here on would not match the recording. The ones before do.
                st.feedBroken = true
                st.samples = []
                return false
            }
            st.samples.append(contentsOf: samples)
            let before = st.readyWindows
            while st.readyWindows < windows.limit, st.samples.count >= end(ofWindow: st.readyWindows) {
                st.readyWindows += 1
            }
            return st.readyWindows > before
        }
        if filledAWindow { wake.yield() }
    }

    func finishDetailed(samples: [Float]) async throws -> TranscriptionOutput {
        state.withLock { st in
            guard st.accepting else { return }
            st.accepting = false
            st.finalSamples = samples
            st.samples = []
        }
        wake.finish()
        return try await withTaskCancellationHandler {
            guard let task = worker.withLock({ $0 }) else { throw CancellationError() }
            return try await task.value
        } onCancel: {
            self.cancel()
        }
    }

    @discardableResult
    func cancel() -> Bool {
        let running = state.withLock { st in
            st.cancelled = true
            st.accepting = false
            st.samples = []
            return st.inferenceRunning
        }
        wake.finish()
        worker.withLock { $0 }?.cancel()
        return running
    }

    private func end(ofWindow index: Int) -> Int { windows.length + index * windows.hop }

    private func run(_ signals: AsyncStream<Void>, decode: @escaping Decode) async throws -> TranscriptionOutput {
        var decoded = 0
        var gaveUp = false
        for await _ in signals {
            // One window at a time, in order, until it has caught up with the speech.
            while !gaveUp, let audio = nextWindow(after: decoded) {
                do {
                    _ = try await tracked(audio, decode)
                    decoded += 1
                } catch {
                    if state.withLock({ $0.cancelled }) || Task.isCancelled { throw CancellationError() }
                    // Not the user's problem yet: the whole recording is read at stop.
                    gaveUp = true
                }
            }
        }
        guard let samples = state.withLock({ st in
            defer { st.finalSamples = nil }
            return st.cancelled ? nil : st.finalSamples
        }) else { throw CancellationError() }
        return try await tracked(samples, decode)
    }

    /// The recording up to the end of the next full window; nil when there is none, or at stop.
    private func nextWindow(after decoded: Int) -> [Float]? {
        state.withLock { st in
            guard st.accepting, !st.feedBroken, decoded < st.readyWindows else { return nil }
            return Array(st.samples[..<end(ofWindow: decoded)])
        }
    }

    private func tracked(_ samples: [Float], _ decode: Decode) async throws -> TranscriptionOutput {
        try state.withLock { st in
            guard !st.cancelled, !Task.isCancelled else { throw CancellationError() }
            st.inferenceRunning = true
        }
        defer { state.withLock { $0.inferenceRunning = false } }
        let output = try await decode(samples)
        guard !state.withLock({ $0.cancelled }), !Task.isCancelled else { throw CancellationError() }
        return output
    }
}
