import XCTest
@testable import CalmMouseCore

final class DiagnosticLogTests: XCTestCase {
    func testRingBufferWrapsAndPreservesChronologicalOrder() {
        let log = DiagnosticLog(capacity: 3)
        XCTAssertEqual(log.count, 0)
        XCTAssertTrue(log.snapshot().isEmpty)

        log.record(.system, "one", at: 1.0)
        log.record(.device, "two", at: 2.0)
        log.record(.gesture, "three", at: 3.0)
        XCTAssertEqual(log.count, 3)
        XCTAssertEqual(log.snapshot().map(\.message), ["one", "two", "three"])

        // Overwrite oldest two slots
        log.record(.scroll, "four", at: 4.0)
        log.record(.click, "five", at: 5.0)
        XCTAssertEqual(log.count, 3)
        XCTAssertEqual(log.totalCount, 5)
        XCTAssertEqual(log.snapshot().map(\.message), ["three", "four", "five"])
    }

    func testFormattedReportContainsMetadataAndEvents() {
        let log = DiagnosticLog(capacity: 10)
        log.record(.gesture, "two-finger swipe -> previousTab", at: 1_700_000_000.123)
        let report = log.formattedReport(metadata: [
            ("Version", "1.4.1"),
            ("Mouse", "Magic Mouse (0x004C:0x0323)"),
        ])
        XCTAssertTrue(report.contains("Version: 1.4.1"))
        XCTAssertTrue(report.contains("Mouse: Magic Mouse (0x004C:0x0323)"))
        XCTAssertTrue(report.contains("[gesture] two-finger swipe -> previousTab"))
    }

    func testClearEmptiesRingBuffer() {
        let log = DiagnosticLog(capacity: 4)
        log.record(.tap, "middle click", at: 1.0)
        log.clear()
        XCTAssertEqual(log.count, 0)
        XCTAssertEqual(log.totalCount, 0)
        XCTAssertTrue(log.snapshot().isEmpty)
    }
}
