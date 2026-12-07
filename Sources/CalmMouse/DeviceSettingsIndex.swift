import Foundation
import CalmMouseCore

/// "Treat as" for one device.
struct TypeOverride: Codable, Equatable {
    var name: String
    var type: MouseTypeSetting
    var updatedAt: Date
}

/// Each device's own settings, keyed by `DeviceInfo.settingsKey` (IDs plus name).
struct DeviceSettingsIndex: Equatable {
    var overrides: [String: TypeOverride] = [:]

    func typeOverride(key: String, name: String) -> MouseTypeSetting? {
        if let own = overrides[key] { return own.type }
        guard !name.isEmpty else { return nil }
        return overrides.values.filter { $0.name == name }.max { $0.updatedAt < $1.updatedAt }?.type
    }
}
