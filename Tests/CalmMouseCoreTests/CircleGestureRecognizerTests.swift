import XCTest
@testable import CalmMouseCore

final class CircleGestureRecognizerTests: XCTestCase {

    private func feedCircle(_ r: CircleGestureRecognizer, clockwise: Bool, turns: Double, startT: TimeInterval = 1.0) -> [CircleWheelEvent] {
        var events: [CircleWheelEvent] = []
        let steps = Int((turns * 36).rounded())
        let radius = 0.18
        var t = startT
        for i in 0...steps {
            let theta = (clockwise ? -1.0 : 1.0) * (Double(i) / 36.0) * 2.0 * Double.pi
            let x = 0.5 + radius * cos(theta)
            let y = 0.5 + radius * sin(theta)
            if let ev = r.handleFrame([TouchSample(id: 1, x: x, y: y, size: 1.0)], at: t) {
                events.append(ev)
            }
            t += 0.012
        }
        return events
    }

    func testClockwiseCircleOpensRotatesAndCommitsOnLift() {
        let r = CircleGestureRecognizer()
        let events = feedCircle(r, clockwise: true, turns: 1.5)
        XCTAssertTrue(events.contains(.began(clockwise: true)))
        let totalCW = events.reduce(0.0) { sum, ev in
            if case .rotate(let rad) = ev { return sum + rad }
            return sum
        }
        XCTAssertGreaterThan(totalCW, 2.0)
        XCTAssertTrue(r.isWheelActive)
        XCTAssertTrue(r.isSuppressingScroll)

        // Lifting the finger commits the switch
        let end = r.handleFrame([], at: 2.0)
        XCTAssertEqual(end, .ended)
        XCTAssertFalse(r.isWheelActive)
        XCTAssertFalse(r.isSuppressingScroll)
    }

    func testCounterClockwiseCircleOpensReverse() {
        let r = CircleGestureRecognizer()
        let events = feedCircle(r, clockwise: false, turns: 1.0)
        XCTAssertEqual(events.first, .began(clockwise: false))
    }

    func testVerticalAndZigZagScrollingNeverTriggers() {
        let r = CircleGestureRecognizer()
        var t = 1.0
        for i in 0..<40 {
            let y = 0.2 + 0.6 * Double(i % 20) / 19.0
            let x = 0.5 + 0.02 * sin(Double(i))
            XCTAssertNil(r.handleFrame([TouchSample(id: 1, x: x, y: y, size: 1.0)], at: t))
            t += 0.012
        }
        XCTAssertFalse(r.isWheelActive)
    }

    func testPhysicalClickEndsActiveWheelSafely() {
        let r = CircleGestureRecognizer()
        _ = feedCircle(r, clockwise: true, turns: 1.0)
        XCTAssertTrue(r.isWheelActive)
        let end = r.physicalButton(isDown: true)
        XCTAssertEqual(end, .ended)
        XCTAssertFalse(r.isWheelActive)
    }
}
