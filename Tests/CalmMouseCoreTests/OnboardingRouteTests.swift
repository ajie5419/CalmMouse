import XCTest
@testable import CalmMouseCore

final class OnboardingRouteTests: XCTestCase {
    private let head: [OnboardingStep] = [.devices, .detect, .permission]

    func testNothingFoundGoesStraightToDone() {
        XCTAssertEqual(OnboardingRoute.steps(for: []), head + [.done])
    }

    func testMagicMouseKeepsPresetAndTryIt() {
        XCTAssertEqual(OnboardingRoute.steps(for: [.magicMouse]), head + [.preset, .tryIt, .done])
    }
}
