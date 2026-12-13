import AppKit
import SwiftUI
import Combine
import ServiceManagement
import CalmMouseCore

/// The settings window, built the way a Mac app's settings usually are: a toolbar of panes
/// along the top, the window titled after the pane on show, and a height that follows that
/// pane's content.
///
/// SwiftUI's `TabView` only draws toolbar tabs inside a `Settings` scene. Hosted in an AppKit
/// window it falls back to the boxed tab strip, so the chrome here is AppKit's
/// `NSTabViewController` and each pane is a SwiftUI form. Type, spacing and sizes come from
/// `Theme` in SettingsDesign.swift.
final class SettingsWindowController: NSWindowController {
    private let panes: SettingsPanesController

    init(settings: Settings, updater: UpdateChecker) {
        let panes = SettingsPanesController(settings: settings, updater: updater)
        self.panes = panes
        let window = NSWindow(contentViewController: panes)
        // Resizable so Devices can be dragged taller or shorter. Every other pane holds the window
        // to its own size (see `sizeWindow(to:)`), and nothing zooms or goes full screen.
        window.styleMask = [.titled, .closable, .miniaturizable, .resizable]
        window.collectionBehavior.insert(.fullScreenNone)
        window.toolbarStyle = .preference
        window.isReleasedWhenClosed = false
        super.init(window: window)
        window.standardWindowButton(.zoomButton)?.isEnabled = false
        panes.sizeWindowToSelectedPane(animated: false)
        window.center()
        NotificationCenter.default.addObserver(forName: NSWindow.didEndLiveResizeNotification, object: window,
                                               queue: nil) { [weak panes] _ in panes?.rememberDevicesHeight() }
    }

    /// Shows this pane, if it is one of the panes on show.
    func select(_ pane: SettingsPane) { panes.select(pane) }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }
}

// MARK: - Panes

enum SettingsPane: String, CaseIterable {
    case general, devices, advanced

    var title: String {
        switch self {
        case .general: return L("General")
        case .devices: return L("Devices")
        case .advanced: return L("Advanced")
        }
    }

    var symbol: String {
        switch self {
        case .general: return "gearshape"
        case .devices: return "computermouse"
        case .advanced: return "gearshape.2"
        }
    }

    /// Devices adds the column that shows the device and what each setting does.
    var width: CGFloat {
        self == .devices ? Theme.Size.deviceColumn + Theme.Size.paneWidth : Theme.Size.paneWidth
    }

    /// Settings saved by 1.1, which had a page per kind of mouse.
    init?(saved raw: String) {
        if let pane = SettingsPane(rawValue: raw) { self = pane; return }
        guard raw == "magicMouse" || raw == "wheel" else { return nil }
        self = .devices
    }
}

/// Lays a pane out at the window's fixed width, at the height its form needs, up to what fits
/// on screen. Beyond that the form scrolls.
private struct PaneFrame<Content: View>: View {
    let width: CGFloat
    let maxHeight: CGFloat
    @ViewBuilder let content: () -> Content

    var body: some View {
        content()
            .frame(width: width)
            .frame(maxHeight: maxHeight)
            .fixedSize(horizontal: false, vertical: true)
    }
}

/// Where the window goes when a tab needs a different size. The tab buttons are centred in the
/// toolbar, so the window keeps its middle (and its title bar): the button just clicked stays
/// under the pointer. Devices is wider than General and Advanced; anchored at the left edge the
/// buttons slid 145 pt sideways on every switch.
enum SettingsWindowFrame {
    static func resized(_ frame: NSRect, to size: NSSize, within screen: NSRect?) -> NSRect {
        var x = (frame.midX - size.width / 2).rounded()
        if let screen, size.width <= screen.width {
            x = min(max(x, screen.minX), screen.maxX - size.width)
        }
        return NSRect(x: x, y: frame.maxY - size.height, width: size.width, height: size.height)
    }
}

private final class SettingsPanesController: NSTabViewController {
    private let settings: Settings
    private let mice = MouseEnvironment.shared
    private var items: [SettingsPane: NSTabViewItem] = [:]
    private var hosts: [SettingsPane: NSHostingController<AnyView>] = [:]
    private var sizeObservers: [NSKeyValueObservation] = []
    private var cancellables = Set<AnyCancellable>()
    private var mouseTimer: Timer?
    private static let selectionKey = "settingsPane"
    /// The content height Devices was last dragged to.
    private static let devicesHeightKey = "settingsDevicesHeight"
    /// What Devices can't be shorter than: its banner and left column at their natural height.
    private var devicesMinimum: CGFloat = 0

