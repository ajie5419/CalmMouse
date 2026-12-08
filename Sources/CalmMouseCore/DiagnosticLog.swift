import Foundation

/// Zero-disk-I/O, fixed-capacity circular ring buffer for high-signal diagnostic events.
/// Designed to run on the main thread alongside `EventTap` and `TapController` with O(1) writes
/// and zero heap resizing after initialization. Never records keystrokes, window titles, URLs,
/// or screen coordinates.
public final class DiagnosticLog {
    public enum Category: String, Sendable {
        case system
        case device
        case scroll
        case gesture
        case tap
        case click
        case grip
    }

    public struct Entry: Equatable, Sendable {
        public let timestamp: TimeInterval
        public let category: Category
        public let message: String

        public init(timestamp: TimeInterval, category: Category, message: String) {
            self.timestamp = timestamp
            self.category = category
            self.message = message
        }
    }

    public static let defaultCapacity = 500

    public let capacity: Int
    private var buffer: [Entry?]
    private var writeIndex: Int = 0
    private var totalRecorded: Int = 0

    public init(capacity: Int = defaultCapacity) {
        let cap = max(1, capacity)
        self.capacity = cap
        self.buffer = Array(repeating: nil, count: cap)
    }

    /// Number of entries currently retained (at most `capacity`).
    public var count: Int { min(totalRecorded, capacity) }

    /// Total events recorded since launch (including overwritten ones).
    public var totalCount: Int { totalRecorded }

    /// Appends an entry in O(1) time without reallocating storage.
    public func record(_ category: Category, _ message: String, at timestamp: TimeInterval = Date().timeIntervalSince1970) {
        buffer[writeIndex] = Entry(timestamp: timestamp, category: category, message: message)
        writeIndex = (writeIndex + 1) % capacity
        totalRecorded += 1
    }

    public func clear() {
        for i in 0..<capacity { buffer[i] = nil }
        writeIndex = 0
        totalRecorded = 0
    }

    /// Returns retained entries in chronological order (oldest → newest).
    public func snapshot() -> [Entry] {
        let n = count
        guard n > 0 else { return [] }
        var result: [Entry] = []
        result.reserveCapacity(n)
        let start = totalRecorded >= capacity ? writeIndex : 0
        for i in 0..<n {
            if let entry = buffer[(start + i) % capacity] {
                result.append(entry)
            }
        }
        return result
    }

    /// Formats a privacy-safe, human-readable diagnostic report for support & debugging.
    public func formattedReport(metadata: [(String, String)]) -> String {
        var lines: [String] = []
        lines.append("=== mosE Diagnostic Report ===")
        for (key, value) in metadata {
            lines.append("\(key): \(value)")
        }
        lines.append("")
        let entries = snapshot()
        lines.append("=== Recent Events (\(entries.count) of \(totalRecorded) total, ring capacity \(capacity)) ===")
        if entries.isEmpty {
            lines.append("(no events recorded yet)")
        } else {
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.dateFormat = "HH:mm:ss.SSS"
            for e in entries {
                let ts = formatter.string(from: Date(timeIntervalSince1970: e.timestamp))
                lines.append("[\(ts)] [\(e.category.rawValue)] \(e.message)")
            }
        }
        lines.append("")
        return lines.joined(separator: "\n")
    }
}
