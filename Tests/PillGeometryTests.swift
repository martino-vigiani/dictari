import AppKit
import XCTest

final class PillGeometryTests: XCTestCase {

    private let panelSize = CGSize(width: 384, height: 236)
    private let collapsedTranscriptSize = CGSize(width: 290, height: 52)
    private let expandedTranscriptSize = CGSize(width: 360, height: 220)
    private let horizontalMargin: CGFloat = 12
    private let verticalMargin: CGFloat = 8

    /// Regression: near the top of a display with another one above it, most of the transparent
    /// panel is on the upper display, and the pill glided up there on success.
    func testThePillIsOnTheDisplayItsDrawnPartIsOn() {
        let lower = CGRect(x: 0, y: 0, width: 1440, height: 900)
        let upper = CGRect(x: 0, y: 900, width: 2560, height: 1440)
        let origin = CGPoint(x: 508, y: 811)
        let drawn = PillGeometry.visibleRect(size: CGSize(width: 58, height: 28), position: .cursor)
            .offsetBy(dx: origin.x, dy: origin.y)
        let panel = CGRect(origin: origin, size: PillGeometry.panelSize)
        XCTAssertGreaterThan(panel.intersection(upper).height, panel.intersection(lower).height)

        XCTAssertEqual(PillGeometry.screenIndex(for: drawn, frames: [lower, upper]), 0)
        XCTAssertEqual(PillGeometry.screenIndex(for: drawn, frames: [upper, lower]), 1)
        XCTAssertNil(PillGeometry.screenIndex(for: drawn, frames: [upper]))
    }

    func testTranscriptAndPanelDimensionsMatchTheGeometryContract() {
        XCTAssertEqual(PillGeometry.transcriptWidth, 290)
        XCTAssertEqual(PillGeometry.expandedTranscriptWidth, 360)
        XCTAssertEqual(PillGeometry.collapsedTranscriptHeight, 52)
        XCTAssertEqual(PillGeometry.expandedTranscriptHeight, 220)
        XCTAssertEqual(PillGeometry.panelSize, panelSize)
    }

    func testVisibleWidthMapsEveryStateAndStyle() {
        for style in PillStyle.allCases {
            let idleWidth = style == .orb ? PillGeometry.orbWidth : PillGeometry.idleWidth
            XCTAssertEqual(
                PillGeometry.visibleWidth(state: .idle, style: style, isExpanded: false),
                idleWidth,
                "idle width mismatch for \(style)"
            )
            XCTAssertEqual(
                PillGeometry.visibleWidth(state: .cancelled, style: style, isExpanded: false),
                idleWidth,
                "cancelled width mismatch for \(style)"
            )
            XCTAssertEqual(
                PillGeometry.visibleWidth(state: .idle, style: style, isExpanded: true),
                PillGeometry.expandedMenuWidth,
                "expanded menu width mismatch for \(style)"
            )

            let listeningWidth: CGFloat
            switch style {
            case .compact: listeningWidth = PillGeometry.listeningWidth
            case .expanded: listeningWidth = PillGeometry.expandedListeningWidth
            case .orb: listeningWidth = PillGeometry.orbWidth
            }
            XCTAssertEqual(
                PillGeometry.visibleWidth(state: .listening, style: style, isExpanded: false),
                listeningWidth,
                "listening width mismatch for \(style)"
            )

            let transcribingWidth: CGFloat
            switch style {
            case .compact: transcribingWidth = PillGeometry.transcribingWidth
            case .expanded: transcribingWidth = PillGeometry.expandedTranscribingWidth
            case .orb: transcribingWidth = PillGeometry.orbWidth
            }
            XCTAssertEqual(
                PillGeometry.visibleWidth(state: .transcribing, style: style, isExpanded: false),
                transcribingWidth,
                "transcribing width mismatch for \(style)"
            )

            for state in [
                DictationState.success(.inserted),
                .success(.pastedUnverified),
                .success(.submitFailed),
                .error("failure")
            ] {
                let expectedWidth: CGFloat
                switch state {
                case .success(.inserted): expectedWidth = PillGeometry.insertedWidth
                case .success(.pastedUnverified): expectedWidth = PillGeometry.pastedUnverifiedWidth
                case .success(.submitFailed): expectedWidth = PillGeometry.submitFailedWidth
                case .error: expectedWidth = PillGeometry.errorWidth
                default: XCTFail("unexpected state in fixed-width geometry cases"); continue
                }
                XCTAssertEqual(
                    PillGeometry.visibleWidth(state: state, style: style, isExpanded: false),
                    expectedWidth,
                    "fixed width mismatch for \(state) / \(style)"
                )
            }
        }
    }