    init(settings: Settings, updater: UpdateChecker) {
        self.settings = settings
        super.init(nibName: nil, bundle: nil)
        tabStyle = .toolbar
        transitionOptions = []   // a pane swaps in at once: no crossfade, no sliding

        // Leave room for the menu bar, the Dock and the window's own toolbar.
        let screenHeight = NSScreen.main?.visibleFrame.height ?? 800
        let maxHeight = max(360, min(720, screenHeight - 110))
        let mice = self.mice
        func pane<V: View>(_ pane: SettingsPane, @ViewBuilder _ content: @escaping () -> V) {
            // Devices takes the height it is given (its list scrolls); the others fit their content.
            let host = pane == .devices
                ? NSHostingController(rootView: AnyView(content().frame(width: pane.width).frame(maxHeight: .infinity)))
                : NSHostingController(rootView: AnyView(PaneFrame(width: pane.width, maxHeight: maxHeight, content: content)))
            host.sizingOptions = pane == .devices ? [] : [.preferredContentSize]
            host.title = pane.title     // AppKit titles the window after the selected pane
            let item = NSTabViewItem(viewController: host)
            item.label = pane.title
            item.image = NSImage(systemSymbolName: pane.symbol, accessibilityDescription: pane.title)
            hosts[pane] = host
            items[pane] = item
            // A pane can grow or shrink while it is on show (an update appears, a mouse is
            // plugged in); the window follows.
            sizeObservers.append(host.observe(\.preferredContentSize) { [weak self] host, _ in
                guard let self, self.selectedHost === host else { return }
                self.sizeWindowToSelectedPane(animated: true)
            })
        }
        pane(.general) { GeneralPane(settings: settings, updater: updater, mice: mice) }
        pane(.devices) {
            let onHeight: (CGFloat) -> Void = { [weak self] in self?.devicesMinimumChanged($0) }
            return DevicesPane(settings: settings, mice: mice, onMinimumHeight: onHeight)
        }
        pane(.advanced) { AdvancedPane(settings: settings, mice: mice) }

        showPanesForCurrentMice()
        let saved = SettingsPane(saved: UserDefaults.standard.string(forKey: Self.selectionKey) ?? "") ?? .general
        select(visiblePanes.contains(saved) ? saved : .general)

        // The set of panes follows the mice in use and the Mouse type setting.
        Publishers.Merge(mice.objectWillChange.map { _ in () }, settings.objectWillChange.map { _ in () })
            .receive(on: DispatchQueue.main)
            .sink { [weak self] in self?.showPanesForCurrentMice() }
            .store(in: &cancellables)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    // MARK: Which panes

    /// Every pane, always: the devices themselves are listed inside Devices.
    private var visiblePanes: [SettingsPane] { SettingsPane.allCases }

    private var shownPanes: [SettingsPane] {
        tabViewItems.compactMap { item in items.first { $0.value === item }?.key }
    }

    private var selectedPane: SettingsPane? {
        let index = selectedTabViewItemIndex
        return shownPanes.indices.contains(index) ? shownPanes[index] : nil
    }

    private var selectedHost: NSHostingController<AnyView>? { selectedPane.flatMap { hosts[$0] } }

    private func showPanesForCurrentMice() {
        let wanted = visiblePanes
        let shown = shownPanes
        guard wanted != shown else { return }
        let previous = selectedPane
        // One at a time: assigning `tabViewItems` throws an exception once the toolbar exists.
        for pane in shown where !wanted.contains(pane) {
            if let item = items[pane] { removeTabViewItem(item) }
        }
        for (index, pane) in wanted.enumerated() where !shown.contains(pane) {
            if let item = items[pane] { insertTabViewItem(item, at: index) }
        }
        select(previous.flatMap { wanted.contains($0) ? $0 : nil } ?? .general)
    }

    func select(_ pane: SettingsPane) {
        if let index = shownPanes.firstIndex(of: pane) { selectedTabViewItemIndex = index }
    }

    // MARK: Following the selected pane

    override func tabView(_ tabView: NSTabView, willSelect tabViewItem: NSTabViewItem?) {
        // Fit the window to the incoming pane first, about its middle. Left to itself AppKit
        // resizes it from the left edge as the pane swaps in, and correcting that afterwards
        // made the tab buttons jump sideways and slide back. The pane can only be measured
        // exactly once it is in the window (didSelect fits it again), so the screen waits for
        // the whole switch and shows it in one step.
        view.window?.disableScreenUpdatesUntilFlush()
        if let pane = items.first(where: { $0.value === tabViewItem })?.key { sizeWindow(to: pane, animated: false) }
        super.tabView(tabView, willSelect: tabViewItem)
    }

    override func tabView(_ tabView: NSTabView, didSelect tabViewItem: NSTabViewItem?) {
        super.tabView(tabView, didSelect: tabViewItem)
        if let pane = selectedPane { UserDefaults.standard.set(pane.rawValue, forKey: Self.selectionKey) }
        sizeWindowToSelectedPane(animated: false)
    }

    /// Names the window after the pane and fits it to the pane, keeping the title bar and the
    /// middle where they are (see `SettingsWindowFrame`).
    func sizeWindowToSelectedPane(animated: Bool) {
        if let pane = selectedPane { sizeWindow(to: pane, animated: animated) }
    }

    private func sizeWindow(to pane: SettingsPane, animated: Bool) {
        guard let window = view.window, let host = hosts[pane] else { return }
        window.title = pane.title
        let content = pane == .devices
            ? NSSize(width: pane.width, height: devicesHeight(in: window))
            : host.sizeThatFits(in: NSSize(width: pane.width, height: 10_000))
        guard content.width > 0, content.height > 0 else { return }
        // Free while it changes size, then held to what this pane allows.
        window.contentMinSize = .zero
        window.contentMaxSize = NSSize(width: 100_000, height: 100_000)
        let size = window.frameRect(forContentRect: NSRect(origin: .zero, size: content)).size
        if size != window.frame.size {
            let frame = SettingsWindowFrame.resized(window.frame, to: size, within: window.screen?.visibleFrame)
            window.setFrame(frame, display: true, animate: animated && window.isVisible)
        }
        let actual = window.contentRect(forFrameRect: window.frame).size
        if pane == .devices {
            window.contentMinSize = NSSize(width: pane.width, height: min(devicesMinimum, actual.height))
            window.contentMaxSize = NSSize(width: pane.width, height: max(devicesMaximum(in: window), actual.height))
        } else {
            window.contentMinSize = actual
            window.contentMaxSize = actual
        }
    }

    // MARK: Devices' height

    private func devicesHeight(in window: NSWindow) -> CGFloat {
        let standard = window.contentRect(forFrameRect: NSRect(
            x: 0, y: 0, width: SettingsPane.devices.width, height: DevicesPaneHeight.standardWindow)).height
        let saved = UserDefaults.standard.double(forKey: Self.devicesHeightKey)
        return DevicesPaneHeight.content(saved: saved > 0 ? saved : nil, standard: standard,
                                         minimum: devicesMinimum, maximum: devicesMaximum(in: window))
    }

    private func devicesMaximum(in window: NSWindow) -> CGFloat {
        guard let screen = window.screen ?? NSScreen.main else { return 100_000 }
        return window.contentRect(forFrameRect: NSRect(
            x: 0, y: 0, width: SettingsPane.devices.width, height: screen.visibleFrame.height)).height
    }

    /// The left column reports its natural height once it is laid out, and again when it changes
    /// (a second device adds the switcher).
    private func devicesMinimumChanged(_ height: CGFloat) {
        let height = height.rounded(.up)
        guard abs(height - devicesMinimum) >= 1 else { return }
        devicesMinimum = height
        if selectedPane == .devices { sizeWindowToSelectedPane(animated: false) }
    }

    /// After the person drags the window, Devices opens at that height from then on.
    func rememberDevicesHeight() {
        guard selectedPane == .devices, let window = view.window else { return }
        UserDefaults.standard.set(Double(window.contentRect(forFrameRect: window.frame).height),
                                  forKey: Self.devicesHeightKey)
    }

    // MARK: Watching for mice

    override func viewDidAppear() {
        super.viewDidAppear()
        mice.refresh()
        sizeWindowToSelectedPane(animated: false)
        // Catch a mouse being plugged in or waking up while the window is open.
        mouseTimer?.invalidate()
        mouseTimer = Timer.scheduledTimer(withTimeInterval: 3, repeats: true) { [weak self] _ in
            self?.mice.refresh()
        }
    }

    override func viewDidDisappear() {
        super.viewDidDisappear()
        mouseTimer?.invalidate()
        mouseTimer = nil
    }
}

// MARK: - General

/// The rule for every pane, from Locant's Settings: a row is a title and a control. No line under
/// a row, no footnote under a group. Anything worth explaining is on hover.
private struct GeneralPane: View {
    @ObservedObject var settings: Settings
    @ObservedObject var updater: UpdateChecker
    @ObservedObject var mice: MouseEnvironment
    @State private var launchAtLogin = SettingsHelpers.launchAtLoginEnabled()
    @State private var trusted = AXIsProcessTrusted()
    @State private var showMonitor = false
    private let timer = Timer.publish(every: 2, on: .main, in: .common).autoconnect()

