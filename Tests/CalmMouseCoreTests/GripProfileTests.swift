import XCTest
@testable import CalmMouseCore

final class GripProfileTests: XCTestCase {
    func testLearnerAccumulatesRestingAndEdgeBounds() {
        let learner = GripLearner()
        // Initial landing on the thin right edge lip (x = 0.94)
        XCTAssertFalse(learner.handleFrame([TouchSample(id: 1, x: 0.94, y: 0.50, size: 0.6)], at: 1.00))
        // Stationary for 0.45 s -> resting sample + right edge bound update
        XCTAssertTrue(learner.handleFrame([TouchSample(id: 1, x: 0.945, y: 0.502, size: 0.6)], at: 1.45))
        XCTAssertEqual(learner.profile.restingSamples, 1)
        XCTAssertEqual(learner.profile.rightEdgeSamples, 1)
        XCTAssertLessThanOrEqual(learner.profile.effectiveRightEdgeMargin(base: 0.06), 0.08)
        XCTAssertGreaterThan(learner.profile.restingGrid[GripProfile.cellIndex(x: 0.945, y: 0.502)], 0)

        // Normal middle finger resting at x = 0.85 must NOT be counted as an edge graze
        _ = learner.handleFrame([TouchSample(id: 2, x: 0.85, y: 0.60, size: 0.6)], at: 2.00)
        _ = learner.handleFrame([TouchSample(id: 2, x: 0.852, y: 0.601, size: 0.6)], at: 2.45)
        XCTAssertEqual(learner.profile.rightEdgeSamples, 1)
    }

    func testLearnerEstimatesWristScrollTiltAndBlockerStraightensIt() {
        let learner = GripLearner()
        var y = 0.20
        var x = 0.45
        // Simulate 35 upward-right tilted vertical swipes (~10 degrees: dx/dy ≈ 0.176)
        _ = learner.handleFrame([TouchSample(id: 1, x: x, y: y, size: 0.5)], at: 0.0)
        for i in 1...35 {
            y += 0.02
            x += 0.0035
            _ = learner.handleFrame([TouchSample(id: 1, x: x, y: y, size: 0.5)], at: Double(i) * 0.015)
        }
        let tilt = learner.profile.effectiveScrollTiltRadians
        XCTAssertGreaterThan(tilt, 0.10)
        XCTAssertLessThan(tilt, 0.25)

        // Feed a matching tilted ScrollEvent into ScrollBlocker: deltaX should rotate close to 0
        var cfg = BlockerConfig()
        cfg.scrollTiltRadians = tilt
        let blocker = ScrollBlocker(config: cfg)
        let tilted = ScrollEvent(timestamp: 1.0, phase: .began, deltaX: 10 * sin(tilt), deltaY: -10 * cos(tilt))
        guard case .rewrite(let r) = blocker.handleScroll(tilted),
              let ox = r.overrideDeltaX, let oy = r.overrideDeltaY else {
            return XCTFail("expected tilt-compensated rewrite")
        }
        XCTAssertEqual(ox, 0.0, accuracy: 0.05)
        XCTAssertEqual(oy, -10.0, accuracy: 0.05)
    }

    func testLearnerCalibratesClickSplitAndStopsWhenLocked() {
        let learner = GripLearner()
        // Record left clicks around x = 0.28 and right clicks around x = 0.78
        for _ in 0..<12 {
            _ = learner.notePhysicalClick(button: 0, touches: [TouchSample(id: 1, x: 0.28, y: 0.75, size: 1.0)])
            _ = learner.notePhysicalClick(button: 1, touches: [TouchSample(id: 2, x: 0.78, y: 0.75, size: 1.0)])
        }
        let split = learner.profile.effectiveRightClickSplitX
        XCTAssertGreaterThan(split, 0.48)
        XCTAssertLessThan(split, 0.58)

        // Locking learning freezes profile mutations
        let before = learner.profile
        learner.learningEnabled = false
        XCTAssertFalse(learner.notePhysicalClick(button: 0, touches: [TouchSample(id: 1, x: 0.10, y: 0.75, size: 1.0)]))
        XCTAssertEqual(learner.profile, before)
    }
}
