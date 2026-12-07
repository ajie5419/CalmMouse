import XCTest
@testable import CalmMouseCore

final class ScrollCurveAndMomentumTests: XCTestCase {
    private func swipe(_ t: TimeInterval, phase: ScrollPhase = .changed,
                       momentum: MomentumPhase = .none, dy: Double = 10) -> ScrollEvent {
        ScrollEvent(timestamp: t, fromMagicMouse: true, isContinuous: true,
                    phase: phase, momentum: momentum, deltaY: dy)
    }

    func testDefaultConfigIsNoop() {
        let b = ScrollBlocker()
        XCTAssertEqual(b.handleScroll(swipe(1.0, phase: .began, dy: 10)), .pass)
        XCTAssertEqual(b.handleScroll(swipe(1.1, phase: .none, momentum: .began, dy: 10)), .pass)
    }

    func testScrollSpeedScalesDeltas() {
        var c = BlockerConfig()
        c.scrollSpeed = 1.5
        let b = ScrollBlocker(config: c)
        guard case .rewrite(let r) = b.handleScroll(swipe(1.0, phase: .began, dy: 10)) else {
            return XCTFail("expected rewrite")
        }
        XCTAssertEqual(r.scale, 1.5, accuracy: 0.001)
    }

    func testScrollAccelerationCurveBoostsFastSwipes() {
        var c = BlockerConfig()
        c.scrollAcceleration = 1.5
        let b = ScrollBlocker(config: c)
        guard case .rewrite(let slow) = b.handleScroll(swipe(1.0, phase: .began, dy: 5)),
              case .rewrite(let fast) = b.handleScroll(swipe(1.05, phase: .changed, dy: 40)) else {
            return XCTFail("expected rewrites")
        }
        XCTAssertLessThan(slow.scale, 1.0)
        XCTAssertGreaterThan(fast.scale, 1.5)
    }

    func testMomentumDecayAttenuatesAndCleanlyEnds() {
        var c = BlockerConfig()
        c.momentumEnabled = true
        c.momentumDecay = 0.35
        let b = ScrollBlocker(config: c)
        guard case .rewrite(let start) = b.handleScroll(swipe(1.0, phase: .none, momentum: .began, dy: 20)) else {
            return XCTFail("expected began rewrite")
        }
        XCTAssertEqual(start.scale, 1.0, accuracy: 0.01)

        guard case .rewrite(let mid) = b.handleScroll(swipe(1.2, phase: .none, momentum: .continued, dy: 15)) else {
            return XCTFail("expected attenuated continued rewrite")
        }
        XCTAssertLessThan(mid.scale, 0.5)

        // Late momentum event decays below threshold and cleanly closes the momentum gesture
        guard case .rewrite(let end) = b.handleScroll(swipe(2.5, phase: .none, momentum: .continued, dy: 10)) else {
            return XCTFail("expected clean ended rewrite")
        }
        XCTAssertEqual(end.momentum, .ended)
        XCTAssertTrue(end.zeroX && end.zeroY)

        // Subsequent stale momentum events are dropped until real .ended
        XCTAssertEqual(b.handleScroll(swipe(2.6, phase: .none, momentum: .continued, dy: 5)), .drop)
        XCTAssertEqual(b.handleScroll(swipe(2.7, phase: .none, momentum: .ended, dy: 0)), .drop)
    }

    func testMomentumDecayZeroDropsMomentum() {
        var c = BlockerConfig()
        c.momentumEnabled = true
        c.momentumDecay = 0
        let b = ScrollBlocker(config: c)
        XCTAssertEqual(b.handleScroll(swipe(1.0, phase: .none, momentum: .began, dy: 20)), .drop)
    }
}