    var body: some View {
        Form {
            // Only while it is missing: a granted permission has no row.
            if !trusted {
                Section {
                    LabeledContent("Accessibility") {
                        HStack(spacing: Theme.Space.medium) {
                            Image(systemName: "exclamationmark.circle.fill").foregroundStyle(.orange)
                            Button("Reset grant…") { SettingsHelpers.resetAccessibilityGrant() }
                                .help("Toggle already ON in System Settings but still not working? The stored grant is stale (usually after a rebuild). Reset it and grant again.")
                            Button("Open Settings…") { SettingsHelpers.openAccessibilityPane() }
                        }
                    }
                }
            }

            Section(L("CalmMouse")) {
                Toggle("Enable CalmMouse", isOn: $settings.enabled)
                Toggle("Launch at login", isOn: Binding(
                    get: { launchAtLogin },
                    set: { launchAtLogin = SettingsHelpers.setLaunchAtLogin($0) }))
                // One choice instead of a switch plus a slider: off, or the level to warn at.
                // Every mouse that reports a level is watched, so it is always here.
                Picker("Low battery warning", selection: lowBatteryChoice) {
                    Text("Off").tag(0)
                    Divider()
                    ForEach(lowBatteryLevels, id: \.self) { Text(L("Below %ld%%", $0)).tag($0) }
                }
                Toggle("Show battery in menu bar", isOn: $settings.showBatteryInMenuBar)
            }

            UpdatesSection(updater: updater)

            Section(L("Support")) {
                LabeledContent("Diagnostics") {
                    HStack(spacing: Theme.Space.medium) {
                        Button("Runtime monitor…") {
                            RuntimeMonitor.shared.refresh()
                            showMonitor = true
                        }
                        Button("Export Diagnostics…") {
                            NotificationCenter.default.post(name: Diagnostics.exportRequested, object: nil)
                        }
                    }
                }
                LabeledContent("Something not right?") {
                    Button("Send Feedback…") {
                        NotificationCenter.default.post(name: Feedback.sendRequested, object: nil)
                    }
                }
                LabeledContent("Like CalmMouse?") {
                    Button {
                        settings.starInviteDone = true      // no need to ask in the menu later
                        NSWorkspace.shared.open(Feedback.repository)
                    } label: {
                        Label("Star on GitHub", systemImage: "star")
                    }
                }
            }
        }
        .formStyle(.grouped)
        .onReceive(timer) { _ in trusted = AXIsProcessTrusted() }
        .sheet(isPresented: $showMonitor) {
            RuntimeMonitorSheet(isPresented: $showMonitor)
        }
    }

    private var lowBatteryLevels: [Int] {
        Set([10, 15, 20, 30, 50, settings.batteryWarningThreshold]).sorted()
    }

    private var lowBatteryChoice: Binding<Int> {
        Binding(
            get: { settings.batteryWarningEnabled ? settings.batteryWarningThreshold : 0 },
            set: { level in
                if level == 0 {
                    settings.batteryWarningEnabled = false
                } else {
                    settings.batteryWarningThreshold = level
                    settings.batteryWarningEnabled = true
                }
            })
    }
}

// MARK: - Runtime Monitor

private struct RuntimeMonitorSheet: View {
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

// MARK: - Updates

/// The version, a way to check, and a row more only while there is an update or a problem.
private struct UpdatesSection: View {
    @ObservedObject var updater: UpdateChecker

    var body: some View {
        Section(L("About")) {
            LabeledContent("Version \(UpdateChecker.currentVersion)") {
                HStack(spacing: Theme.Space.medium) {
                    switch updater.state {
                    case .checking:
                        ProgressView().controlSize(.small)
                    case .downloading, .installing:
                        EmptyView()
                    case .upToDate:
                        Image(systemName: "checkmark.circle.fill")
                            .foregroundStyle(.green)
                            .help("You're up to date.")
                        Button("Check Now") { updater.check(userInitiated: true) }
                    default:
                        Button("Check Now") { updater.check(userInitiated: true) }
                    }
                }
            }

            switch updater.state {
            case .idle, .checking, .upToDate:
                EmptyView()
            case .available(let release):
                LabeledContent("CalmMouse \(release.version) is available.") {
                    HStack(spacing: Theme.Space.medium) {
                        Link("Full release notes ›", destination: release.pageURL)
                        Button("Update Now") { updater.install() }
                            .keyboardShortcut(.defaultAction)
                    }
                }
            case .downloading(let progress):
                ProgressView("Downloading…", value: progress)
            case .installing:
                Label("Installing — CalmMouse will relaunch itself in a moment.",
                      systemImage: "arrow.triangle.2.circlepath")
            case .failed(let message):
                LabeledContent {
                    Link("Download from the website instead ›", destination: UpdateChecker.fallbackPageURL)
                } label: {
                    Label(message, systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                }
            }

            LabeledContent("Welcome Tour") {
                Button("Show") {
                    NotificationCenter.default.post(name: .calmMouseShowOnboarding, object: nil)
                }
            }
        }
    }
}

// MARK: - Magic Mouse

// MARK: Devices

/// One device at a time: on the left the switcher, the device, and what the setting under the
/// pointer does; on the right that device's settings.
private struct DevicesPane: View {
    @ObservedObject var settings: Settings
    @ObservedObject var mice: MouseEnvironment
    /// Told the height the pane can't go below: the banner and the left column. The settings
    /// beside the column scroll, so they don't count.
    let onMinimumHeight: (CGFloat) -> Void
    @StateObject private var focus = PreviewFocus()
    @ObservedObject private var conflicts = ConflictMonitor.shared

