import AppKit
import XCTest

/// "Near Cursor" dwell and catch-up: the pure halves of the follow, so the feel can be pinned
/// without a window or a display link.
final class PillCursorFollowTests: XCTestCase {

    /// The drawn pill sits above the pointer, as `cursorOrigin` places it.
    private let pillRect = CGRect(x: 40, y: 124, width: 120, height: 40)
    private let rest = CGPoint(x: 100, y: 100)

    private func settledDwell() -> PillCursorDwell {
        var dwell = PillCursorDwell()
        dwell.update(mouse: rest, time: 0, pillRect: pillRect)
        dwell.update(mouse: rest, time: 0.31, pillRect: pillRect)
        XCTAssertTrue(dwell.isSettled)
        return dwell
    }

    func testRestingPointerSettlesAfterTheDwell() {
        var dwell = PillCursorDwell()
        for time in [0, 0.1, 0.2] {
            dwell.update(mouse: rest, time: time, pillRect: pillRect)
            XCTAssertFalse(dwell.isSettled, "settled too early at \(time)")
        }
        dwell.update(mouse: rest, time: 0.31, pillRect: pillRect)
        XCTAssertTrue(dwell.isSettled)
    }

    func testDriftUnderThreePointsStillCounts() {
        var dwell = PillCursorDwell()
        let samples: [(CGFloat, TimeInterval)] = [(0, 0), (2, 0.08), (-2, 0.16), (2, 0.24), (-2, 0.31)]
        for (offset, time) in samples {
            dwell.update(mouse: CGPoint(x: rest.x + offset, y: rest.y), time: time, pillRect: pillRect)
        }
        XCTAssertTrue(dwell.isSettled)
    }

    func testMovingPointerNeverSettles() {
        var dwell = PillCursorDwell()
        for step in 0..<20 {
            let mouse = CGPoint(x: rest.x + CGFloat(step) * 5, y: rest.y)
            dwell.update(mouse: mouse, time: Double(step) * 0.1, pillRect: pillRect)
            XCTAssertFalse(dwell.isSettled, "settled while moving at step \(step)")
        }
    }

    func testReachingForThePillDoesNotRelease() {
        var dwell = settledDwell()
        dwell.update(mouse: CGPoint(x: pillRect.midX, y: pillRect.midY), time: 0.5, pillRect: pillRect)
        XCTAssertTrue(dwell.isSettled, "the pointer on the pill must not release it")
        dwell.update(mouse: CGPoint(x: pillRect.maxX + 30, y: pillRect.midY), time: 0.6, pillRect: pillRect)
        XCTAssertTrue(dwell.isSettled, "30 pt from the pill is still reaching for it")
    }

    func testMovingAwayReleases() {
        var dwell = settledDwell()
        dwell.update(mouse: CGPoint(x: pillRect.midX, y: pillRect.minY - 81), time: 0.5, pillRect: pillRect)
        XCTAssertFalse(dwell.isSettled)
    }

    func testCatchUpCoversMostOfTheDistanceIn200ms() {
        let target = CGPoint(x: 100, y: 0)
        var point = CGPoint.zero
        var locked = false
        for _ in 0..<12 {
            (point, locked) = PillCursorCatchUp.step(from: point, to: target, dt: 1.0 / 60.0)
        }
        XCTAssertGreaterThan(point.x, 95)

        var steps = 12
        while !locked, steps < 30 {
            (point, locked) = PillCursorCatchUp.step(from: point, to: target, dt: 1.0 / 60.0)
            steps += 1
        }
        XCTAssertTrue(locked, "catch-up must lock 1:1 within 30 frames")
        XCTAssertEqual(point, target)
    }

    func testCatchUpIgnoresStalls() {
        let target = CGPoint(x: 100, y: 0)
        let stalled = PillCursorCatchUp.step(from: .zero, to: target, dt: 5)
        let capped = PillCursorCatchUp.step(from: .zero, to: target, dt: 0.1)
        XCTAssertEqual(stalled.point, capped.point)
        XCTAssertEqual(stalled.locked, capped.locked)

        let backwards = PillCursorCatchUp.step(from: .zero, to: target, dt: -1)
        XCTAssertEqual(backwards.point, .zero)
        XCTAssertFalse(backwards.locked)
    }
}