    func testVisibleWidthUsesExpandedTranscriptWidthOnlyForExpandedClipboardTranscript() {
        let state = DictationState.success(.copiedToClipboard)

        XCTAssertEqual(
            PillGeometry.visibleWidth(state: state, style: .compact, isExpanded: false),
            290
        )
        XCTAssertEqual(
            PillGeometry.visibleWidth(
                state: state,
                style: .compact,
                isExpanded: false,
                transcriptExpanded: true
            ),
            360
        )
        XCTAssertEqual(
            PillGeometry.visibleWidth(
                state: state,
                style: .expanded,
                isExpanded: true,
                transcriptExpanded: true
            ),
            360
        )
    }

    func testVisibleHeightMapsEveryStateAndStyle() {
        for style in PillStyle.allCases {
            let idleHeight = style == .orb ? PillGeometry.orbWidth : 26
            XCTAssertEqual(
                PillGeometry.visibleHeight(
                    state: .idle,
                    style: style,
                    idleMenuExpanded: false,
                    transcriptExpanded: false
                ),
                idleHeight,
                "idle height mismatch for \(style)"
            )
            XCTAssertEqual(
                PillGeometry.visibleHeight(
                    state: .cancelled,
                    style: style,
                    idleMenuExpanded: true,
                    transcriptExpanded: false
                ),
                36,
                "expanded menu height mismatch for \(style)"
            )

            XCTAssertEqual(
                PillGeometry.visibleHeight(
                    state: .listening,
                    style: style,
                    idleMenuExpanded: false,
                    transcriptExpanded: false
                ),
                style == .orb ? PillGeometry.orbWidth : PillGeometry.listeningHeight,
                "listening height mismatch for \(style)"
            )

            for state in [
                DictationState.transcribing,
                .success(.inserted),
                .success(.pastedUnverified),
                .success(.submitFailed)
            ] {
                XCTAssertEqual(
                    PillGeometry.visibleHeight(
                        state: state,
                        style: style,
                        idleMenuExpanded: false,
                        transcriptExpanded: false
                    ),
                    state == .transcribing && style == .orb ? PillGeometry.orbWidth : 28,
                    "fixed height mismatch for \(state) / \(style)"
                )
            }
            XCTAssertEqual(
                PillGeometry.visibleHeight(state: .error("failure"), style: style,
                                           idleMenuExpanded: false, transcriptExpanded: false),
                PillGeometry.messageHeight,
                "a failure needs two lines in German and Russian (\(style))"
            )
        }

        let transcriptState = DictationState.success(.copiedToClipboard)
        XCTAssertEqual(
            PillGeometry.visibleHeight(
                state: transcriptState,
                style: .compact,
                idleMenuExpanded: false,
                transcriptExpanded: false
            ),
            52
        )
        XCTAssertEqual(
            PillGeometry.visibleHeight(
                state: transcriptState,
                style: .compact,
                idleMenuExpanded: false,
                transcriptExpanded: true
            ),
            220
        )
    }

