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
        XCTAssertEqual(d1, 0.04 * 0.65, accuracy: 0.001)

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

    func testEdgeRejectionIgnoresSideGripButAllowsCenterToEdgeSwipe() {
        let f = EdgeRejectionFilter(margin: 0.08)
        // Touch 1 lands on the thin left edge -> rejected & edgeOnly = true
        let r1 = f.filter([TouchSample(id: 1, x: 0.04, y: 0.50)])
        XCTAssertTrue(r1.touches.isEmpty)
        XCTAssertTrue(r1.edgeOnly)

        // Touch 2 lands in the center while touch 1 stays on the edge -> touch 2 accepted, edgeOnly = false
        let r2 = f.filter([
            TouchSample(id: 1, x: 0.05, y: 0.50),
            TouchSample(id: 2, x: 0.50, y: 0.50),
        ])
        XCTAssertEqual(r2.touches.map(\.id), [2])
        XCTAssertFalse(r2.edgeOnly)

        // Touch 2 swipes into the right edge -> still accepted because it originated in the center
        let r3 = f.filter([TouchSample(id: 2, x: 0.96, y: 0.50)])
        XCTAssertEqual(r3.touches.map(\.id), [2])
        XCTAssertFalse(r3.edgeOnly)

        // Touch 3 starts on the right edge, then deliberately slides (> 0.035) -> promoted immediately
        let r4 = f.filter([TouchSample(id: 3, x: 0.95, y: 0.50)])
        XCTAssertTrue(r4.edgeOnly)
        let r5 = f.filter([TouchSample(id: 3, x: 0.95, y: 0.55)])
        XCTAssertEqual(r5.touches.map(\.id), [3])
        XCTAssertFalse(r5.edgeOnly)
    }

    func testSmartAxisLockSwitchesAxisOnDeliberateTurn() {
        var c = BlockerConfig()
        c.axisLock = true
        c.axisLockThreshold = 10
        c.axisLockRatio = 1.4
        let b = ScrollBlocker(config: c)

        // Lock vertical
        _ = b.handleScroll(ScrollEvent(timestamp: 0.00, phase: .began, deltaX: 1, deltaY: 6))
        let lockedV = b.handleScroll(ScrollEvent(timestamp: 0.01, phase: .changed, deltaX: 1, deltaY: 6))
        guard case .rewrite(let rV) = lockedV else { return XCTFail("expected vertical lock") }
        XCTAssertTrue(rV.zeroX)
        XCTAssertFalse(rV.zeroY)

        // Deliberate horizontal turn (>= 18 pt horizontal with negligible vertical) switches to horizontal lock
        _ = b.handleScroll(ScrollEvent(timestamp: 0.02, phase: .changed, deltaX: 10, deltaY: 0))
        let switchedH = b.handleScroll(ScrollEvent(timestamp: 0.03, phase: .changed, deltaX: 10, deltaY: 1))
        guard case .rewrite(let rH) = switchedH else { return XCTFail("expected horizontal switch") }
        XCTAssertFalse(rH.zeroX)
        XCTAssertTrue(rH.zeroY)
    }

    func testLowSpeedSmoothingDampsSlowJitterAndPassesFastFlicks() {
        var c = BlockerConfig()
        c.scrollSmoothing = 0.5
        let b = ScrollBlocker(config: c)

        // First event initializes EMA cleanly
        XCTAssertEqual(b.handleScroll(ScrollEvent(timestamp: 0.00, phase: .began, deltaY: 2.0)), .pass)

        // Slow event gets smoothed toward previous value
        let slow = b.handleScroll(ScrollEvent(timestamp: 0.01, phase: .changed, deltaY: 4.0))
        guard case .rewrite(let rSlow) = slow, let oy = rSlow.overrideDeltaY else {
            return XCTFail("expected smoothed rewrite, got \(slow)")
        }
        XCTAssertGreaterThan(oy, 2.0)
        XCTAssertLessThan(oy, 4.0)

        // Fast flick (>= 18 pt) bypasses smoothing with zero lag
        XCTAssertEqual(b.handleScroll(ScrollEvent(timestamp: 0.02, phase: .changed, deltaY: 25.0)), .pass)
    }

    func testEdgeSuppressDoesNotKillMomentumWhenScrollingFingerLifts() {
        var c = BlockerConfig()
        c.momentumEnabled = true
        c.momentumDecay = 1.0
        let b = ScrollBlocker(config: c)

        // Real scroll starts while thumb grips edge (edgeSuppressActive = false because 2nd finger is active)
        XCTAssertEqual(b.handleScroll(ScrollEvent(timestamp: 0.00, phase: .began, deltaY: -12)), .pass)
        XCTAssertEqual(b.handleScroll(ScrollEvent(timestamp: 0.01, phase: .changed, deltaY: -15)), .pass)

        // Scrolling finger lifts while thumb stays on edge -> Multitouch sets edgeSuppressActive = true
        // BEFORE macOS delivers the trailing .changed/.ended and momentum events!
        b.edgeSuppressActive = true
        XCTAssertEqual(b.handleScroll(ScrollEvent(timestamp: 0.02, phase: .changed, deltaY: -6)), .pass)
        XCTAssertEqual(b.handleScroll(ScrollEvent(timestamp: 0.03, phase: .ended, deltaY: 0)), .pass)

        // Momentum must glide completely undisturbed
        XCTAssertEqual(b.handleScroll(ScrollEvent(timestamp: 0.04, phase: .none, momentum: .began, deltaY: -10)), .pass)
        XCTAssertEqual(b.handleScroll(ScrollEvent(timestamp: 0.05, phase: .none, momentum: .continued, deltaY: -8)), .pass)
        XCTAssertEqual(b.handleScroll(ScrollEvent(timestamp: 0.06, phase: .none, momentum: .ended, deltaY: 0)), .pass)

        // But a brand-new accidental edge-only scroll gesture IS still blocked
        XCTAssertEqual(b.handleScroll(ScrollEvent(timestamp: 1.00, phase: .began, deltaY: -4)), .drop)
    }

    func testLiftOffReboundGuardSuppressesTinyReverseTickAndAllowsRealReversal() {
        let b = ScrollBlocker()
        // Scroll downward past 15 pt
        XCTAssertEqual(b.handleScroll(ScrollEvent(timestamp: 0.00, phase: .began, deltaY: -10)), .pass)
        XCTAssertEqual(b.handleScroll(ScrollEvent(timestamp: 0.01, phase: .changed, deltaY: -10)), .pass)

        // Tiny +2 pt opposite-sign lift-off tick -> zeroed out
        guard case .rewrite(let r) = b.handleScroll(ScrollEvent(timestamp: 0.02, phase: .changed, deltaY: 2)) else {
            return XCTFail("expected lift-off rebound to be zeroed")
        }
        XCTAssertTrue(r.zeroY)

        // Deliberate +8 pt reversal -> passes through immediately
        XCTAssertEqual(b.handleScroll(ScrollEvent(timestamp: 0.03, phase: .changed, deltaY: 8)), .pass)
    }
}
