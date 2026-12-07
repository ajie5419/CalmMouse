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

    func testThreeFingerSwipeLeftAndRightSwitchTabs() {
        let g = GestureRecognizer()
        XCTAssertEqual(g.handleFrame(threeFingers(), at: 1.00), [])
        XCTAssertEqual(g.handleFrame(threeFingers(dx: -0.22), at: 1.08), [.previousTab])
        // Still holding 3 fingers doesn't fire twice
        XCTAssertEqual(g.handleFrame(threeFingers(dx: -0.35), at: 1.12), [])
        XCTAssertEqual(g.handleFrame([], at: 1.20), [])

        // After cooldown, swipe right -> nextTab
        XCTAssertEqual(g.handleFrame(threeFingers(), at: 2.00), [])
        XCTAssertEqual(g.handleFrame(threeFingers(dx: 0.22), at: 2.08), [.nextTab])
    }

    func testThreeFingerSwipeUpReopensTab() {
        let g = GestureRecognizer()
        XCTAssertEqual(g.handleFrame(threeFingers(), at: 1.00), [])
        XCTAssertEqual(g.handleFrame(threeFingers(dy: 0.22), at: 1.08), [.reopenClosedTab])
    }

    func testBrowserBundleIDDetection() {
        XCTAssertTrue(BrowserApps.isBrowser("com.google.Chrome"))
        XCTAssertTrue(BrowserApps.isBrowser("com.apple.Safari"))
        XCTAssertTrue(BrowserApps.isBrowser("company.thebrowser.Browser"))
        XCTAssertFalse(BrowserApps.isBrowser("com.apple.finder"))
        XCTAssertFalse(BrowserApps.isBrowser(nil))
    }
}
