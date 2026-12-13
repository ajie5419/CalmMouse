import Foundation
import Combine
import SwiftUI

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

/// Live Runtime Monitor sheet (moved out of SettingsWindow.swift to keep model + view cohesive).
struct RuntimeMonitorSheet: View {
    @Binding var isPresented: Bool
    @ObservedObject private var monitor = RuntimeMonitor.shared
    private let refreshTimer = Timer.publish(every: 0.5, on: .main, in: .common).autoconnect()

    var body: some View {
        let s = monitor.snapshot
        let hid = s.hid
        let m = s.metrics
        VStack(spacing: 0) {
            HStack {
                Text("Runtime monitor")
                    .font(.headline)
                Spacer()
                HStack(spacing: 6) {
                    Circle()
                        .fill(s.tapRunning && hid.verified ? Color.green : Color.orange)
                        .frame(width: 8, height: 8)
                    Text(s.tapRunning ? (hid.verified ? L("Verified") : L("HID mismatch")) : L("Tap inactive"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 20)
            .padding(.top, 16)
            .padding(.bottom, 10)

            Divider()

            Form {
                Section("System HID read-back") {
                    metricRow("EventTap / Multitouch", "\(s.tapRunning ? "ON" : "OFF") / \(s.multitouchListening ? "ON" : "OFF")")
                    metricRow("Magic Mouse DPI", hid.magicMouseDPI.map { "\($0) DPI" } ?? "—")
                    metricRow("Linear scaling", hid.linearScaling.map { $0 ? L("Linear (1)") : L("Curve (0)") } ?? "—")
                    metricRow("Mouse acceleration", hid.mouseAcceleration.map { String(format: "%.3f", $0) } ?? "—")
                    metricRow("Trackpad acceleration", hid.trackpadAcceleration.map { String(format: "%.3f", $0) } ?? "—")
                }

                Section("Scroll & glide") {
                    metricRow("120Hz active half-steps", "\(m.resampledActiveFrames)")
                    metricRow("120Hz momentum half-steps", "\(m.resampledMomentumFrames)")
                    metricRow("Stop glide on touch", "\(m.stopOnTouchBrakes)")
                    metricRow("Resting-finger horiz scroll", "\(m.restingHorizFrames)")
                }

                Section("Protection & gestures") {
                    metricRow("Click anti-jitter", "\(m.clickJitterSwallowed)")
                    metricRow("Pre-click scroll lock", "\(m.preClickScrollLocks)")
                    metricRow("Pre-click pointer freeze", "\(m.preClickPointerFreezes)")
                    metricRow("Edge grip rejected frames", "\(m.edgeOnlySuppressedFrames)")
                    metricRow("3-finger middle (click / tap)", "\(m.threeFingerMiddleConverted) / \(m.threeFingerMiddleTaps)")
                    metricRow("Browser gestures fired", "\(m.browserGesturesFired)")
                    metricRow("Total scroll events blocked", "\(m.totalEventsSwallowed)")
                }
            }
            .formStyle(.grouped)

            Divider()

            HStack {
                Button("Reset counters") {
                    monitor.resetCounters()
                }
                Spacer()
                Button("Done") {
                    isPresented = false
                }
                .keyboardShortcut(.defaultAction)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 12)
        }
        .frame(width: 440, height: 520)
        .onAppear { monitor.refresh() }
        .onReceive(refreshTimer) { _ in monitor.refresh() }
    }

    private func metricRow(_ title: LocalizedStringKey, _ value: String) -> some View {
        LabeledContent(title) {
            Text(value)
                .font(.system(.body, design: .monospaced))
                .foregroundStyle(.secondary)
        }
    }
}