    var body: some View {
        let devices = mice.devices(for: settings)
        let selected = devices.first { $0.key == settings.selectedDeviceKey } ?? devices.first
        VStack(spacing: 0) {
            if let message = conflicts.message {
                VStack(spacing: 0) {
                    HStack(alignment: .firstTextBaseline, spacing: Theme.Space.medium) {
                        Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                        Text(message).fixedSize(horizontal: false, vertical: true)
                        Spacer(minLength: 0)
                    }
                    .padding(.horizontal, Theme.Space.large * 2)
                    .padding(.vertical, Theme.Space.large)
                    .background(Color.orange.opacity(0.1))
                    Divider()
                }
                .reportsHeight()
            }
            columns(devices: devices, selected: selected)
        }
        .onAppear { conflicts.refresh() }
        // Out of the layout pass: the window resizes in answer.
        .onPreferenceChange(MinimumHeightKey.self) { height in DispatchQueue.main.async { onMinimumHeight(height) } }
    }

    private func columns(devices: [DeviceEntry], selected: DeviceEntry?) -> some View {
        HStack(alignment: .top, spacing: 0) {
            DeviceColumn(devices: devices, selected: selected, settings: settings, mice: mice, focus: focus)
                .frame(width: Theme.Size.deviceColumn)
            Divider()
            Group {
                if let selected {
                    switch selected.kind {
                    case .magicMouse: MagicMouseForm(settings: settings, device: selected)
                    case .wheelMouse, nil: UnmanagedDeviceForm(settings: settings, device: selected)
                    }
                }
            }
            .frame(width: Theme.Size.paneWidth)
            .environment(\.previewFocus, focus)
            .onHover { inside in if !inside { focus.clear() } }
        }
    }
}

/// Adds up the natural heights of the views that report one: what Devices can't be shorter than.
private struct MinimumHeightKey: PreferenceKey {
    static let defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value += nextValue() }
}

private extension View {
    func reportsHeight() -> some View {
        background(GeometryReader { Color.clear.preference(key: MinimumHeightKey.self, value: $0.size.height) })
    }
}

/// The left column. It explains instead of popovers: point at a row and its animation and
/// caption show here.
private struct DeviceColumn: View {
    let devices: [DeviceEntry]
    let selected: DeviceEntry?
    @ObservedObject var settings: Settings
    @ObservedObject var mice: MouseEnvironment
    @ObservedObject var focus: PreviewFocus

    private static let verticalPadding = Theme.Space.large * 2

    var body: some View {
        VStack(spacing: Theme.Space.large) {
            if devices.count > 1 { switcher.reportsHeight() }
            // The device and what it explains, in the middle of what is left. The column is as
            // tall as the window, and the window can be dragged taller.
            VStack(spacing: Theme.Space.large) {
                showcase
                caption
            }
            .reportsHeight()
            .frame(maxHeight: .infinity)
        }
        .padding(.horizontal, (Theme.Size.deviceColumn - 250) / 2)
        .padding(.vertical, Self.verticalPadding)
        .frame(maxHeight: .infinity, alignment: .top)
        .transformPreference(MinimumHeightKey.self) {
            $0 += 2 * Self.verticalPadding + (devices.count > 1 ? Theme.Space.large : 0)
        }
    }

    /// The same height whether the pointer is on a setting or not, so the window never resizes
    /// on hover.
    @ViewBuilder private var showcase: some View {
        if let selected, let model = deviceModel(selected) {
            if model.isMagicMouse {
                // The rendered mouse plays each setting's story on itself.
                MouseShowcase(preview: focus.preview, connected: selected.connected,
                              presetID: settings.activePreset?.id) { details(selected, turnHint: true) }
            } else {
                // Turns like the Magic Mouse; pointing at a setting shows its sketch instead.
                ZStack(alignment: .top) {
                    MouseShowcase(model: model, preview: nil, connected: selected.connected) {
                        details(selected, turnHint: true)
                    }
                    .opacity(focus.preview == nil ? 1 : 0)
                    .animation(.easeOut(duration: 0.2), value: focus.preview == nil)
                    if let preview = focus.preview {
                        PreviewCanvas(preview: preview)
                            .frame(width: 250, height: 150)
                            .padding(.top, (MouseStage.size.height - 150) / 2)
                    }
                }
            }
        } else if let selected {
            ZStack(alignment: .top) {
                hero(selected).opacity(focus.preview == nil ? 1 : 0)
                if let preview = focus.preview {
                    PreviewCanvas(preview: preview).frame(width: 250, height: 150)
                }
            }
        } else if let preview = focus.preview {
            PreviewCanvas(preview: preview).frame(width: 250, height: 150)
        }
    }

    /// The rendered device for an entry: what it is handled as, so a mouse switched with
    /// "Treat as" shows as what it is treated as. A mouse CalmMouse leaves alone keeps its symbol.
    private func deviceModel(_ device: DeviceEntry) -> DeviceModel? {
        device.kind == .magicMouse ? .magicMouse : nil
    }

    /// Always room for three lines, the longest any caption runs to (`DeviceCaptionTests`), so
    /// pointing at another setting moves nothing.
    private var caption: some View {
        Text(" \n \n ")
            .lineSpacing(Theme.Space.small)
            .frame(maxWidth: .infinity)
            .hidden()
            .overlay(alignment: .top) {
                Text(focus.caption ?? L("Point at a setting\nto see what it does."))
                    .multilineTextAlignment(.center)
                    .lineSpacing(Theme.Space.small)
                    .foregroundStyle(focus.caption == nil ? .secondary : .primary)
                    .fixedSize(horizontal: false, vertical: true)
            }
    }

    private func symbol(_ device: DeviceEntry) -> String {
        device.kind == .magicMouse || device.detected == .magicMouse ? "magicmouse" : "computermouse"
    }

    private func batteryText(_ device: DeviceEntry) -> String? {
        if let level = mice.batteries[device.name] { return "\(level)%" }
        return device.connected ? nil : L("Not connected")
    }

    private func hero(_ device: DeviceEntry) -> some View {
        VStack(spacing: Theme.Space.medium) {
            Image(systemName: symbol(device))
                .font(.system(size: 72, weight: .ultraLight))
                .foregroundStyle(.secondary)
                .frame(height: 150)
            details(device, turnHint: false)
        }
    }

    private func details(_ device: DeviceEntry, turnHint: Bool) -> some View {
        VStack(spacing: Theme.Space.small) {
            Text(device.name)
                .font(.headline)
                .lineLimit(1)
            if let detail = device.detail {
                Text(detail).foregroundStyle(.secondary)
            }
            if let battery = batteryText(device) {
                Text(battery).foregroundStyle(.secondary)
            }
            if turnHint {
                Text(L("Drag to turn · double-click to put back"))
                    .font(Theme.Text.detail)
                    .foregroundStyle(.secondary)
                    .padding(.top, Theme.Space.small)
            }
        }
    }