    func testOrbRestsAsADiscAndOtherStylesAsTheCapsule() {
        XCTAssertEqual(PillGeometry.restingSize(style: .orb),
                       CGSize(width: PillGeometry.orbWidth, height: PillGeometry.orbWidth))
        XCTAssertEqual(PillGeometry.restingSize(style: .compact), CGSize(width: 62, height: 26))
        XCTAssertEqual(PillGeometry.restingSize(style: .expanded), CGSize(width: 62, height: 26))
    }

    func testVisibleRectFitsInsidePanelWithRequiredMarginsForEveryPreset() {
        let positions = PillPosition.allCases
        let sizes = [
            collapsedTranscriptSize,
            expandedTranscriptSize,
            CGSize(width: PillGeometry.expandedMenuWidth, height: 36),
            CGSize(width: PillGeometry.orbWidth, height: PillGeometry.orbWidth)
        ]

        for size in sizes {
            for position in positions {
                let rect = PillGeometry.visibleRect(size: size, position: position)

                XCTAssertEqual(rect.size, size, "size changed for \(position)")
                XCTAssertGreaterThanOrEqual(
                    rect.minX,
                    horizontalMargin,
                    "left margin violated for \(position)"
                )
                XCTAssertLessThanOrEqual(
                    rect.maxX,
                    panelSize.width - horizontalMargin,
                    "right margin violated for \(position)"
                )
                XCTAssertGreaterThanOrEqual(
                    rect.minY,
                    verticalMargin,
                    "bottom margin violated for \(position)"
                )
                XCTAssertLessThanOrEqual(
                    rect.maxY,
                    panelSize.height - verticalMargin,
                    "top margin violated for \(position)"
                )
            }
        }
    }

    func testVisibleRectKeepsPresetAnchorsStableWhenTranscriptExpands() {
        for position in PillPosition.allCases {
            let collapsed = PillGeometry.visibleRect(
                size: collapsedTranscriptSize,
                position: position
            )
            let expanded = PillGeometry.visibleRect(
                size: expandedTranscriptSize,
                position: position
            )

            switch position {
            case .bottomLeading:
                XCTAssertEqual(collapsed.minX, horizontalMargin)
                XCTAssertEqual(expanded.minX, horizontalMargin)
                XCTAssertEqual(collapsed.minY, verticalMargin)
                XCTAssertEqual(expanded.minY, verticalMargin)
            case .bottomTrailing:
                XCTAssertEqual(collapsed.maxX, panelSize.width - horizontalMargin)
                XCTAssertEqual(expanded.maxX, panelSize.width - horizontalMargin)
                XCTAssertEqual(collapsed.minY, verticalMargin)
                XCTAssertEqual(expanded.minY, verticalMargin)
            case .bottomCenter, .cursor:
                XCTAssertEqual(collapsed.midX, panelSize.width / 2)
                XCTAssertEqual(expanded.midX, panelSize.width / 2)
                XCTAssertEqual(collapsed.minY, verticalMargin)
                XCTAssertEqual(expanded.minY, verticalMargin)
            case .topCenter:
                XCTAssertEqual(collapsed.midX, panelSize.width / 2)
                XCTAssertEqual(expanded.midX, panelSize.width / 2)
                XCTAssertEqual(collapsed.maxY, panelSize.height - verticalMargin)
                XCTAssertEqual(expanded.maxY, panelSize.height - verticalMargin)
            }
        }
    }

    func testInteractiveRectMatchesVisibleRectForAnUnflippedHost() {
        let sizes = [collapsedTranscriptSize, expandedTranscriptSize]

        for size in sizes {
            for position in PillPosition.allCases {
                XCTAssertEqual(
                    PillGeometry.interactiveRect(size: size, position: position, isFlipped: false),
                    PillGeometry.visibleRect(size: size, position: position),
                    "unflipped host changed the \(position) rect"
                )
            }
        }
    }

