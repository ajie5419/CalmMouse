import AppKit
import ApplicationServices
import SwiftUI

/// Floating circular (radial) app & window switcher driven by the single-finger circle gesture.
/// Zero synthetic `⌘` key holding — activates the chosen `NSRunningApplication` (and raises the
/// exact `AXUIElement` window when an app has multiple independent windows) on finger lift.
final class RadialAppSwitcher: ObservableObject {
    static let shared = RadialAppSwitcher()

    struct AppItem: Identifiable, Equatable {
        let id: String
        let pid: pid_t
        let bundleID: String
        let name: String
        let windowTitle: String?
        let windowBadge: Int?
        let icon: NSImage
        let app: NSRunningApplication
        let axWindow: AXUIElement?

        static func == (lhs: AppItem, rhs: AppItem) -> Bool { lhs.id == rhs.id }
    }

    @Published private(set) var items: [AppItem] = []
    @Published private(set) var selectedIndex: Int = 0
    /// Continuous dial angle in radians (0 = 12 o'clock, increasing clockwise) for 1:1 silky rotation.
    @Published private(set) var dialRadians: Double = 0
    @Published private(set) var isVisible: Bool = false

    /// Ordered PIDs of recently activated regular apps (most recent first).
    private var mruPIDs: [pid_t] = []
    private var panel: NSPanel?
    /// Center of the currently visible radial wheel in AppKit screen coordinates (y-up).
    private var wheelCenter = CGPoint.zero
    private var lastCursorPoint = CGPoint.zero
    /// Visual circle diameter + generous transparent padding so the circular shadow never clips.
    private let circleDiameter: CGFloat = 276
    private let hudSize: CGFloat = 336

    private init() {}

    /// Records app activation order so the circular wheel always starts with your most recent apps.
    func noteActivated(_ app: NSRunningApplication?) {
        guard let app, app.activationPolicy == .regular, !app.isTerminated else { return }
        let pid = app.processIdentifier
        mruPIDs.removeAll { $0 == pid }
        mruPIDs.insert(pid, at: 0)
        if mruPIDs.count > 24 {
            mruPIDs.removeLast(mruPIDs.count - 24)
        }
    }

    /// Opens the circular HUD around the cursor and highlights the next (CW) or previous (CCW) app.
    func begin(clockwise: Bool) {
        let running = buildAppList()
        guard !running.isEmpty else { return }
        items = running
        if running.count == 1 {
            selectedIndex = 0
            dialRadians = 0
        } else {
            selectedIndex = clockwise ? 1 : (running.count - 1)
            dialRadians = (2.0 * Double.pi * Double(selectedIndex)) / Double(running.count)
        }
        isVisible = true
        showPanelAtCursor()
    }

    /// Smoothly advances the continuous radial dial in real time and updates the highlighted slot.
    func rotate(clockwiseRadians: Double) {
        guard isVisible, !items.isEmpty else { return }
        let n = items.count
        // 0.42× precision gearing (~72° finger turn per slot on a 12-item wheel): keeps the glowing
        // indicator 100% continuous & silky while making it effortless to land precisely on any app.
        dialRadians += clockwiseRadians * 0.42
        let twoPi = 2.0 * Double.pi
        var norm = dialRadians.truncatingRemainder(dividingBy: twoPi)
        if norm < 0 { norm += twoPi }
        let slotSize = twoPi / Double(n)
        let exactSlot = norm / slotSize
        let nearest = Int(exactSlot.rounded()) % n
        if nearest != selectedIndex {
            // Require crossing 18% past the midpoint between slots so lifting near a boundary never flickers.
            let currentCenter = Double(selectedIndex)
            var dist = abs(exactSlot - currentCenter)
            if dist > Double(n) / 2.0 { dist = Double(n) - dist }
            if dist >= 0.59 {
                selectedIndex = nearest
            }
        }
    }

    /// Allows moving the mouse cursor directly toward any icon on the radial wheel to select it
    /// (pie-menu style), seamlessly coexisting with fingertip circling.
    func updateCursor(_ mouseLocation: CGPoint) {
        guard isVisible, !items.isEmpty else { return }
        let moveDist = hypot(mouseLocation.x - lastCursorPoint.x, mouseLocation.y - lastCursorPoint.y)
        guard moveDist >= 2.0 else { return }
        lastCursorPoint = mouseLocation

        let dx = Double(mouseLocation.x - wheelCenter.x)
        let dy = Double(mouseLocation.y - wheelCenter.y)
        let fromCenter = hypot(dx, dy)
        // Require >= 20pt from center so tiny shell wobble while circling doesn't hijack selection.
        guard fromCenter >= 20.0 else { return }

        // AppKit screen coords have y pointing up, so atan2(dx, dy) is 0 at 12 o'clock, increasing clockwise.
        let twoPi = 2.0 * Double.pi
        var angle = atan2(dx, dy)
        if angle < 0 { angle += twoPi }
        dialRadians = angle
        let n = items.count
        let slotSize = twoPi / Double(n)
        let nearest = Int((angle / slotSize).rounded()) % n
        if nearest != selectedIndex {
            selectedIndex = nearest
        }
    }