    /// One row per device, so long names and many devices both fit.
    private var switcher: some View {
        VStack(spacing: 2) {
            ForEach(devices) { device in
                let isSelected = device.key == selected?.key
                Button {
                    settings.selectedDeviceKey = device.key
                    focus.clear()
                } label: {
                    HStack(spacing: Theme.Space.medium) {
                        Image(systemName: symbol(device))
                            .frame(width: Theme.Size.rowIcon)
                        Text(device.detail.map { "\(device.name) · \($0)" } ?? device.name)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Spacer(minLength: Theme.Space.small)
                        if let battery = batteryText(device) {
                            Text(battery).foregroundStyle(.secondary)
                        }
                    }
                    .padding(.horizontal, Theme.Space.medium)
                    .frame(height: 30)
                    .background(RoundedRectangle(cornerRadius: 7)
                        .fill(isSelected ? Color.accentColor.opacity(0.16) : .clear))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(isSelected ? .isSelected : [])
            }
        }
    }
}

/// "Treat as", at the foot of every connected device's settings.
private struct TreatAsSection: View {
    @ObservedObject var settings: Settings
    let device: DeviceEntry

    var body: some View {
        if device.connected {
            Section {
                ExplainedRow(caption: L("Only if CalmMouse took this mouse\nfor the wrong kind.")) {
                    Picker("Treat as", selection: Binding(
                        get: { settings.typeOverride(key: device.key, name: device.name) },
                        set: { settings.setTypeOverride($0, key: device.key, name: device.name) })) {
                        Text("Automatic").tag(MouseTypeSetting.automatic)
                        Divider()
                        Text("Magic Mouse").tag(MouseTypeSetting.magicMouse)
                        Text("Wheel mouse").tag(MouseTypeSetting.wheelMouse)
                    }
                }
            }
        }
    }
}

/// A mouse CalmMouse leaves alone: only "Treat as".
private struct UnmanagedDeviceForm: View {
    @ObservedObject var settings: Settings
    let device: DeviceEntry

    var body: some View {
        Form {
            Section {
                Text("CalmMouse has nothing to change on this mouse.")
                    .foregroundStyle(.secondary)
            }
            TreatAsSection(settings: settings, device: device)
        }
        .formStyle(.grouped)
    }
}

private enum MagicMouseTab: String, CaseIterable, Identifiable {
    case basics
    case gestures
    case grip

    var id: String { rawValue }
    var title: String {
        switch self {
        case .basics:   return L("Basics")
        case .gestures: return L("Gestures")
        case .grip:     return L("Grip")
        }
    }

    static var available: [MagicMouseTab] {
        TapController.isSupported ? allCases : [.basics]
    }
}

/// Settings every Magic Mouse shares, organised into clean sub-tabs so each view stays uncluttered.
private struct MagicMouseForm: View {
    @ObservedObject var settings: Settings
    @ObservedObject private var grip = GripProfileStore.shared
    let device: DeviceEntry
    @AppStorage("magicMouseSettingsTab") private var selectedTabRaw = MagicMouseTab.basics.rawValue
    @AppStorage("showFineTuning") private var showFineTuning = false

    private var selectedTab: Binding<MagicMouseTab> {
        Binding(
            get: {
                let tab = MagicMouseTab(rawValue: selectedTabRaw) ?? .basics
                return MagicMouseTab.available.contains(tab) ? tab : .basics
            },
            set: { selectedTabRaw = $0.rawValue }
        )
    }

