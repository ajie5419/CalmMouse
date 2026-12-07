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
}
