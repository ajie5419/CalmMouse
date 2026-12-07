import XCTest
@testable import CalmMouseCore

final class PrecisionFilterTests: XCTestCase {
    func testPreClickDetectorFiresOnStationarySizeSurge() {
        let d = PreClickDetector()
        XCTAssertFalse(d.detect([TouchSample(id: 1, x: 0.5, y: 0.7, size: 0.55)]))
        // Finger presses down firmly without sliding
        XCTAssertTrue(d.detect([TouchSample(id: 1, x: 0.505, y: 0.705, size: 0.92)]))
    }

    func testPreClickDetectorIgnoresFastSwipe() {
        let d = PreClickDetector()
        XCTAssertFalse(d.detect([TouchSample(id: 1, x: 0.5, y: 0.5, size: 0.55)]))
        // Size grew, but finger slid far -> scrolling, not clicking
        XCTAssertFalse(d.detect([TouchSample(id: 1, x: 0.5, y: 0.62, size: 0.95)]))
    }

    func testClickJitterFilterSwallowsTinyWobbleThenReleasesOnRealDrag() {
        let f = ClickJitterFilter()
        f.buttonDown(x: 100, y: 200, at: 1.00)
        // Tiny 2 px wobble within 20 ms -> swallowed
        XCTAssertTrue(f.shouldSwallowDrag(x: 102, y: 201, at: 1.02))
        // Deliberate 8 px drag -> passes through immediately and disarms
        XCTAssertFalse(f.shouldSwallowDrag(x: 108, y: 200, at: 1.03))
        // Subsequent drag near anchor also passes now that drag started
        XCTAssertFalse(f.shouldSwallowDrag(x: 101, y: 200, at: 1.04))
    }

    func testClickJitterFilterExpiresAfterMaxDuration() {
        let f = ClickJitterFilter()
        f.buttonDown(x: 100, y: 200, at: 1.00)
        XCTAssertFalse(f.shouldSwallowDrag(x: 101, y: 200, at: 1.08))
    }

    func testHorizontalScrollSpeedScalesXIndependently() {
        var c = BlockerConfig()
        c.horizontalScrollSpeed = 0.4
        let b = ScrollBlocker(config: c)
        let e = ScrollEvent(timestamp: 1.0, fromMagicMouse: true, isContinuous: true,
                            phase: .began, deltaX: 10, deltaY: 10)
        guard case .rewrite(let r) = b.handleScroll(e) else {
            return XCTFail("expected rewrite")
        }
        XCTAssertEqual(r.scaleY, 1.0, accuracy: 0.001)
        XCTAssertEqual(r.scaleX, 0.4, accuracy: 0.001)
    }

    func testRestingFingerHorizontalScrollEmitsBeganChangedEnded() {
        let h = RestingFingerHorizontalScroll()
        // Initial two fingers: left (id 1) and resting right (id 2)
        XCTAssertNil(h.handleFrame([
            TouchSample(id: 1, x: 0.30, y: 0.60),
            TouchSample(id: 2, x: 0.72, y: 0.62),
        ], at: 1.00))

        // Left finger swipes right past threshold while right finger rests
        let began = h.handleFrame([
            TouchSample(id: 1, x: 0.34, y: 0.60),
            TouchSample(id: 2, x: 0.722, y: 0.621),
        ], at: 1.01)
        guard case .began(let d1) = began else { return XCTFail("expected .began, got \(String(describing: began))") }
        XCTAssertEqual(d1, 0.04, accuracy: 0.001)

        // Continues swiping right
        let changed = h.handleFrame([
            TouchSample(id: 1, x: 0.39, y: 0.60),
            TouchSample(id: 2, x: 0.723, y: 0.621),
        ], at: 1.02)
        guard case .changed(let d2) = changed else { return XCTFail("expected .changed, got \(String(describing: changed))") }
        XCTAssertEqual(d2, 0.05, accuracy: 0.001)

        // Left finger lifts -> clean .ended
        let ended = h.handleFrame([
            TouchSample(id: 2, x: 0.723, y: 0.621),
        ], at: 1.03)
        XCTAssertEqual(ended, .ended)
    }

    func testRestingFingerHorizontalScrollIgnoresTwoFingerSpaceSwipe() {
        let h = RestingFingerHorizontalScroll()
        XCTAssertNil(h.handleFrame([
            TouchSample(id: 1, x: 0.30, y: 0.60),
            TouchSample(id: 2, x: 0.70, y: 0.60),
        ], at: 1.00))
        // Both fingers move right together (Space swipe) -> must not synthesize scroll
        XCTAssertNil(h.handleFrame([
            TouchSample(id: 1, x: 0.36, y: 0.60),
            TouchSample(id: 2, x: 0.76, y: 0.60),
        ], at: 1.02))
    }

    func testRestingFingerHorizontalScrollIgnoresVerticalScrollAndNativeHorizontal() {
        let h = RestingFingerHorizontalScroll()
        XCTAssertNil(h.handleFrame([
            TouchSample(id: 1, x: 0.30, y: 0.50),
            TouchSample(id: 2, x: 0.72, y: 0.60),
        ], at: 1.00))
        // Left finger scrolls vertically -> must not synthesize horizontal scroll
        XCTAssertNil(h.handleFrame([
            TouchSample(id: 1, x: 0.31, y: 0.60),
            TouchSample(id: 2, x: 0.72, y: 0.60),
        ], at: 1.02))

        // If native horizontal scroll just arrived, suppress synthesis
        h.reset()
        h.noteNativeHorizontalScroll(at: 2.00)
        XCTAssertNil(h.handleFrame([
            TouchSample(id: 1, x: 0.30, y: 0.60),
            TouchSample(id: 2, x: 0.72, y: 0.62),
        ], at: 2.01))
        XCTAssertNil(h.handleFrame([
            TouchSample(id: 1, x: 0.38, y: 0.60),
            TouchSample(id: 2, x: 0.72, y: 0.62),
        ], at: 2.02))
    }
}
