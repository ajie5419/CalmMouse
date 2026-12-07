import XCTest
@testable import CalmMouse
import CalmMouseCore

final class DeviceDetectorTests: XCTestCase {
    private func mouse(_ name: String, _ kind: MouseKind?) -> ConnectedMouse {
        ConnectedMouse(name: name, kind: kind,
                       info: .init(product: name, vendorID: 0, productID: 0, transport: "Bluetooth"))
    }

    func testMagicMouseIsDetectedWithBattery() {
        let found = DeviceDetector.detected(
            mice: [mouse("MX Master 3S", .wheelMouse), mouse("Magic Mouse", .magicMouse)],
            batteries: ["Magic Mouse": 64])
        XCTAssertEqual(found.map(\.kind), [.magicMouse])
        XCTAssertEqual(found[0].battery, 64)
    }

    func testSameKindTwiceShowsTheFirstAndCountsTheRest() {
        let found = DeviceDetector.detected(
            mice: [mouse("A Mouse", .magicMouse), mouse("B Mouse", .magicMouse)], batteries: [:])
        XCTAssertEqual(found, [DetectedDevice(kind: .magicMouse, name: "A Mouse", battery: nil, more: 1)])
    }

    func testNonMagicMiceAreNotFound() {
        XCTAssertEqual(DeviceDetector.detected(mice: [mouse("Plain", nil), mouse("Wheel", .wheelMouse)], batteries: [:]), [])
    }
}
