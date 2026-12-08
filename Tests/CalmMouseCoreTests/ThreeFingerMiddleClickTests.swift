import XCTest
@testable import CalmMouseCore

final class ThreeFingerMiddleClickTests: XCTestCase {
    private func recognizer(tapToClick: Bool = false, middleClick: Bool = true) -> TapRecognizer {
        var config = TapConfig()
        config.enabled = tapToClick
        config.threeFingerMiddleClick = middleClick
        return TapRecognizer(config: config)
    }

    private func threeFingers(dx: Double = 0, dy: Double = 0) -> [TouchSample] {
        [
            TouchSample(id: 1, x: 0.25 + dx, y: 0.6 + dy, size: 0.5),
            TouchSample(id: 2, x: 0.50 + dx, y: 0.7 + dy, size: 0.5),
            TouchSample(id: 3, x: 0.75 + dx, y: 0.6 + dy, size: 0.5),
        ]
    }

    func testThreeFingerTapEmitsMiddleTapEvenWhenTapToClickIsOff() {
        let r = recognizer(tapToClick: false, middleClick: true)
        XCTAssertEqual(r.handleFrame(threeFingers(), at: 1.00), [])
        XCTAssertEqual(r.handleFrame(threeFingers(), at: 1.05), [])
        XCTAssertEqual(r.handleFrame([], at: 1.10), [.middleTap])
        XCTAssertEqual(r.middleTapCount, 1)
        XCTAssertEqual(r.tapCount, 0)
    }

    func testThreeFingerTapDisabledEmitsNothing() {
        let r = recognizer(tapToClick: true, middleClick: false)
        XCTAssertEqual(r.handleFrame(threeFingers(), at: 1.00), [])
        XCTAssertEqual(r.handleFrame([], at: 1.08), [])
        XCTAssertEqual(r.middleTapCount, 0)
    }

    func testThreeFingerTapDoesNotAlsoTriggerSingleTapWhenLiftingStaggered() {
        let r = recognizer(tapToClick: true, middleClick: true)
        let f = threeFingers()
        XCTAssertEqual(r.handleFrame(f, at: 1.00), [])
        // Lifting the first finger fires middleTap immediately; remaining lifts do not fire again
        XCTAssertEqual(r.handleFrame([f[0], f[1]], at: 1.04), [.middleTap])
        XCTAssertEqual(r.handleFrame([f[0]], at: 1.07), [])
        XCTAssertEqual(r.handleFrame([], at: 1.10), [])
        XCTAssertEqual(r.tapCount, 0)
        XCTAssertEqual(r.middleTapCount, 1)
    }

    func testThreeFingerTapWorksWhenTwoFingersWereAlreadyResting() {
        let r = recognizer(tapToClick: false, middleClick: true)
        let f = threeFingers()
        // Two fingers rest on the mouse for 3 seconds
        XCTAssertEqual(r.handleFrame([f[0], f[1]], at: 1.00), [])
        XCTAssertEqual(r.handleFrame([f[0], f[1]], at: 4.00), [])
        // Third finger taps down and lifts back to resting 2-finger grip
        XCTAssertEqual(r.handleFrame(f, at: 4.10), [])
        XCTAssertEqual(r.handleFrame([f[0], f[1]], at: 4.18), [.middleTap])
        XCTAssertEqual(r.middleTapCount, 1)
    }

    func testThreeFingerHoldTooLongIsRejected() {
        let r = recognizer()
        XCTAssertEqual(r.handleFrame(threeFingers(), at: 1.00), [])
        XCTAssertEqual(r.handleFrame(threeFingers(), at: 1.50), [])
        XCTAssertEqual(r.handleFrame([], at: 1.55), [])
        XCTAssertEqual(r.middleTapCount, 0)
    }

    func testThreeFingerSwipeIsRejected() {
        let r = recognizer()
        XCTAssertEqual(r.handleFrame(threeFingers(), at: 1.00), [])
        XCTAssertEqual(r.handleFrame(threeFingers(dx: 0.20), at: 1.05), [])
        XCTAssertEqual(r.handleFrame([], at: 1.10), [])
        XCTAssertEqual(r.middleTapCount, 0)
    }

    func testPhysicalClickVetoesThreeFingerTap() {
        let r = recognizer()
        XCTAssertEqual(r.handleFrame(threeFingers(), at: 1.00), [])
        r.physicalButton(isDown: true, at: 1.04)
        r.physicalButton(isDown: false, at: 1.08)
        XCTAssertEqual(r.handleFrame([], at: 1.10), [])
        XCTAssertEqual(r.middleTapCount, 0)
    }

    func testRealScrollVetoesThreeFingerTap() {
        let r = recognizer()
        XCTAssertEqual(r.handleFrame(threeFingers(), at: 1.00), [])
        r.noteScroll(deltaMagnitude: 30, at: 1.03)
        XCTAssertEqual(r.handleFrame([], at: 1.08), [])
        XCTAssertEqual(r.middleTapCount, 0)
    }

    func testThreeFingerTapWorksWithSideThumbAndTinyLandingJiggle() {
        let r = recognizer()
        var four = threeFingers()
        four.append(TouchSample(id: 4, x: 0.03, y: 0.45, size: 0.4)) // thumb grazing left edge
        XCTAssertEqual(r.handleFrame(four, at: 1.00), [])
        // Tiny 10 pt landing jiggle should NOT veto
        r.noteScroll(deltaMagnitude: 10, at: 1.02)
        // Lifting one finger fires middle-click immediately
        XCTAssertEqual(r.handleFrame(Array(four.prefix(3)), at: 1.08), [.middleTap])
        XCTAssertEqual(r.middleTapCount, 1)
    }
}
