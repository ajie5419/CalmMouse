import XCTest
@testable import CalmMouseCore

final class GestureRecognizerTests: XCTestCase {
    private func twoFingers(dx: Double = 0, dy: Double = 0, baseID: Int = 1) -> [TouchSample] {
        [
            TouchSample(id: baseID, x: 0.35 + dx, y: 0.65 + dy, size: 0.5),
            TouchSample(id: baseID + 1, x: 0.65 + dx, y: 0.65 + dy, size: 0.5),
        ]
    }

    private func threeFingers(dx: Double = 0, dy: Double = 0) -> [TouchSample] {
        [
            TouchSample(id: 1, x: 0.25 + dx, y: 0.50 + dy, size: 0.5),
            TouchSample(id: 2, x: 0.50 + dx, y: 0.55 + dy, size: 0.5),
            TouchSample(id: 3, x: 0.75 + dx, y: 0.50 + dy, size: 0.5),
        ]
    }

    func testTwoFingerDoubleTapClosesTab() {
        let g = GestureRecognizer()
        // First two-finger tap
        XCTAssertEqual(g.handleFrame(twoFingers(baseID: 1), at: 1.00), [])
        XCTAssertEqual(g.handleFrame([], at: 1.08), [])
        // Second two-finger tap within 0.50s
        XCTAssertEqual(g.handleFrame(twoFingers(baseID: 3), at: 1.25), [])
        XCTAssertEqual(g.handleFrame([], at: 1.33), [.closeTab])
    }

    func testSingleTwoFingerTapDoesNotFire() {
        let g = GestureRecognizer()
        XCTAssertEqual(g.handleFrame(twoFingers(baseID: 1), at: 1.00), [])
        XCTAssertEqual(g.handleFrame([], at: 1.08), [])
        // Second tap too late (> 0.50s)
        XCTAssertEqual(g.handleFrame(twoFingers(baseID: 3), at: 2.00), [])
        XCTAssertEqual(g.handleFrame([], at: 2.08), [])
    }

    func testTwoFingerDoubleTapVetoedByMovement() {
        let g = GestureRecognizer()
        XCTAssertEqual(g.handleFrame(twoFingers(baseID: 1), at: 1.00), [])
        XCTAssertEqual(g.handleFrame([], at: 1.06), [])
        // Second touch drifts too far
        XCTAssertEqual(g.handleFrame(twoFingers(baseID: 3), at: 1.20), [])
        XCTAssertEqual(g.handleFrame(twoFingers(dx: 0.20, baseID: 3), at: 1.24), [])
        XCTAssertEqual(g.handleFrame([], at: 1.28), [])
    }

    func testTwoFingerVerticalSwipesSwitchTabs() {
        let g = GestureRecognizer()
        // Swipe up -> previousTab
        XCTAssertEqual(g.handleFrame(twoFingers(baseID: 1), at: 1.00), [])
        XCTAssertEqual(g.handleFrame(twoFingers(dy: 0.22, baseID: 1), at: 1.08), [.previousTab])
        // Still holding doesn't fire twice
        XCTAssertEqual(g.handleFrame(twoFingers(dy: 0.35, baseID: 1), at: 1.12), [])
        XCTAssertEqual(g.handleFrame([], at: 1.20), [])

        // After cooldown, swipe down -> nextTab
        XCTAssertEqual(g.handleFrame(twoFingers(baseID: 3), at: 2.00), [])
        XCTAssertEqual(g.handleFrame(twoFingers(dy: -0.22, baseID: 3), at: 2.08), [.nextTab])
    }

    func testHorizontalTwoFingerSpaceSwipeDoesNotTriggerTabSwitch() {
        let g = GestureRecognizer()
        XCTAssertEqual(g.handleFrame(twoFingers(baseID: 1), at: 1.00), [])
        XCTAssertEqual(g.handleFrame(twoFingers(dx: 0.30, dy: 0.05, baseID: 1), at: 1.08), [])
        XCTAssertEqual(g.handleFrame([], at: 1.16), [])
    }

    func testRestingRightFingerWhileScrollingLeftFingerDoesNotTriggerOrSuppress() {
        let g = GestureRecognizer()
        let start = [
            TouchSample(id: 1, x: 0.35, y: 0.50, size: 0.5),
            TouchSample(id: 2, x: 0.70, y: 0.50, size: 0.5),
        ]
        let leftMoved = [
            TouchSample(id: 1, x: 0.35, y: 0.78, size: 0.5),  // left finger scrolled
            TouchSample(id: 2, x: 0.70, y: 0.535, size: 0.5), // right finger resting, nudged ~0.035 along
        ]
        XCTAssertEqual(g.handleFrame(start, at: 1.00), [])
        XCTAssertEqual(g.handleFrame(leftMoved, at: 1.08), [])
        XCTAssertFalse(g.isTwoFingerVerticalSwiping)
    }

    func testBrowserBundleIDDetection() {
        XCTAssertTrue(BrowserApps.isBrowser("com.google.Chrome"))
        XCTAssertTrue(BrowserApps.isBrowser("com.apple.Safari"))
        XCTAssertTrue(BrowserApps.isBrowser("company.thebrowser.Browser"))
        XCTAssertFalse(BrowserApps.isBrowser("com.apple.finder"))
        XCTAssertFalse(BrowserApps.isBrowser(nil))
    }
}