    /// Activates the currently highlighted app (and raises/un-minimizes the exact window) and dismisses the HUD.
    /// Uses `NSWorkspace.openApplication` for single-slot apps (matching macOS Dock click behavior so
    /// minimized, tray-closed, or cross-Space apps like WeChat/Quark always pop right up).
    func commit() {
        guard isVisible else { return }
        let chosen = items.indices.contains(selectedIndex) ? items[selectedIndex] : nil
        hidePanel()
        guard let chosen, !chosen.app.isTerminated else { return }

        chosen.app.unhide()
        if let win = chosen.axWindow {
            AXUIElementSetAttributeValue(win, kAXMinimizedAttribute as CFString, kCFBooleanFalse)
        }

        if chosen.windowBadge != nil, let win = chosen.axWindow {
            // Specific window of a multi-window app: activate app and raise that exact window.
            chosen.app.activate(options: [.activateIgnoringOtherApps])
            AXUIElementSetAttributeValue(win, kAXMainAttribute as CFString, kCFBooleanTrue)
            AXUIElementPerformAction(win, kAXRaiseAction as CFString)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.04) {
                AXUIElementSetAttributeValue(win, kAXMainAttribute as CFString, kCFBooleanTrue)
                AXUIElementPerformAction(win, kAXRaiseAction as CFString)
            }
        } else if let url = chosen.app.bundleURL {
            // Single-slot app: send the exact same reopen/activate event that clicking the Dock icon sends.
            let cfg = NSWorkspace.OpenConfiguration()
            cfg.activates = true
            NSWorkspace.shared.openApplication(at: url, configuration: cfg) { _, _ in
                if let win = chosen.axWindow {
                    AXUIElementSetAttributeValue(win, kAXMainAttribute as CFString, kCFBooleanTrue)
                    AXUIElementPerformAction(win, kAXRaiseAction as CFString)
                }
            }
        } else {
            chosen.app.activate(options: [.activateIgnoringOtherApps])
        }
        noteActivated(chosen.app)
    }

    /// Dismisses the HUD without switching apps (e.g. physical click or sleep).
    func cancel() {
        guard isVisible else { return }
        hidePanel()
    }

    // MARK: App list (MRU ordered)

    private func buildAppList() -> [AppItem] {
        let frontPID = NSWorkspace.shared.frontmostApplication?.processIdentifier
        if let front = NSWorkspace.shared.frontmostApplication {
            noteActivated(front)
        }
        let regularApps = NSWorkspace.shared.runningApplications.filter {
            $0.activationPolicy == .regular && !$0.isTerminated && $0.localizedName != nil
        }
        let byPID = Dictionary(uniqueKeysWithValues: regularApps.map { ($0.processIdentifier, $0) })

        var ordered: [NSRunningApplication] = []
        var seen = Set<pid_t>()

        if let frontPID, let front = byPID[frontPID] {
            ordered.append(front)
            seen.insert(frontPID)
        }
        for pid in mruPIDs where !seen.contains(pid) {
            if let app = byPID[pid] {
                ordered.append(app)
                seen.insert(pid)
            }
        }
        for app in regularApps where !seen.contains(app.processIdentifier) {
            ordered.append(app)
            seen.insert(app.processIdentifier)
        }

        // Expand apps with multiple standard windows into individual slots (up to 4 per app, 12 total)
        // so you can jump straight to a specific Finder / browser / editor window.
        var result: [AppItem] = []
        let maxTotal = 12
        for app in ordered {
            guard result.count < maxTotal else { break }
            let icon = app.icon ?? NSImage(named: NSImage.applicationIconName) ?? NSImage()
            let appName = app.localizedName ?? "App"
            let bundleID = app.bundleIdentifier ?? ""
            let windows = standardWindows(for: app.processIdentifier)

            if windows.count > 1 {
                let take = min(windows.count, min(4, maxTotal - result.count))
                for idx in 0..<take {
                    let w = windows[idx]
                    result.append(AppItem(
                        id: "\(app.processIdentifier)-w\(idx)",
                        pid: app.processIdentifier,
                        bundleID: bundleID,
                        name: appName,
                        windowTitle: w.title.isEmpty ? nil : w.title,
                        windowBadge: idx + 1,
                        icon: icon,
                        app: app,
                        axWindow: w.element
                    ))
                }
            } else {
                let singleWin = windows.first
                result.append(AppItem(
                    id: "\(app.processIdentifier)",
                    pid: app.processIdentifier,
                    bundleID: bundleID,
                    name: appName,
                    windowTitle: nil,
                    windowBadge: nil,
                    icon: icon,
                    app: app,
                    axWindow: singleWin?.element
                ))
            }
        }
        return result
    }

    /// Queries real windows of `pid` (including minimized windows, since Finder reports minimized
    /// windows with `AXDialog` subrole and `kAXMinimizedAttribute = true`).
    private func standardWindows(for pid: pid_t) -> [(element: AXUIElement, title: String)] {
        let appEl = AXUIElementCreateApplication(pid)
        var raw: CFTypeRef?
        guard AXUIElementCopyAttributeValue(appEl, kAXWindowsAttribute as CFString, &raw) == .success,
              let list = raw as? [AXUIElement] else {
            return []
        }
        var out: [(AXUIElement, String)] = []
        for win in list {
            var subroleRef: CFTypeRef?
            _ = AXUIElementCopyAttributeValue(win, kAXSubroleAttribute as CFString, &subroleRef)
            let subrole = subroleRef as? String ?? ""
            // Skip Finder desktop backdrop, tiny HUDs, and system popovers.
            if subrole == "AXDesktop" || subrole == (kAXSystemDialogSubrole as String) || subrole == (kAXFloatingWindowSubrole as String) {
                continue
            }

            var sizeRef: CFTypeRef?
            if AXUIElementCopyAttributeValue(win, kAXSizeAttribute as CFString, &sizeRef) == .success,
               let axVal = sizeRef {
                var sz = CGSize.zero
                if AXValueGetValue(axVal as! AXValue, .cgSize, &sz), (sz.width < 180 || sz.height < 100) {
                    continue
                }
            }
            var titleRef: CFTypeRef?
            _ = AXUIElementCopyAttributeValue(win, kAXTitleAttribute as CFString, &titleRef)
            let title = (titleRef as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            // Non-standard subroles (like minimized Finder AXDialog windows) must carry a real title.
            if subrole != (kAXStandardWindowSubrole as String) && title.isEmpty {
                continue
            }
            out.append((win, title))
        }
        return out
    }

    // MARK: Floating HUD Panel

    private func ensurePanel() -> NSPanel {
        if let panel { return panel }
        let p = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: hudSize, height: hudSize),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = false
        p.level = .statusBar
        p.ignoresMouseEvents = true
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
        p.hidesOnDeactivate = false
        p.contentView = NSHostingView(rootView: RadialAppSwitcherView(switcher: self, diameter: circleDiameter, panelSize: hudSize))
        self.panel = p
        return p
    }

    private func showPanelAtCursor() {
        let p = ensurePanel()
        let mouse = NSEvent.mouseLocation
        let screen = NSScreen.screens.first(where: { $0.frame.contains(mouse) }) ?? NSScreen.main
        let bounds = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let pad: CGFloat = 16
        let x = min(max(mouse.x - hudSize / 2, bounds.minX + pad), bounds.maxX - hudSize - pad)
        let y = min(max(mouse.y - hudSize / 2, bounds.minY + pad), bounds.maxY - hudSize - pad)
        wheelCenter = CGPoint(x: x + hudSize / 2, y: y + hudSize / 2)
        lastCursorPoint = mouse
        p.setFrame(NSRect(x: x, y: y, width: hudSize, height: hudSize), display: true)
        p.alphaValue = 1
        p.orderFrontRegardless()
    }

    private func hidePanel() {
        isVisible = false
        panel?.orderOut(nil)
    }
}