    func testInteractiveRectMirrorsAppKitYCoordinatesForAFlippedHost() {
        let sizes = [collapsedTranscriptSize, expandedTranscriptSize]

        for size in sizes {
            for position in PillPosition.allCases {
                let visible = PillGeometry.visibleRect(size: size, position: position)
                let interactive = PillGeometry.interactiveRect(
                    size: size,
                    position: position,
                    isFlipped: true
                )

                XCTAssertEqual(interactive.minX, visible.minX)
                XCTAssertEqual(interactive.width, visible.width)
                XCTAssertEqual(interactive.height, visible.height)
                XCTAssertEqual(interactive.minY, panelSize.height - visible.maxY)
                XCTAssertEqual(interactive.maxY, panelSize.height - visible.minY)
            }
        }
    }

    func testTransparentPanelAreaIgnoresMouseEventsOutsideVisiblePill() {
        let visiblePillOnScreen = CGRect(x: 820, y: 940, width: 150, height: 40)

        XCTAssertFalse(PillGeometry.shouldIgnoreMouseEvents(
            mouseLocation: CGPoint(x: visiblePillOnScreen.midX, y: visiblePillOnScreen.midY),
            interactiveScreenRect: visiblePillOnScreen
        ))
        XCTAssertTrue(PillGeometry.shouldIgnoreMouseEvents(
            mouseLocation: CGPoint(x: visiblePillOnScreen.midX, y: visiblePillOnScreen.minY - 80),
            interactiveScreenRect: visiblePillOnScreen
        ))
        XCTAssertTrue(PillGeometry.shouldIgnoreMouseEvents(
            mouseLocation: CGPoint(x: visiblePillOnScreen.maxX + 1, y: visiblePillOnScreen.midY),
            interactiveScreenRect: visiblePillOnScreen
        ))
    }

    // MARK: - Near Cursor follow

    private func follows(_ state: DictationState, menu: Bool = false, expanded: Bool = false,
                         writing: Bool = false, inside: Bool = false) -> Bool {
        PillCursorFollowPolicy.shouldFollow(
            state: state, idleMenuExpanded: menu, transcriptExpanded: expanded,
            writingVisible: writing, pointerInsidePill: inside
        )
    }

    func testCursorFollowFreezesOnActionableStates() {
        XCTAssertTrue(follows(.idle))
        XCTAssertTrue(follows(.listening))
        XCTAssertTrue(follows(.transcribing))
        XCTAssertFalse(follows(.success(.copiedToClipboard)))
        XCTAssertFalse(follows(.success(.inserted)))
        XCTAssertFalse(follows(.error("x")))
    }

    func testCursorFollowFreezesWhileControlsOrPointerAreOnThePill() {
        XCTAssertFalse(follows(.idle, menu: true))
        XCTAssertFalse(follows(.idle, expanded: true))
        XCTAssertFalse(follows(.idle, writing: true))
        XCTAssertFalse(follows(.listening, inside: true))
    }

    func testClampShiftsWithoutResizing() {
        let bounds = CGRect(x: 0, y: 0, width: 1000, height: 800)
        let offRight = CGRect(x: 900, y: 100, width: 290, height: 52)
        let clamped = PillGeometry.clamp(offRight, into: bounds, margin: 6)
        XCTAssertEqual(clamped.size, offRight.size)
        XCTAssertEqual(clamped.maxX, 994)
        XCTAssertEqual(clamped.minY, 100)

        let offTop = CGRect(x: 10, y: 700, width: 360, height: 220)
        let clampedTop = PillGeometry.clamp(offTop, into: bounds, margin: 6)
        XCTAssertEqual(clampedTop.maxY, 794)
        XCTAssertEqual(clampedTop.minX, 10)

        let inside = CGRect(x: 100, y: 100, width: 62, height: 26)
        XCTAssertEqual(PillGeometry.clamp(inside, into: bounds, margin: 6), inside)
    }
}

/// "Near Cursor" + "Show text after inserting": the inserted text is shown as a receipt.
final class InsertedTranscriptPolicyTests: XCTestCase {

