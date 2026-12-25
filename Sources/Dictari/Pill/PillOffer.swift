// PillOffer.swift
// Dictari — the one way back the pill offers when words were about to be lost.
//
// Pure decisions only: the coordinator owns the recordings, the view draws the button.

import Foundation

/// Undo after a cancelled dictation, or Try again after a failed one. It is shown beside
/// `.cancelled` and `.error`, not as a state of its own: Escape stays free for the app in front,
/// and the shortcut starts a new dictation, exactly as they do without it.
enum PillOffer: Equatable, Sendable {
    case undoDiscard
    case retryTranscription

    /// How long it stays, and how long it stays again once the pointer has left it.
    var holdSeconds: Double {
        switch self {
        case .undoDiscard: return 5
        case .retryTranscription: return 6
        }
    }

    /// - Parameter engineIsFree: asked only when a failure is on screen, so the pill does not follow
    ///   the model's state the rest of the time. Undo does not ask: its recording waits for the engine.
    static func resolve(
        state: DictationState,
        hasDiscardedRecording: Bool,
        hasRetryableFailure: Bool,
        engineIsFree: @autoclosure () -> Bool
    ) -> PillOffer? {
        switch state {
        case .cancelled: return hasDiscardedRecording ? .undoDiscard : nil
        case .error: return hasRetryableFailure && engineIsFree() ? .retryTranscription : nil
        case .idle, .listening, .transcribing, .success: return nil
        }
    }

    /// How long a failure stays on the pill. An engine that will be ready within seconds is worth
    /// waiting for: the button appears by itself.
    static func failureHoldSeconds(isRetryable: Bool, engineIsFree: Bool, engineIsBeingPrepared: Bool) -> Double {
        isRetryable && (engineIsFree || engineIsBeingPrepared)
            ? PillOffer.retryTranscription.holdSeconds
            : FeedbackTiming.errorHoldSeconds
    }
}

/// Which cancelled recordings are kept, in memory, for as long as Undo is on the pill.
enum DiscardedRecordingPolicy {
    /// Shorter ones are cancelled on purpose and quicker to say again: they leave without a word.
    static let minimumSeconds: Double = 5

    /// Only an ordinary recording. A conversation has its own end, and a cancelled transcription
    /// is already a second decision.
    static func offersUndo(state: DictationState, conversationActive: Bool, duration: Double) -> Bool {
        state == .listening && !conversationActive && duration >= minimumSeconds
    }

    /// Silence is nothing to give back.
    static func isWorthKeeping(peak: Float) -> Bool {
        peak >= AccidentalSession.silencePeak
    }
}

/// Why a finished recording produced no text, as far as trying again is concerned.
enum DictationFailure: CaseIterable, Sendable {
    case noAudio
    case tooFar
    case modelNotReady
    case noSpeech
    case transcription

    /// The same audio can end differently: the engine is back, or the loudness filter, which a
    /// retry skips, was wrong. Silence stays silence.
    var isWorthRetrying: Bool {
        switch self {
        case .tooFar, .modelNotReady, .transcription: return true
        case .noAudio, .noSpeech: return false
        }
    }
}