    var body: some View {
        VStack(spacing: 0) {
            Picker("", selection: selectedTab) {
                ForEach(MagicMouseTab.available) { tab in
                    Text(tab.title).tag(tab)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .padding(.horizontal, 20)
            .padding(.top, 12)
            .padding(.bottom, 10)

            Divider()

            Form {
                switch selectedTab.wrappedValue {
                case .basics:
                    basicsContent
                case .gestures:
                    gesturesContent
                case .grip:
                    gripContent
                }
            }
            .formStyle(.grouped)
        }
    }

    @ViewBuilder private var basicsContent: some View {
        Section("Presets") {
            ForEach(Preset.builtIn) { preset in
                PresetCard(preset: preset,
                           isActive: settings.currentPresetValues == preset.values,
                           apply: { settings.apply(preset) })
            }
        }

        Section("Pointer") {
            ExplainedRow(caption: L("How fast the Magic Mouse pointer moves.\nWorks in both linear and accelerated modes; trackpad stays untouched.")) {
                SliderRow("Tracking speed", value: $settings.magicMouseAcceleration, in: 0.0...8.0, step: 0.25,
                          reading: String(format: "%.2f", settings.magicMouseAcceleration))
            }
            ExplainedRow(caption: L("Linear cursor movement for precision.\nTrackpad acceleration stays untouched.")) {
                Toggle("Disable pointer acceleration", isOn: $settings.disableMagicMouseAcceleration)
            }
        }

        Section("Scrolling") {
            ExplainedRow(preview: .blockWhileClick,
                         caption: L("Automatically blocks scroll during clicks, absorbs click wobble,\nand filters side-edge grip grazes.")) {
                Toggle("Smart click & palm protection", isOn: smartProtection)
            }
            ExplainedRow(preview: settings.blockHorizontalScroll ? .ignoreSideways : .straightLines,
                         caption: L("Straight lines: a swipe can't drift.\nUp and down only: no sideways at all.")) {
                Picker("Direction", selection: direction) {
                    Text("Any direction").tag(0)
                    Text("Straight lines").tag(1)
                    Text("Up and down only").tag(2)
                }
            }
            ExplainedRow(caption: L("Multiplies Magic Mouse scroll distance.\n1.0× matches macOS default.")) {
                SliderRow("Scroll speed", value: $settings.scrollSpeed, in: 0.25...3.0, step: 0.05,
                          reading: String(format: "%.2g×", settings.scrollSpeed))
            }
            ExplainedRow(preview: .reverseScroll(on: settings.reverseMagicMouseScroll),
                         caption: L("Flips only the Magic Mouse.\nThe trackpad stays as it is.")) {
                Toggle("Reverse direction", isOn: $settings.reverseMagicMouseScroll)
            }
        }

        Section {
            if showFineTuning { fineTuningRows }
        } header: {
            DisclosureHeader(isExpanded: $showFineTuning) { Text("Fine-tuning") }
        }

        TreatAsSection(settings: settings, device: device)
    }

    @ViewBuilder private var gesturesContent: some View {
        tapSection
        browserGesturesSection
    }

    @ViewBuilder private var gripContent: some View {
        gripLearningSection
        Section("3D Visuals") {
            ExplainedRow(caption: L("Projects your scroll lane (blue) and\nresting grip zones (amber) onto the mouse.")) {
                Toggle("Show grip heatmap", isOn: $settings.showGripHeatmap)
            }
            ExplainedRow(caption: L("Shows live fingertips, swipe trails\nand the tap area on the mouse model.")) {
                Toggle("Live touch overlay", isOn: $settings.liveTouchOverlay)
            }
        }
    }

    /// Unified protection toggle: manages click-scroll blocking, pre-click lock/freeze,
    /// click anti-jitter, and side-edge palm rejection as one adaptive safeguard.
    private var smartProtection: Binding<Bool> {
        Binding(
            get: { settings.blockScrollWhileClicked },
            set: { on in
                settings.blockScrollWhileClicked = on
                settings.preClickScrollLock = on
                settings.preClickPointerFreeze = on
                settings.clickAntiJitter = on
                if on && settings.edgeRejectionMargin < 0.01 {
                    settings.edgeRejectionMargin = 0.06
                } else if !on {
                    settings.edgeRejectionMargin = 0.0
                }
            })
    }

    /// Straight lines and up-and-down-only were two switches; they are one choice now.
    private var direction: Binding<Int> {
        Binding(
            get: { settings.blockHorizontalScroll ? 2 : (settings.axisLock ? 1 : 0) },
            set: { choice in
                settings.blockHorizontalScroll = choice == 2
                if choice != 2 { settings.axisLock = choice == 1 }
            })
    }

    /// The three-way choice from 1.1, kept only for someone who picked "A double-tap" there.
    private var rightClickChoice: Binding<Int> {
        Binding(
            get: { !settings.tapRightClick ? 0 : (settings.tapRightClickMode == .rightSide ? 1 : 2) },
            set: { choice in
                settings.tapRightClick = choice != 0
                if choice == 1 { settings.tapRightClickMode = .rightSide }
                if choice == 2 { settings.tapRightClickMode = .doubleTap }
            })
    }

    private var tapsRightSide: Binding<Bool> {
        Binding(
            get: { settings.tapRightClick },
            set: { on in
                settings.tapRightClick = on
                if on { settings.tapRightClickMode = .rightSide }
            })
    }

    private var tapSection: some View {
        Section("Clicking") {
            ExplainedRow(caption: L("Tap with three fingers to middle-click.\nWorks even when Tap to click is off.")) {
                Toggle("Three-finger middle click", isOn: $settings.threeFingerMiddleClick)
            }
            ExplainedRow(preview: .tapToClick,
                         caption: L("A light tap clicks.\nPressing the mouse still works.")) {
                Toggle("Tap to click", isOn: $settings.tapToClick)
            }

            // The rest only means something once taps click.
            if settings.tapToClick {
                if settings.tapRightClick && settings.tapRightClickMode == .doubleTap {
                    ExplainedRow(preview: .tapRightClick(doubleTap: true),
                                 caption: L("Tap twice quickly to right-click.\nPress the mouse to double-click.")) {
                        Picker("Tap to right-click", selection: rightClickChoice) {
                            Text("Off").tag(0)
                            Text("A tap on the right side").tag(1)
                            Text("A double-tap").tag(2)
                        }
                    }
                } else {
                    ExplainedRow(preview: .tapRightClick(doubleTap: false),
                                 caption: L("Tap the right side to right-click.\nTaps elsewhere are normal clicks.")) {
                        Toggle("Tap the right side to right-click", isOn: tapsRightSide)
                    }
                }
                ExplainedRow(preview: .tapAndDrag,
                             caption: L("Tap twice and leave your finger down.\nMove the mouse right away to drag.\nLift your finger to drop.")
                                + (settings.tapRightClick && settings.tapRightClickMode == .rightSide
                                   ? "\n" + L("Use the left or middle of the mouse.") : "")) {
                    Toggle("Double Tap Drag", isOn: $settings.tapAndDrag)
                }
                ExplainedRow(preview: .tapZone(depth: settings.tapZoneDepth),
                             caption: L("Only taps near the front count.\nYour grip can't click by accident.")) {
                    Toggle("Front of the mouse only", isOn: $settings.tapZoneEnabled)
                }
            }
        }
    }

    private var browserGesturesSection: some View {
        Section("Browser Gestures") {
            ExplainedRow(caption: L("Use multi-finger gestures to switch\nor close tabs without a plugin.")) {
                Toggle("Enable browser gestures", isOn: $settings.browserGesturesEnabled)
            }
            if settings.browserGesturesEnabled {
                ExplainedRow(caption: L("Only fires in web browsers so other\napps never close by accident.")) {
                    Toggle("Web browsers only", isOn: $settings.browserGesturesBrowsersOnly)
                }
                ExplainedRow(caption: L("Double-tap with two fingers.\nTurn off Mission Control in Mouse settings.")) {
                    gesturePicker("Two-finger double-tap", selection: $settings.twoFingerDoubleTapAction)
                }
                ExplainedRow(caption: L("Swipe forward with two fingers.\nLeaves macOS Space switching untouched.")) {
                    gesturePicker("Two-finger swipe up", selection: $settings.twoFingerSwipeUpAction)
                }
                ExplainedRow(caption: L("Swipe back with two fingers.\nLeaves macOS Space switching untouched.")) {
                    gesturePicker("Two-finger swipe down", selection: $settings.twoFingerSwipeDownAction)
                }
            }
        }
    }

    private func gesturePicker(_ title: LocalizedStringKey, selection: Binding<BrowserGestureAction>) -> some View {
        Picker(title, selection: selection) {
            ForEach(BrowserGestureAction.allCases, id: \.self) { action in
                Text(LocalizedStringKey(action.label)).tag(action)
            }
        }
    }

    private var gripLearningSection: some View {
        Section("Grip learning") {
            ExplainedRow(caption: L("Adapts wrist tilt, side margins and click\nthresholds from your learned grip.")) {
                Toggle("Adaptive grip precision", isOn: $settings.gripAdaptiveEnabled)
            }
            ExplainedRow(caption: L("Learns your hand posture silently.\nTurn off once trained to lock the model.")) {
                Toggle("Continuous learning", isOn: $settings.gripLearningEnabled)
            }
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(String(format: L("Samples: %d (%d%%)"), grip.totalSamples, grip.confidencePercent))
                        .font(.callout)
                    Text(String(format: L("Tilt %+.1f° · Edges L %d%% / R %d%% · Split %d%%"),
                                grip.scrollTiltDegrees, grip.leftEdgePercent, grip.rightEdgePercent, grip.rightSplitPercent))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                }
                Spacer()
                Button("Reset grip") {
                    grip.reset(baseEdgeMargin: settings.edgeRejectionMargin)
                }
                .disabled(grip.totalSamples == 0)
            }
        }
    }

