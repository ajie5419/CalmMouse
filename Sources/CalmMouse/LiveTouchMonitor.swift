import Foundation
import CalmMouseCore

/// Buffers live Magic Mouse contacts and short fading swipe trails for the 3D mouse showcase in
/// Settings → Devices. Only active while the Devices pane is visible.
final class LiveTouchMonitor {
    static let shared = LiveTouchMonitor()
    static let didUpdate = Notification.Name("mosELiveTouchDidUpdate")

    struct TrailPoint {
        var x: Double
        var y: Double
        var t: TimeInterval
    }

    static let trailLifetime: TimeInterval = 0.45
    private static let maxPointsPerTrail = 28

    private(set) var activeTouches: [TouchSample] = []
    private(set) var trails: [Int: [TrailPoint]] = [:]

    /// How many showcase views are currently visible and want live touch frames.
    private var subscriberCount = 0
    private var lastNotifyAt: TimeInterval = -.infinity
    var isVisualizing: Bool { subscriberCount > 0 }
    var onVisualizationChanged: ((Bool) -> Void)?

    func beginVisualizing() {
        subscriberCount += 1
        if subscriberCount == 1 { onVisualizationChanged?(true) }
    }

    func endVisualizing() {
        subscriberCount = max(0, subscriberCount - 1)
        if subscriberCount == 0 {
            activeTouches.removeAll()
            trails.removeAll()
            onVisualizationChanged?(false)
        }
    }

    func update(touches: [TouchSample], at t: TimeInterval) {
        guard isVisualizing else { return }
        activeTouches = touches
        for touch in touches {
            var list = trails[touch.id] ?? []
            if let last = list.last {
                let dist = hypot(touch.x - last.x, touch.y - last.y)
                if dist >= 0.006 {
                    list.append(TrailPoint(x: touch.x, y: touch.y, t: t))
                }
            } else {
                list.append(TrailPoint(x: touch.x, y: touch.y, t: t))
            }
            if list.count > Self.maxPointsPerTrail {
                list.removeFirst(list.count - Self.maxPointsPerTrail)
            }
            trails[touch.id] = list
        }
        prune(at: t)
        // Throttle UI redraw notifications to ~30 Hz (matches MouseStageView's animation rate).
        if t - lastNotifyAt >= 0.033 || touches.isEmpty {
            lastNotifyAt = t
            NotificationCenter.default.post(name: Self.didUpdate, object: nil)
        }
    }

    func prune(at now: TimeInterval) {
        let cutoff = now - Self.trailLifetime
        for (id, list) in trails {
            let kept = list.filter { $0.t >= cutoff }
            if kept.isEmpty {
                trails.removeValue(forKey: id)
            } else {
                trails[id] = kept
            }
        }
    }

    func hasLiveVisuals(at now: TimeInterval) -> Bool {
        prune(at: now)
        return !activeTouches.isEmpty || !trails.isEmpty
    }
}
