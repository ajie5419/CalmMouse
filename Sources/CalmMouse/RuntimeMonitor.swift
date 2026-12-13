import Foundation
import Combine

/// Per-feature runtime hit counters (pure integers, zero allocation, zero disk I/O).
struct FeatureMetrics: Codable, Equatable {
    var resampledActiveFrames: Int = 0
    var resampledMomentumFrames: Int = 0
    var stopOnTouchBrakes: Int = 0
    var restingHorizFrames: Int = 0
    var clickJitterSwallowed: Int = 0
    var preClickScrollLocks: Int = 0
    var preClickPointerFreezes: Int = 0
    var edgeOnlySuppressedFrames: Int = 0
    var threeFingerMiddleConverted: Int = 0
    var threeFingerMiddleTaps: Int = 0
    var browserGesturesFired: Int = 0
    var totalEventsSwallowed: Int = 0
}

/// Live HID values read directly back from macOS IOHIDEventSystem (proves kernel-level state).
struct LiveHIDState: Codable, Equatable {
    var magicMouseDPI: Int?
    var linearScaling: Bool?
    var mouseAcceleration: Double?
    var trackpadAcceleration: Double?
    var verified: Bool
    var verificationNote: String

    static let unavailable = LiveHIDState(
        magicMouseDPI: nil,
        linearScaling: nil,
        mouseAcceleration: nil,
        trackpadAcceleration: nil,
        verified: false,
        verificationNote: "unavailable"
    )
}

/// On-demand observable snapshot for the Settings → General → Runtime Monitor sheet.
/// Does zero work while the sheet is closed.
final class RuntimeMonitor: ObservableObject {
    static let shared = RuntimeMonitor()

    struct DataSnapshot: Equatable {
        var tapRunning: Bool = false
        var multitouchListening: Bool = false
        var hid: LiveHIDState = .unavailable
        var metrics: FeatureMetrics = FeatureMetrics()
        var updatedAt: Date = Date()
    }

    @Published private(set) var snapshot = DataSnapshot()

    var provider: (() -> DataSnapshot)?
    var resetHandler: (() -> Void)?

    func refresh() {
        if let provider {
            snapshot = provider()
        }
    }

    func resetCounters() {
        resetHandler?()
        refresh()
    }
}