    /// The sliders, and the rarer second way to drag. Each slider only shows while the switch
    /// it tunes is on.
    @ViewBuilder private var fineTuningRows: some View {
        ExplainedRow(preview: .momentum(on: settings.momentumEnabled),
                     caption: L("On: the page glides after a swipe.\nOff: it stops when your finger does.")) {
            Toggle("Keep gliding after a swipe", isOn: $settings.momentumEnabled)
        }
        if settings.momentumEnabled {
            ExplainedRow(preview: .momentum(on: true),
                         caption: L("How long the page keeps gliding\nafter your finger lifts.")) {
                SliderRow("Glide length", value: $settings.momentumDecay, in: 0...1, step: 0.05,
                          reading: settings.momentumDecay <= 0.01 ? L("Off") : "\(Int((settings.momentumDecay * 100).rounded()))%")
            }
        }
        if !settings.blockHorizontalScroll {
            ExplainedRow(caption: L("Tames sensitive sideways scrolling\nwithout turning it off completely.")) {
                SliderRow("Horizontal scroll speed", value: $settings.horizontalScrollSpeed, in: 0.1...2.0, step: 0.05,
                          reading: String(format: "%.2g×", settings.horizontalScrollSpeed))
            }
        }
        ExplainedRow(caption: L("Flat: steady precision on fast flicks.\nBoost: fast flicks travel further.")) {
            SliderRow("Scroll acceleration", value: $settings.scrollAcceleration, in: 0.5...2.0, step: 0.05,
                      from: "Flat", to: "Boost")
        }
        ExplainedRow(caption: L("Smooths micro-jitter when scrolling slowly.\nFast flicks stay instant.")) {
            SliderRow("Low-speed smoothing", value: $settings.scrollSmoothing, in: 0.0...1.0, step: 0.05,
                      reading: settings.scrollSmoothing <= 0.01 ? L("Off") : "\(Int((settings.scrollSmoothing * 100).rounded()))%")
        }
        if TapController.isSupported {
            ExplainedRow(caption: L("Ignores thumb or finger grazes\non the thin side edges.")) {
                SliderRow("Edge grip rejection", value: $settings.edgeRejectionMargin, in: 0.0...0.15, step: 0.01,
                          reading: settings.edgeRejectionMargin <= 0.005 ? L("Off") : "\(Int((settings.edgeRejectionMargin * 100).rounded()))%")
            }
        }
        if settings.blockScrollWhileClicked {
            ExplainedRow(preview: .settleAfterRelease,
                         caption: L("A short pause after you let go,\nso a lifting finger can't scroll.")) {
                SliderRow("Hold still after you let go",
                          value: Binding(get: { Double(settings.releaseGraceMs) },
                                         set: { settings.releaseGraceMs = Int($0.rounded()) }),
                          in: 0...800, step: 50,
                          reading: settings.releaseGraceMs == 0 ? L("Off") : String(format: "%.2g s", Double(settings.releaseGraceMs) / 1000))
            }
        }
        ExplainedRow(preview: .ignoreNudges,
                     caption: L("Scrolling waits for this much travel.\nA resting finger can't move the page.")) {
            SliderRow("Ignore small finger nudges", value: $settings.deadZone, in: 0...40, step: 1,
                      reading: settings.deadZone == 0 ? L("Off") : "\(Int(settings.deadZone)) pt")
        }
        if settings.axisLock && !settings.blockHorizontalScroll {
            ExplainedRow(caption: L("How far a swipe goes before it locks.")) {
                SliderRow("Lock direction after sliding", value: $settings.axisLockThreshold, in: 2...40, step: 1,
                          reading: "\(Int(settings.axisLockThreshold)) pt")
            }
        }
        if settings.tapToClick {
            ExplainedRow(preview: .tapToClick,
                         caption: L("Firm: only quick, deliberate taps.\nLight: gentler, slower taps too.")) {
                SliderRow("Tap firmness", value: $settings.tapSensitivity, in: 0...1, from: "Firm", to: "Light")
            }
            if settings.tapZoneEnabled {
                ExplainedRow(preview: .tapZone(depth: settings.tapZoneDepth),
                             caption: L("How far back from the front\na tap still counts.")) {
                    SliderRow("Size of the tap area", value: $settings.tapZoneDepth, in: 0.25...0.75, step: 0.05,
                              reading: "\(Int((settings.tapZoneDepth * 100).rounded()))%")
                }
            }
            ExplainedRow(preview: .twoFingerDrag,
                         caption: L("Rest two fingers and hold a moment.\nMove the mouse to drag.\nLift your fingers to drop.")) {
                Toggle("Two-finger drag", isOn: $settings.twoFingerDrag)
            }
        }
    }
}

/// One preset card: icon, name, and a Use button or a check. What it does is on hover.
private struct PresetCard: View {
    let preset: Preset
    let isActive: Bool
    let apply: () -> Void
    var remove: (() -> Void)? = nil

    var body: some View {
        ExplainedRow(preview: preset.story, caption: L(preset.summary)) {
            LabeledContent {
                HStack(spacing: Theme.Space.medium) {
                    if let remove {
                        Button(action: remove) { Image(systemName: "trash") }
                            .buttonStyle(.borderless)
                            .foregroundStyle(.secondary)
                            .help("Delete this preset")
                    }
                    if isActive {
                        Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                    } else {
                        Button("Use", action: apply)
                    }
                }
            } label: {
                Label {
                    // Built-in preset names have .strings entries; a custom preset's name misses
                    // the table and falls back to itself, which is what we want.
                    Text(LocalizedStringKey(preset.name))
                } icon: {
                    // One width for every symbol, or each preset's name starts somewhere different.
                    Image(systemName: preset.symbolName)
                        .font(Theme.Text.rowSymbol)
                        .foregroundStyle(Color.accentColor)
                        .frame(width: Theme.Size.rowIcon)
                }
            }
        }
    }
}

private extension Preset {
    /// The story a built-in preset's row plays: the thing it is mostly about.
    var story: SettingPreview? {
        switch name {
        case Preset.justFixClicking.name: return .blockWhileClick
        case Preset.extraSteady.name: return .straightLines
        case Preset.trackpadFeel.name: return .tapToClick
        default: return nil
        }
    }
}

// MARK: - Advanced

private struct AdvancedPane: View {
    @ObservedObject var settings: Settings
    @ObservedObject var mice: MouseEnvironment
    @State private var expandedRule: UUID?
    @State private var showCombinations = false

