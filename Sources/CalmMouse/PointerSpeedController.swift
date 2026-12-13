import Foundation
import IOKit
import CalmMouseCore

/// Sets each mouse's tracking speed on its own, the way a mouse with a DPI button would feel.
///
/// macOS has one tracking speed for every mouse. Per device there is `HIDPointerResolution`: the
/// DPI the system takes the sensor to have, so telling it a lower number makes that mouse faster.
/// It lives on the HID event system's service clients, which have no public header, so the calls
/// are looked up at run time like MultitouchSupport's. The value is lost when a mouse reconnects,
/// which is why a matching callback applies it again.
final class PointerSpeedController {
    private typealias Client = UnsafeMutableRawPointer
    private typealias Service = UnsafeRawPointer
    private typealias MatchCallback = @convention(c) (UnsafeMutableRawPointer?, UnsafeMutableRawPointer?, Service?) -> Void

    private struct API {
        let setMatching: @convention(c) (Client, CFDictionary?) -> Void
        let copyServices: @convention(c) (Client) -> Unmanaged<CFArray>?
        let conformsTo: @convention(c) (Service, UInt32, UInt32) -> Bool
        let copyProperty: @convention(c) (Service, CFString) -> Unmanaged<CFTypeRef>?
        let setProperty: @convention(c) (Service, CFString, CFTypeRef) -> Bool
        let clientCopyProperty: @convention(c) (Client, CFString) -> Unmanaged<CFTypeRef>?
        let clientSetProperty: @convention(c) (Client, CFString, CFTypeRef) -> Bool
        let registerMatching: @convention(c) (Client, MatchCallback, UnsafeMutableRawPointer?, UnsafeMutableRawPointer?) -> Void
        let schedule: @convention(c) (Client, DispatchQueue) -> Void
    }

    private static let resolutionKey = "HIDPointerResolution" as CFString
    /// macOS client-level mouse acceleration keys (separate from `HIDTrackpadAcceleration`, so
    /// trackpad acceleration is never affected).
    private static let mouseAccelerationKey = "HIDMouseAcceleration" as CFString
    private static let linearScalingKey = "HIDUseLinearScalingMouseAcceleration" as CFString
    private static let trackpadAccelerationKey = "HIDTrackpadAcceleration" as CFString
    private static let genericDesktop: UInt32 = 0x01
    private static let mouseUsage: UInt32 = 0x02

    private var api: API?
    private var client: Client?
    /// Saved original system values so pausing or quitting mosE restores them verbatim.
    private var originalLinearScaling: CFTypeRef?
    private var originalMouseAcceleration: CFTypeRef?
    /// Most recent read-back verification result from `apply()`.
    private(set) var lastVerified = true
    private(set) var lastVerificationNote = "verified"

    /// nil for a mouse kind whose speed has never been chosen: it is left completely alone.
    var magicMouseSpeed: Double?
    /// When true (and enabled), switches mouse movement to linear mode (trackpad untouched).
    var disableMagicMouseAcceleration = false
    /// Optional custom mouse acceleration strength (0.0...3.0) when linear mode is off.
    /// nil leaves macOS's existing `HIDMouseAcceleration` untouched.
    var magicMouseAcceleration: Double?
    var mouseType: MouseTypeSetting = .automatic
    /// Each device's own speed and Treat as.
    var devices = DeviceSettingsIndex()
    /// While paused, a device's own speed is written as normal speed.
    var enabled = true

    /// Called when a mouse appears, after its speed has been applied.
    var onMouseAppeared: (() -> Void)?

    /// What the last `apply` wrote and whether it took, for `--status`.
    private(set) var lastWrites: [String] = []