    private func shows(
        _ state: DictationState, position: PillPosition = .cursor, enabled: Bool = true,
        transcript: String = "Ciao, ci vediamo domani.", writing: Bool = false
    ) -> Bool {
        InsertedTranscriptPolicy.shows(state: state, position: position, enabled: enabled,
                                       transcript: transcript, writingVisible: writing)
    }

    func testInsertedTextIsShownNearTheCursor() {
        XCTAssertTrue(shows(.success(.inserted)))
        XCTAssertTrue(shows(.success(.pastedUnverified)))
    }

    func testOnlyNearTheCursorAndOnlyWhenEnabled() {
        for position in PillPosition.allCases where position != .cursor {
            XCTAssertFalse(shows(.success(.inserted), position: position), "\(position)")
        }
        XCTAssertFalse(shows(.success(.inserted), enabled: false))
    }

    func testOtherOutcomesKeepTheirOwnPresentation() {
        XCTAssertFalse(shows(.success(.copiedToClipboard)))
        XCTAssertFalse(shows(.success(.submitFailed)))
        XCTAssertFalse(shows(.listening))
        XCTAssertFalse(shows(.error("x")))
        XCTAssertFalse(shows(.idle))
    }

    func testEmptyTranscriptOrWritingCardShowsNothing() {
        XCTAssertFalse(shows(.success(.inserted), transcript: "  \n"))
        XCTAssertFalse(shows(.success(.inserted), writing: true))
    }

    func testGeometryUsesTheTranscriptCard() {
        for style in PillStyle.allCases {
            XCTAssertEqual(PillGeometry.visibleWidth(state: .success(.inserted), style: style, isExpanded: false,
                                                     insertedTranscript: true), PillGeometry.transcriptWidth)
            XCTAssertEqual(PillGeometry.visibleHeight(state: .success(.pastedUnverified), style: style,
                                                      idleMenuExpanded: false, transcriptExpanded: true,
                                                      insertedTranscript: true), PillGeometry.expandedTranscriptHeight)
            // Without the receipt the confirmations keep their small sizes.
            XCTAssertEqual(PillGeometry.visibleWidth(state: .success(.inserted), style: style, isExpanded: false),
                           PillGeometry.insertedWidth)
            // The flag never resizes a state that cannot carry the receipt.
            XCTAssertEqual(PillGeometry.visibleWidth(state: .success(.submitFailed), style: style, isExpanded: false,
                                                     insertedTranscript: true), PillGeometry.submitFailedWidth)
        }
    }

    func testVisibleSizeCarriesTheReceiptForTheController() {
        let size = PillGeometry.visibleSize(
            state: .success(.inserted), style: .compact, idleMenuExpanded: false,
            transcriptExpanded: false, conversation: .none, insertedTranscript: true,
            writingVisible: false, writingExpanded: false, offer: nil, noSoundYet: false)
        XCTAssertEqual(size, CGSize(width: PillGeometry.transcriptWidth,
                                    height: PillGeometry.collapsedTranscriptHeight))
        let writing = PillGeometry.visibleSize(
            state: .success(.inserted), style: .compact, idleMenuExpanded: false,
            transcriptExpanded: false, conversation: .none, insertedTranscript: true,
            writingVisible: true, writingExpanded: true, offer: nil, noSoundYet: false)
        XCTAssertEqual(writing, CGSize(width: PillGeometry.expandedTranscriptWidth,
                                       height: PillGeometry.expandedTranscriptHeight))
    }

    func testReceiptIsShorterThanTheClipboardCard() {
        XCTAssertLessThan(InsertedTranscriptPolicy.holdSeconds, TranscriptPillPolicy.collapsedHoldSeconds)
    }

    func testOlderSettingsDefaultToShowingTheText() throws {
        var data = SettingsData()
        data.showTextNearCursor = nil
        let decoded = try JSONDecoder().decode(SettingsData.self, from: JSONEncoder().encode(data))
        XCTAssertTrue(decoded.showsTextNearCursor)
    }
}
