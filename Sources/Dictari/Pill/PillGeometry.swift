import Foundation

/// The drawn pill's dimensions. The cursor clamp, host hit area and SwiftUI states share this
/// table so a new visible state cannot silently use the default capsule width at a screen edge.
enum PillGeometry {
    static let idleWidth: CGFloat = 62
    static let expandedMenuWidth: CGFloat = 144
    static let orbWidth: CGFloat = 38
    /// Recording grows into an explicit three-part control: cancel, live feedback, finish.
    /// Expanded adds transcript context. The orb stays a disc: a click finishes, Escape cancels.
    static let listeningWidth: CGFloat = 150
    static let expandedListeningWidth: CGFloat = 276
    static let listeningHeight: CGFloat = 40
    /// Compact, with "No sound yet" between the two buttons. Expanded already has the room.
    static let noSoundListeningWidth: CGFloat = 204
    static let transcribingWidth: CGFloat = 70
    /// Fits "Transcription en cours", the longest of the eight translations.
    static let expandedTranscribingWidth: CGFloat = 176
    static let insertedWidth: CGFloat = 58
    static let pastedUnverifiedWidth: CGFloat = 74
    static let submitFailedWidth: CGFloat = 124
    static let writingPromptHeight: CGFloat = 62
    /// Room for a two-line preview beside three 28 pt actions (Improve, Copy, Close).
    static let transcriptWidth: CGFloat = 290
    static let expandedTranscriptWidth: CGFloat = 360
    static let collapsedTranscriptHeight: CGFloat = 52
    static let expandedTranscriptHeight: CGFloat = 220
    /// Conversation card with a short transcript: the listening controls over two lines of text.
    static let conversationCompactHeight: CGFloat = 104
    static let errorWidth: CGFloat = 260
    /// A failure, Undo and Try again: a short sentence, with or without a button. One width for all
    /// languages, so the longer sentences wrap onto a second line instead of losing their end. One
    /// height, so a failure only widens when its button appears.
    static let messageHeight: CGFloat = 36
    static let offerButtonPadding: CGFloat = 11
    static let horizontalInset: CGFloat = 12
    static let verticalInset: CGFloat = 8
    static let panelSize = CGSize(
        width: expandedTranscriptWidth + horizontalInset * 2,
        height: expandedTranscriptHeight + verticalInset * 2
    )

    static func offerWidth(_ offer: PillOffer) -> CGFloat {
        switch offer {
        case .undoDiscard: return 176
        case .retryTranscription: return 300
        }
    }

    static func visibleWidth(
        state: DictationState,
        style: PillStyle,
        isExpanded: Bool,
        transcriptExpanded: Bool = false,
        conversation: ConversationPillLayout = .none,
        insertedTranscript: Bool = false
    ) -> CGFloat {
        switch state {
        case .idle, .cancelled:
            return isExpanded ? expandedMenuWidth : (style == .orb ? orbWidth : idleWidth)
        case .listening where conversation != .none:
            return expandedTranscriptWidth
        case .listening:
            switch style {
            case .compact: return listeningWidth
            case .expanded: return expandedListeningWidth
            case .orb: return orbWidth
            }
        case .transcribing:
            // The orb stays a disc for the whole dictation; the dots fit inside it.
            if style == .orb { return orbWidth }
            return style == .expanded ? expandedTranscribingWidth : transcribingWidth
        case .success(let kind) where insertedTranscript && InsertedTranscriptPolicy.canShow(kind):
            return transcriptExpanded ? expandedTranscriptWidth : transcriptWidth
        case .success(.inserted): return insertedWidth
        case .success(.pastedUnverified): return pastedUnverifiedWidth
        case .success(.submitFailed): return submitFailedWidth
        case .success(.copiedToClipboard):
            return transcriptExpanded ? expandedTranscriptWidth : transcriptWidth
        case .error: return errorWidth
        }
    }

    static func visibleHeight(
        state: DictationState,
        style: PillStyle,
        idleMenuExpanded: Bool,
        transcriptExpanded: Bool,
        conversation: ConversationPillLayout = .none,
        insertedTranscript: Bool = false
    ) -> CGFloat {
        switch state {
        case .idle, .cancelled:
            if idleMenuExpanded { return 36 }
            return style == .orb ? orbWidth : 26
        case .listening:
            switch conversation {
            case .none: return style == .orb ? orbWidth : listeningHeight
            case .compact: return conversationCompactHeight
            case .expanded: return expandedTranscriptHeight
            }
        case .success(let kind) where insertedTranscript && InsertedTranscriptPolicy.canShow(kind):
            return transcriptExpanded ? expandedTranscriptHeight : collapsedTranscriptHeight
        case .transcribing where style == .orb:
            return orbWidth
        case .transcribing, .success(.inserted), .success(.pastedUnverified),
             .success(.submitFailed):
            return 28
        case .error:
            return messageHeight
        case .success(.copiedToClipboard):
            return transcriptExpanded ? expandedTranscriptHeight : collapsedTranscriptHeight
        }
    }

