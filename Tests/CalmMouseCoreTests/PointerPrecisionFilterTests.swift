import XCTest
@testable import CalmMouseCore

final class PointerPrecisionFilterTests: XCTestCase {

    func testPreClickFreezeAbsorbsWobbleAndReleasesCleanly() {
        let freeze = PreClickPointerFreeze()
        XCTAssertFalse(freeze.isArmed)

        freeze.notePreClick(at: 1.000)
        XCTAssertTrue(freeze.isArmed)
        XCTAssertTrue(freeze.shouldSwallowMove(dx: 1.5, dy: 1.0, at: 1.015))
        XCTAssertTrue(freeze.isArmed)

        // Deliberate 5pt move exceeds 2.5pt wobble budget -> releases immediately
        XCTAssertFalse(freeze.shouldSwallowMove(dx: 5.0, dy: 0, at: 1.025))
        XCTAssertFalse(freeze.isArmed)

        // Physical button hands off cleanly
        freeze.notePreClick(at: 2.000)
        freeze.notePhysicalButton()
        XCTAssertFalse(freeze.isArmed)
        XCTAssertFalse(freeze.shouldSwallowMove(dx: 1.0, dy: 0, at: 2.010))
    }
}