    private let singleKeys: [ModifierCombo] = [.command, .option, .control, .shift]
    private let combinations: [ModifierCombo] = [[.command, .option], [.command, .shift], [.control, .option]]

    var body: some View {
        Form {
            appsSection
            shortcutsSection
        }
        .formStyle(.grouped)
        .onAppear {
            // Don't hide a combination that is already doing something.
            if combinations.contains(where: { settings.modifierActions[$0] != nil }) { showCombinations = true }
        }
    }

    private var appsSection: some View {
        Section {
            ForEach($settings.appRules) { $rule in
                DisclosureHeader(isExpanded: Binding(
                    get: { expandedRule == rule.id },
                    set: { expandedRule = $0 ? rule.id : nil })) {
                        Image(nsImage: Self.icon(forBundleID: rule.bundleID))
                            .resizable().frame(width: Theme.Size.rowIcon, height: Theme.Size.rowIcon)
                        Text(rule.name.isEmpty ? rule.bundleID : rule.name)
                        if !rule.enabled {
                            Image(systemName: "pause.circle").foregroundStyle(.secondary)
                        }
                    }
                if expandedRule == rule.id {
                    Toggle("Rule enabled", isOn: $rule.enabled)
                    TriToggle(title: L("Ignore Magic Mouse scrolling"), value: $rule.disableScrollEntirely)
                    TriToggle(title: L("Don't scroll while clicking"), value: $rule.blockScrollWhileClicked)
                    TriToggle(title: L("Ignore sideways scrolling"), value: $rule.blockHorizontalScroll)
                    TriToggle(title: L("Keep gliding after a swipe"), value: $rule.momentumEnabled)
                    TriToggle(title: L("Scroll in straight lines"), value: $rule.axisLock)
                    HStack {
                        Spacer()
                        Button("Remove", role: .destructive) { settings.removeRule(id: rule.id) }
                    }
                }
            }
            LabeledContent("Add an App") {
                Button("Choose…") { addApp() }
            }
        } header: {
            ExplainedRow(caption: L("Rules apply while that app is in front.\n“Default” follows the Magic Mouse page.")) {
                Text("Apps")
                Spacer()
            }
        }
    }

    private static func icon(forBundleID bundleID: String) -> NSImage {
        if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) {
            return NSWorkspace.shared.icon(forFile: url.path)
        }
        return NSImage(systemSymbolName: "app.dashed", accessibilityDescription: nil) ?? NSImage()
    }

    private func addApp() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.application]
        panel.directoryURL = URL(fileURLWithPath: "/Applications")
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let url = panel.url,
              let bundle = Bundle(url: url), let bundleID = bundle.bundleIdentifier else { return }
        let name = FileManager.default.displayName(atPath: url.path).replacingOccurrences(of: ".app", with: "")
        if let existing = settings.rule(for: bundleID) {
            expandedRule = existing.id
            return
        }
        var rule = AppRule(bundleID: bundleID, name: name)
        rule.disableScrollEntirely = false
        settings.upsert(rule)
        expandedRule = rule.id
    }

    private var shortcutsSection: some View {
        Section {
            ForEach(singleKeys, id: \.rawValue) { actionPicker($0) }
            DisclosureHeader(isExpanded: $showCombinations) { Text("More key combinations") }
            if showCombinations {
                ForEach(combinations, id: \.rawValue) { actionPicker($0) }
            }
        } header: {
            ExplainedRow(preview: .keyZoom,
                         caption: L("Hold a key while you scroll\nto do the action you picked.")) {
                Text("Shortcuts")
                Spacer()
            }
        }
    }

    private func actionPicker(_ combo: ModifierCombo) -> some View {
        Picker(L("While holding %@", combo.label), selection: Binding(
            get: { settings.modifierActions[combo] ?? .normal },
            set: { action in
                var m = settings.modifierActions
                if action == .normal { m.removeValue(forKey: combo) } else { m[combo] = action }
                settings.modifierActions = m
            })) {
                ForEach(ScrollAction.allCases, id: \.self) { Text(LocalizedStringKey($0.label)).tag($0) }
            }
    }
}

/// Off / On / Inherit picker for an optional override.
private struct TriToggle: View {
    let title: String
    @Binding var value: Bool?

    var body: some View {
        Picker(title, selection: Binding(
            get: { value == nil ? 0 : (value! ? 1 : 2) },
            set: { value = $0 == 0 ? nil : ($0 == 1) })) {
                Text("Default").tag(0)
                Text("On").tag(1)
                Text("Off").tag(2)
            }
    }
}

// MARK: - Helpers

enum SettingsHelpers {
    static func launchAtLoginEnabled() -> Bool {
        guard Bundle.main.bundleIdentifier != nil else { return false }
        return SMAppService.mainApp.status == .enabled
    }

    /// Returns the state actually achieved (so a failed toggle snaps back in the UI).
    static func setLaunchAtLogin(_ enable: Bool) -> Bool {
        guard Bundle.main.bundleIdentifier != nil else { return false }
        do {
            if enable { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
        } catch {
            let alert = NSAlert()
            alert.messageText = L("Couldn't change the login item")
            alert.informativeText = error.localizedDescription + "\n\n"
                + L("Launch at login only works when CalmMouse runs from an app bundle (e.g. /Applications).")
            alert.runModal()
        }
        return SMAppService.mainApp.status == .enabled
    }

    /// Removes our own TCC row (`tccutil reset Accessibility <bundle id>`) — allowed for one's own
    /// bundle without admin rights — then re-prompts so the fresh grant matches the current signature.
    static func resetAccessibilityGrant() {
        let bundleID = Bundle.main.bundleIdentifier ?? "com.mose.app"
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/tccutil")
        proc.arguments = ["reset", "Accessibility", bundleID]
        try? proc.run()
        proc.waitUntilExit()
        // Prompt again; the app's normal polling picks the grant up as soon as it's flipped.
        // This deliberate click is the one system dialog for the freshly-reset grant — mark it
        // shown so the next launch doesn't queue a second dialog on top.
        Settings.shared.accessibilityPromptShown = true
        let opts = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(opts)
        openAccessibilityPane()
    }

    static func openAccessibilityPane() {
        let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!
        NSWorkspace.shared.open(url)
    }
}


/// How tall the Devices pane is: what the person last dragged it to, or a window about 600 pt
/// tall, never shorter than its left column needs, and no taller than the screen unless that
/// column needs it.
enum DevicesPaneHeight {
    static let standardWindow: CGFloat = 600

    static func content(saved: CGFloat?, standard: CGFloat, minimum: CGFloat, maximum: CGFloat) -> CGFloat {
        max(min(saved ?? standard, maximum), minimum)
    }
}