    /// The shape a hidden pill rests at: entrance grows from it, dismissal contracts to it.
    /// The orb rests as its own disc, so it never passes through a capsule.
    static func restingSize(style: PillStyle) -> CGSize {
        style == .orb ? CGSize(width: orbWidth, height: orbWidth) : CGSize(width: idleWidth, height: 26)
    }

    /// The drawn size, for the view and the controller alike. Kept in one place because the
    /// controller's hit area and clamp drifted from the view once (the inserted-text card).
    static func visibleSize(
        state: DictationState,
        style: PillStyle,
        idleMenuExpanded: Bool,
        transcriptExpanded: Bool,
        conversation: ConversationPillLayout,
        insertedTranscript: Bool,
        writingVisible: Bool,
        writingExpanded: Bool,
        offer: PillOffer?,
        noSoundYet: Bool
    ) -> CGSize {
        if writingVisible {
            return CGSize(width: expandedTranscriptWidth,
                          height: writingExpanded ? expandedTranscriptHeight : writingPromptHeight)
        }
        // Like the other results, it keeps its words in every style, the orb included.
        if let offer { return CGSize(width: offerWidth(offer), height: messageHeight) }
        if noSoundYet, style == .compact { return CGSize(width: noSoundListeningWidth, height: listeningHeight) }
        return CGSize(
            width: visibleWidth(state: state, style: style, isExpanded: idleMenuExpanded,
                                transcriptExpanded: transcriptExpanded, conversation: conversation,
                                insertedTranscript: insertedTranscript),
            height: visibleHeight(state: state, style: style, idleMenuExpanded: idleMenuExpanded,
                                  transcriptExpanded: transcriptExpanded, conversation: conversation,
                                  insertedTranscript: insertedTranscript)
        )
    }

    /// Match SwiftUI's edge alignment in AppKit coordinates. Anchoring inside a fixed host
    /// lets expansion grow away from the screen edge without a simultaneous window jump.
    static func visibleRect(size: CGSize, position: PillPosition) -> CGRect {
        let x: CGFloat
        switch position {
        case .bottomLeading: x = horizontalInset
        case .bottomTrailing: x = panelSize.width - horizontalInset - size.width
        default: x = (panelSize.width - size.width) / 2
        }
        let y = position == .topCenter
            ? panelSize.height - verticalInset - size.height
            : verticalInset
        return CGRect(origin: CGPoint(x: x, y: y), size: size)
    }

    /// NSHostingView is flipped, whereas panel positioning uses AppKit's bottom-left origin.
    /// Centered content hid this distinction; edge-anchored controls need the conversion.
    static func interactiveRect(size: CGSize, position: PillPosition, isFlipped: Bool) -> CGRect {
        let rect = visibleRect(size: size, position: position)
        guard isFlipped else { return rect }
        return CGRect(x: rect.minX, y: panelSize.height - rect.maxY,
                      width: rect.width, height: rect.height)
    }

    /// The transparent host is intentionally much larger than most pill states so animations can
    /// expand without moving their anchor. WindowServer sees that full host, not `NSView.hitTest`,
    /// so only the visible pill's screen-space rectangle may make the panel interactive.
    static func shouldIgnoreMouseEvents(
        mouseLocation: CGPoint,
        interactiveScreenRect: CGRect
    ) -> Bool {
        !interactiveScreenRect.contains(mouseLocation)
    }

    /// The display the drawn pill is on. Not the panel's own screen: most of the tall transparent
    /// panel can hang over a display arranged above, which then claims a pill that is not there.
    static func screenIndex(for drawn: CGRect, frames: [CGRect]) -> Int? {
        frames.firstIndex { $0.contains(CGPoint(x: drawn.midX, y: drawn.midY)) }
    }

    /// Keep a visible frame on screen by shifting it, never resizing it. Used when a frozen
    /// "Near Cursor" pill changes size in place instead of jumping back to the pointer.
    static func clamp(_ rect: CGRect, into bounds: CGRect, margin: CGFloat) -> CGRect {
        var result = rect
        let inner = bounds.insetBy(dx: margin, dy: margin)
        if result.maxX > inner.maxX { result.origin.x = inner.maxX - result.width }
        if result.minX < inner.minX { result.origin.x = inner.minX }
        if result.maxY > inner.maxY { result.origin.y = inner.maxY - result.height }
        if result.minY < inner.minY { result.origin.y = inner.minY }
        return result
    }
}

