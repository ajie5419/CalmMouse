import Foundation
import CalmMouseCore

/// Shared in-memory diagnostic ring buffer (500 high-signal events, zero runtime disk I/O).
enum Diagnostics {
    static let shared = DiagnosticLog(capacity: 500)
    static let exportRequested = Notification.Name("mosEDiagnosticsExportRequested")

    @inline(__always)
    static func record(_ category: DiagnosticLog.Category, _ message: String) {
        shared.record(category, message)
    }
}