    init() {
        guard let handle = dlopen("/System/Library/Frameworks/IOKit.framework/IOKit", RTLD_LAZY) else { return }
        func sym<T>(_ name: String, as type: T.Type) -> T? {
            dlsym(handle, name).map { unsafeBitCast($0, to: T.self) }
        }
        guard
            // Not the "simple" client: it can read properties but its writes are refused.
            let create = sym("IOHIDEventSystemClientCreate", as: (@convention(c) (CFAllocator?) -> Client?).self),
            let setMatching = sym("IOHIDEventSystemClientSetMatching", as: (@convention(c) (Client, CFDictionary?) -> Void).self),
            let copyServices = sym("IOHIDEventSystemClientCopyServices", as: (@convention(c) (Client) -> Unmanaged<CFArray>?).self),
            let conformsTo = sym("IOHIDServiceClientConformsTo", as: (@convention(c) (Service, UInt32, UInt32) -> Bool).self),
            let copyProperty = sym("IOHIDServiceClientCopyProperty", as: (@convention(c) (Service, CFString) -> Unmanaged<CFTypeRef>?).self),
            let setProperty = sym("IOHIDServiceClientSetProperty", as: (@convention(c) (Service, CFString, CFTypeRef) -> Bool).self),
            let clientCopyProperty = sym("IOHIDEventSystemClientCopyProperty", as: (@convention(c) (Client, CFString) -> Unmanaged<CFTypeRef>?).self),
            let clientSetProperty = sym("IOHIDEventSystemClientSetProperty", as: (@convention(c) (Client, CFString, CFTypeRef) -> Bool).self),
            let registerMatching = sym("IOHIDEventSystemClientRegisterDeviceMatchingCallback", as: (@convention(c) (Client, MatchCallback, UnsafeMutableRawPointer?, UnsafeMutableRawPointer?) -> Void).self),
            let schedule = sym("IOHIDEventSystemClientScheduleWithDispatchQueue", as: (@convention(c) (Client, DispatchQueue) -> Void).self),
            let client = create(kCFAllocatorDefault)
        else { return }

        self.api = API(setMatching: setMatching, copyServices: copyServices, conformsTo: conformsTo,
                       copyProperty: copyProperty, setProperty: setProperty,
                       clientCopyProperty: clientCopyProperty, clientSetProperty: clientSetProperty,
                       registerMatching: registerMatching, schedule: schedule)
        self.client = client

        let matching = ["DeviceUsagePage": Int(Self.genericDesktop), "DeviceUsage": Int(Self.mouseUsage)] as CFDictionary
        setMatching(client, matching)
        registerMatching(client, { target, _, _ in
            guard let target else { return }
            let controller = Unmanaged<PointerSpeedController>.fromOpaque(target).takeUnretainedValue()
            // A new service is still being set up when this fires.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                controller.apply()
                controller.onMouseAppeared?()
            }
        }, Unmanaged.passUnretained(self).toOpaque(), nil)
        schedule(client, .main)
    }

    /// The speed for one mouse. It follows the kind the event tap gives this mouse's clicks,
    /// so Mouse type decides here too: the slider on the pane the user can see is the one
    /// that reaches the mouse.
    static func speed(for info: DeviceIdentifier.DeviceInfo, mouseType: MouseTypeSetting,
                      magicMouse: Double?, wheelMouse: Double?) -> Double? {
        let identity = PointerIdentity(isMagicMouse: info.isMagicMouse, isTrackpad: info.isTrackpad,
                                       isMouse: true)
        switch MouseClassifier.kind(of: identity, event: .button, setting: mouseType) {
        case .magicMouse: return magicMouse
        case .wheelMouse: return wheelMouse
        case nil:
            // Left alone under this setting (a Magic Mouse while Mouse type says Scroll Wheel).
            // If its speed was ever changed, it goes back to normal.
            return info.isTrackpad ? nil : magicMouse.map { _ in 0 }
        }
    }

    /// The speed for one connected Magic Mouse, with its own "Treat as" override.
    static func speed(forService info: DeviceIdentifier.DeviceInfo, legacyType: MouseTypeSetting,
                      devices: DeviceSettingsIndex, enabled: Bool, magicMouse: Double?) -> Double? {
        let key = info.settingsKey
        return speed(for: info, mouseType: devices.typeOverride(key: key, name: info.product) ?? legacyType,
                     magicMouse: magicMouse, wheelMouse: nil)
    }

    /// While mosE is paused, a mouse whose speed was changed moves at its normal speed.
    /// One whose speed was never chosen is still never written.
    static func effectiveSpeed(chosen: Double?, enabled: Bool) -> Double? {
        enabled ? chosen : chosen.map { _ in 0 }
    }

    /// Writes the chosen speed to every connected Magic Mouse.
    func apply() {
        guard let api, let client,
              let services = api.copyServices(client)?.takeRetainedValue() as? [AnyObject] else { return }
        var writes: [String] = []
        var mismatches: [String] = []
        defer {
            lastWrites = writes
            lastVerified = mismatches.isEmpty
            lastVerificationNote = mismatches.isEmpty ? "verified" : "mismatch: " + mismatches.joined(separator: ", ")
        }
        var hasManagedMagic = false
        for object in services {
            let service = UnsafeRawPointer(Unmanaged.passUnretained(object).toOpaque())
            guard api.conformsTo(service, Self.genericDesktop, Self.mouseUsage) else { continue }
            func property(_ key: String) -> Any? {
                api.copyProperty(service, key as CFString)?.takeRetainedValue()
            }
            let info = DeviceIdentifier.DeviceInfo(
                product: (property("Product") as? String) ?? "",
                vendorID: (property("VendorID") as? Int) ?? 0,
                productID: (property("ProductID") as? Int) ?? 0,
                transport: "",
                builtIn: (property("Built-In") as? Bool) ?? false,
                usages: DeviceIdentifier.usages(fromPairs: property("DeviceUsagePairs")))
            guard !info.isTrackpad else { continue }
            let identity = PointerIdentity(isMagicMouse: info.isMagicMouse, isTrackpad: info.isTrackpad, isMouse: true)
            let effectiveType = devices.typeOverride(key: info.settingsKey, name: info.product) ?? mouseType
            let isManagedMagic = MouseClassifier.kind(of: identity, event: .button, setting: effectiveType) == .magicMouse
            if isManagedMagic { hasManagedMagic = true }
        }

        // Client-level mouse tracking speed & acceleration (separate from HIDTrackpadAcceleration).
        // `HIDMouseAcceleration` scales pointer speed in both accelerated AND linear modes, whereas
        // `HIDPointerResolution` on USB-C Magic Mouse is read-only (locked at 1596 DPI) on macOS 26+.
        if hasManagedMagic && enabled {
            if originalLinearScaling == nil {
                originalLinearScaling = api.clientCopyProperty(client, Self.linearScalingKey)?.takeRetainedValue()
            }
            if originalMouseAcceleration == nil {
                originalMouseAcceleration = api.clientCopyProperty(client, Self.mouseAccelerationKey)?.takeRetainedValue()
            }

            let wantLin = disableMagicMouseAcceleration ? 1 : 0
            let linOK = api.clientSetProperty(client, Self.linearScalingKey, (wantLin as NSNumber))
            let readLin = (api.clientCopyProperty(client, Self.linearScalingKey)?.takeRetainedValue() as? NSNumber)?.intValue
            let linMatched = linOK && readLin == wantLin
            if !linMatched { mismatches.append("linear(want \(wantLin), got \(readLin.map(String.init) ?? "nil"))") }
            writes.append("Pointer mode: \(disableMagicMouseAcceleration ? "linear" : "accelerated") \(linMatched ? "verified" : "MISMATCH")")

            if let speed = magicMouseAcceleration {
                let clamped = min(max(speed, 0.0), 8.0)
                let fixed = Int32((clamped * 65536.0).rounded())
                let accOK = api.clientSetProperty(client, Self.mouseAccelerationKey, (fixed as NSNumber))
                let readAcc = (api.clientCopyProperty(client, Self.mouseAccelerationKey)?.takeRetainedValue() as? NSNumber)?.int32Value
                let accMatched = accOK && readAcc == fixed
                if !accMatched {
                    mismatches.append(String(format: "speed(want %.2f, got %@)", clamped, readAcc.map { String(format: "%.2f", Double($0) / 65536.0) } ?? "nil"))
                }
                writes.append(String(format: "Tracking speed: %.2f %@", clamped, accMatched ? "verified" : "MISMATCH"))
            }
        } else {
            if let origLin = originalLinearScaling {
                _ = api.clientSetProperty(client, Self.linearScalingKey, origLin)
                originalLinearScaling = nil
            }
            if let origAcc = originalMouseAcceleration {
                _ = api.clientSetProperty(client, Self.mouseAccelerationKey, origAcc)
                originalMouseAcceleration = nil
            }
        }
    }

    /// Reads the actual live HID values straight from macOS IOHIDEventSystem for quantitative verification.
    func readLiveHIDState() -> LiveHIDState {
        guard let api, let client else { return .unavailable }
        var dpi: Int?
        if let services = api.copyServices(client)?.takeRetainedValue() as? [AnyObject] {
            for object in services {
                let service = UnsafeRawPointer(Unmanaged.passUnretained(object).toOpaque())
                guard api.conformsTo(service, Self.genericDesktop, Self.mouseUsage) else { continue }
                let builtIn = (api.copyProperty(service, "Built-In" as CFString)?.takeRetainedValue() as? Bool) ?? false
                let prod = (api.copyProperty(service, "Product" as CFString)?.takeRetainedValue() as? String) ?? ""
                let vid = (api.copyProperty(service, "VendorID" as CFString)?.takeRetainedValue() as? Int) ?? 0
                let pid = (api.copyProperty(service, "ProductID" as CFString)?.takeRetainedValue() as? Int) ?? 0
                let usages = DeviceIdentifier.usages(fromPairs: api.copyProperty(service, "DeviceUsagePairs" as CFString)?.takeRetainedValue())
                let info = DeviceIdentifier.DeviceInfo(product: prod, vendorID: vid, productID: pid, transport: "", builtIn: builtIn, usages: usages)
                guard !info.isTrackpad, info.isMagicMouse else { continue }
                if let raw = (api.copyProperty(service, Self.resolutionKey)?.takeRetainedValue() as? NSNumber)?.intValue {
                    dpi = raw >> 16
                    break
                }
            }
        }
        let linNum = (api.clientCopyProperty(client, Self.linearScalingKey)?.takeRetainedValue() as? NSNumber)?.intValue
        let accNum = (api.clientCopyProperty(client, Self.mouseAccelerationKey)?.takeRetainedValue() as? NSNumber)?.int32Value
        let tpNum = (api.clientCopyProperty(client, Self.trackpadAccelerationKey)?.takeRetainedValue() as? NSNumber)?.int32Value
        return LiveHIDState(
            magicMouseDPI: dpi,
            linearScaling: linNum.map { $0 != 0 },
            mouseAcceleration: accNum.map { (Double($0) / 65536.0 * 1000).rounded() / 1000 },
            trackpadAcceleration: tpNum.map { (Double($0) / 65536.0 * 1000).rounded() / 1000 },
            verified: lastVerified,
            verificationNote: lastVerificationNote
        )
    }
}