/// "Near Cursor" keeps the pill just above the pointer, so the pointer can never reach it: the
/// pill moves away as fast as the user approaches. Following stops whenever the pill offers
/// something to click, and whenever the pointer has actually arrived on it. A pointer that rests
/// for a moment also settles the pill (PillCursorDwell), so its controls can be reached; it glides
/// back once the pointer moves on.
enum PillCursorFollowPolicy {
    static func shouldFollow(
        state: DictationState,
        idleMenuExpanded: Bool,
        transcriptExpanded: Bool,
        writingVisible: Bool,
        pointerInsidePill: Bool,
        conversationCardVisible: Bool = false,
        offerVisible: Bool = false
    ) -> Bool {
        // The conversation card carries Copy and a transcript to read; like the copied pill,
        // it must hold still to be reachable.
        if pointerInsidePill || idleMenuExpanded || transcriptExpanded || writingVisible
            || conversationCardVisible || offerVisible {
            return false
        }
        switch state {
        case .success, .error: return false
        case .idle, .listening, .transcribing, .cancelled: return true
        }
    }
}

/// "No sound yet": the microphone was opened and has delivered nothing but exact zeros. Found out
/// only at the end, that is a dictation nobody can get back.
enum NoSoundYetPolicy {
    /// Not in a conversation, whose pill has its own layouts and is meant to sit through silence.
    static func shows(state: DictationState, conversationActive: Bool, inputIsSilent: Bool) -> Bool {
        inputIsSilent && state == .listening && !conversationActive
    }
}

/// "Near Cursor" with "Show text after inserting": a dictation that landed in the focused field
/// still shows what was typed, in the transcript card, where the pill stopped. Inserting is
/// unchanged; the card is a receipt, not a fallback, so it holds for less than the clipboard one.
enum InsertedTranscriptPolicy {
    static let holdSeconds: Double = 4

    /// Only deliveries that put the text somewhere. The clipboard fallback already shows its card;
    /// "Check, then Return" carries its own warning.
    static func canShow(_ kind: DictationState.SuccessKind) -> Bool {
        kind == .inserted || kind == .pastedUnverified
    }

    static func shows(
        state: DictationState,
        position: PillPosition,
        enabled: Bool,
        transcript: String,
        writingVisible: Bool
    ) -> Bool {
        guard position == .cursor, enabled, !writingVisible,
              !transcript.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              case .success(let kind) = state else { return false }
        return canShow(kind)
    }
}

/// "Near Cursor" dwell. A pointer that rests is a pointer that wants to reach the pill, so the
/// pill settles where it is; it lets go once the pointer has clearly moved on elsewhere.
struct PillCursorDwell: Equatable {
    /// Drift still counted as resting: trackpad noise is 1-2 pt.
    static let stillRadius: CGFloat = 3
    static let dwellSeconds: TimeInterval = 0.30
    /// Far enough that reaching for ✕/✓ (24 pt above the pointer) never releases it.
    static let releaseDistance: CGFloat = 80

    private(set) var isSettled = false
    private var anchor: CGPoint?
    private var anchorTime: TimeInterval = 0

    /// Feed one pointer sample. `pillRect` is the drawn pill in screen coordinates.
    mutating func update(mouse: CGPoint, time: TimeInterval, pillRect: CGRect) {
        if isSettled {
            guard Self.distance(from: mouse, to: pillRect) > Self.releaseDistance else { return }
            isSettled = false
            anchor = mouse
            anchorTime = time
            return
        }
        if let anchor, hypot(mouse.x - anchor.x, mouse.y - anchor.y) <= Self.stillRadius {
            if time - anchorTime >= Self.dwellSeconds { isSettled = true }
        } else {
            anchor = mouse
            anchorTime = time
        }
    }

    mutating func reset() { self = PillCursorDwell() }

    static func distance(from point: CGPoint, to rect: CGRect) -> CGFloat {
        let dx = max(rect.minX - point.x, 0, point.x - rect.maxX)
        let dy = max(rect.minY - point.y, 0, point.y - rect.maxY)
        return hypot(dx, dy)
    }
}

/// Resuming the follow glides to the pointer instead of jumping there, then locks 1:1.
enum PillCursorCatchUp {
    /// About 200 ms to cover 98% of any distance: quick enough to read as "following".
    static let timeConstant: TimeInterval = 0.05
    static let lockDistance: CGFloat = 0.5

    static func step(from current: CGPoint, to target: CGPoint,
                     dt: TimeInterval) -> (point: CGPoint, locked: Bool) {
        // A stalled frame (debugger, sleep) must not turn into one big jump or a negative step.
        let clamped = min(max(dt, 0), 0.1)
        let k = CGFloat(1 - exp(-clamped / timeConstant))
        let next = CGPoint(x: current.x + (target.x - current.x) * k,
                           y: current.y + (target.y - current.y) * k)
        if hypot(target.x - next.x, target.y - next.y) < lockDistance { return (target, true) }
        return (next, false)
    }
}