// MARK: - SwiftUI Circular Wheel View

private struct RadialAppSwitcherView: View {
    @ObservedObject var switcher: RadialAppSwitcher
    let diameter: CGFloat
    let panelSize: CGFloat

    private var ringRadius: CGFloat { diameter * 0.355 }
    private var iconSize: CGFloat { switcher.items.count > 8 ? 36 : 42 }

    var body: some View {
        let count = max(switcher.items.count, 1)
        let selected = switcher.items.indices.contains(switcher.selectedIndex)
            ? switcher.items[switcher.selectedIndex]
            : nil

        ZStack {
            // True circular frosted glass backdrop with full room for its radial drop shadow
            VisualEffectCircle(size: diameter)
                .frame(width: diameter, height: diameter)
                .clipShape(Circle())
                .overlay(
                    Circle()
                        .strokeBorder(Color.white.opacity(0.28), lineWidth: 1)
                )
                .shadow(color: Color.black.opacity(0.22), radius: 14, y: 6)

            // Subtle inner guide ring
            Circle()
                .strokeBorder(Color.primary.opacity(0.08), lineWidth: 1.5)
                .frame(width: ringRadius * 2, height: ringRadius * 2)

            // Continuous silky glowing radial pointer tracking the fingertip 1:1 in real time
            let dialDeg = switcher.dialRadians * 180.0 / Double.pi
            ZStack {
                Circle()
                    .trim(from: 0.0, to: 0.08)
                    .stroke(
                        AngularGradient(
                            colors: [Color.accentColor.opacity(0.0), Color.accentColor.opacity(0.65)],
                            center: .center,
                            startAngle: .degrees(0),
                            endAngle: .degrees(28)
                        ),
                        style: StrokeStyle(lineWidth: 3.5, lineCap: .round)
                    )
                    .frame(width: ringRadius * 2, height: ringRadius * 2)
                    .rotationEffect(.degrees(-90 - 28))

                // Crisp indicator dot on the inner rim of the ring
                Circle()
                    .fill(Color.accentColor)
                    .frame(width: 7, height: 7)
                    .shadow(color: Color.accentColor.opacity(0.7), radius: 4)
                    .offset(y: -(ringRadius - 30))
            }
            .rotationEffect(.degrees(dialDeg))

            // Center hub showing the highlighted app name (+ window title for multi-window apps)
            VStack(spacing: 3) {
                if let selected {
                    Image(nsImage: selected.icon)
                        .resizable()
                        .interpolation(.high)
                        .frame(width: 32, height: 32)
                        .shadow(color: Color.black.opacity(0.2), radius: 4, y: 2)
                    Text(selected.name)
                        .font(.system(size: 12, weight: .semibold))
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .frame(maxWidth: 96)
                    if let title = selected.windowTitle {
                        Text(title)
                            .font(.system(size: 10))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .frame(maxWidth: 96)
                    }
                }
            }
            .padding(10)
            .frame(width: 108, height: 108)
            .background(
                Circle()
                    .fill(.ultraThinMaterial)
                    .overlay(Circle().strokeBorder(Color.white.opacity(0.16), lineWidth: 0.75))
            )

            // App icons arranged around the circle (index 0 at 12 o'clock, advancing clockwise)
            ForEach(Array(switcher.items.enumerated()), id: \.element.id) { index, item in
                let angle = -Double.pi / 2.0 + (2.0 * Double.pi * Double(index) / Double(count))
                let isSelected = index == switcher.selectedIndex
                let ox = CGFloat(cos(angle)) * ringRadius
                let oy = CGFloat(sin(angle)) * ringRadius

                ZStack {
                    if isSelected {
                        Circle()
                            .fill(Color.accentColor.opacity(0.26))
                            .frame(width: iconSize + 14, height: iconSize + 14)
                            .overlay(
                                Circle()
                                    .strokeBorder(Color.accentColor, lineWidth: 2)
                            )
                    }
                    Image(nsImage: item.icon)
                        .resizable()
                        .interpolation(.high)
                        .frame(width: iconSize, height: iconSize)
                        .scaleEffect(isSelected ? 1.14 : 0.92)
                        .opacity(isSelected ? 1.0 : 0.78)
                        .shadow(color: Color.black.opacity(isSelected ? 0.30 : 0.14), radius: isSelected ? 6 : 2, y: 2)
                    if let badge = item.windowBadge {
                        Text("\(badge)")
                            .font(.system(size: 9, weight: .bold, design: .rounded))
                            .foregroundStyle(.white)
                            .frame(width: 15, height: 15)
                            .background(Circle().fill(isSelected ? Color.accentColor : Color.secondary.opacity(0.85)))
                            .offset(x: iconSize * 0.36, y: iconSize * 0.36)
                    }
                }
                .offset(x: ox, y: oy)
                .animation(.spring(response: 0.18, dampingFraction: 0.82), value: switcher.selectedIndex)
            }
        }
        .frame(width: panelSize, height: panelSize)
    }
}

private struct VisualEffectCircle: NSViewRepresentable {
    let size: CGFloat

    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.material = .hudWindow
        view.blendingMode = .behindWindow
        view.state = .active
        view.maskImage = Self.circleMask(diameter: size)
        return view
    }

    func updateNSView(_ nsView: NSVisualEffectView, context: Context) {
        if nsView.maskImage?.size.width != size {
            nsView.maskImage = Self.circleMask(diameter: size)
        }
    }

    private static func circleMask(diameter: CGFloat) -> NSImage {
        let img = NSImage(size: NSSize(width: diameter, height: diameter), flipped: false) { rect in
            NSColor.black.setFill()
            NSBezierPath(ovalIn: rect).fill()
            return true
        }
        img.capInsets = NSEdgeInsets()
        img.resizingMode = .stretch
        return img
    }
}
