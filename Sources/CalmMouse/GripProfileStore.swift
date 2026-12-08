import Foundation
import Combine
import CalmMouseCore

/// App-level owner of the live `GripLearner` and its persisted `GripProfile`.
/// All mutations happen on the main queue (same queue as `TapController` and `EventTap`).
final class GripProfileStore: ObservableObject {
    static let shared = GripProfileStore()
    static let didUpdate = Notification.Name("mosEGripProfileDidUpdate")

    let learner: GripLearner

    @Published private(set) var totalSamples: Int = 0
    @Published private(set) var confidencePercent: Int = 0
    @Published private(set) var scrollTiltDegrees: Double = 0
    @Published private(set) var leftEdgePercent: Int = 6
    @Published private(set) var rightEdgePercent: Int = 6
    @Published private(set) var rightSplitPercent: Int = 60

    /// Fired when learned parameters have changed enough to re-apply to the live pipeline.
    var onParametersUpdated: (() -> Void)?

    private var dirty = false
    private var lastSavedAt: TimeInterval = 0
    private var lastPublishedAt: TimeInterval = 0
    private var lastAppliedSamples: Int = 0
    private let fileURL: URL

    var profile: GripProfile { learner.profile }

    private init() {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support")
        let dir = appSupport.appendingPathComponent("mosE", isDirectory: true)
        self.fileURL = dir.appendingPathComponent("grip-profile.json")

        let loaded = Self.load(from: fileURL) ?? GripProfile()
        self.learner = GripLearner(profile: loaded)
        syncPublished(baseEdgeMargin: 0.06)
    }

    func handleFrame(_ touches: [TouchSample], at t: TimeInterval, baseEdgeMargin: Double) {
        if learner.handleFrame(touches, at: t) {
            markUpdated(at: t, baseEdgeMargin: baseEdgeMargin)
        }
    }

    func notePhysicalClick(button: Int, touches: [TouchSample], at t: TimeInterval, baseEdgeMargin: Double) {
        if learner.notePhysicalClick(button: button, touches: touches) {
            markUpdated(at: t, baseEdgeMargin: baseEdgeMargin)
        }
    }

    func physicalButton(isDown: Bool) {
        learner.physicalButton(isDown: isDown)
    }

    func reset(baseEdgeMargin: Double) {
        learner.reset()
        lastAppliedSamples = 0
        dirty = true
        saveNow()
        syncPublished(baseEdgeMargin: baseEdgeMargin)
        NotificationCenter.default.post(name: Self.didUpdate, object: nil)
        onParametersUpdated?()
    }

    func saveNow() {
        guard dirty else { return }
        dirty = false
        lastSavedAt = MachTime.now()
        let snapshot = learner.profile
        let url = fileURL
        DispatchQueue.global(qos: .utility).async {
            do {
                try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                let data = try JSONEncoder().encode(snapshot)
                try data.write(to: url, options: .atomic)
            } catch {
                // Non-fatal; next periodic save will retry.
            }
        }
    }

    func refreshPublished(baseEdgeMargin: Double) {
        syncPublished(baseEdgeMargin: baseEdgeMargin)
    }

    private func markUpdated(at t: TimeInterval, baseEdgeMargin: Double) {
        dirty = true
        if t - lastPublishedAt >= 0.5 {
            lastPublishedAt = t
            syncPublished(baseEdgeMargin: baseEdgeMargin)
            NotificationCenter.default.post(name: Self.didUpdate, object: nil)
        }
        if learner.profile.totalSamples - lastAppliedSamples >= 12 {
            lastAppliedSamples = learner.profile.totalSamples
            onParametersUpdated?()
        }
        if t - lastSavedAt >= 5.0 {
            saveNow()
        }
    }

    private func syncPublished(baseEdgeMargin: Double) {
        let p = learner.profile
        totalSamples = p.totalSamples
        confidencePercent = Int((p.confidence * 100).rounded())
        scrollTiltDegrees = (p.effectiveScrollTiltRadians * 180.0 / .pi * 10).rounded() / 10
        leftEdgePercent = Int((p.effectiveLeftEdgeMargin(base: baseEdgeMargin) * 100).rounded())
        rightEdgePercent = Int((p.effectiveRightEdgeMargin(base: baseEdgeMargin) * 100).rounded())
        rightSplitPercent = Int((p.effectiveRightClickSplitX * 100).rounded())
    }

    private static func load(from url: URL) -> GripProfile? {
        guard let data = try? Data(contentsOf: url),
              let decoded = try? JSONDecoder().decode(GripProfile.self, from: data) else { return nil }
        return decoded.sanitized()
    }
}
