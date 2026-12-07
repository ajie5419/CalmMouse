import Combine
import Foundation
import CalmMouseCore

struct DetectedDevice: Equatable, Identifiable {
    let kind: DeviceKind
    let name: String
    let battery: Int?
    /// More connected devices of the same kind, shown as "+n".
    let more: Int
    var id: DeviceKind { kind }
}

/// What onboarding's detection page shows: connected Magic Mice,
/// checked every second while the page is open so plugging one in shows up at once.
final class DeviceDetector: ObservableObject {
    @Published private(set) var devices: [DetectedDevice] = []
    var kinds: Set<DeviceKind> { Set(devices.map(\.kind)) }

    private let mice: MouseEnvironment
    private var timer: Timer?

    init(mice: MouseEnvironment = .shared) {
        self.mice = mice
    }

    func start() {
        guard timer == nil else { return }
        scan()
        let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in self?.scan() }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    func stop() {
        timer?.invalidate()
        timer = nil
    }

    deinit { timer?.invalidate() }

    private func scan() {
        mice.refresh()
        let found = Self.detected(mice: mice.connected, batteries: mice.batteries)
        if found != devices { devices = found }
    }

    static func detected(mice: [ConnectedMouse], batteries: [String: Int]) -> [DetectedDevice] {
        let magic = mice.filter { $0.kind == .magicMouse }.map(\.name)
        guard let first = magic.first else { return [] }
        return [DetectedDevice(kind: .magicMouse, name: first, battery: batteries[first], more: magic.count - 1)]
    }
}
