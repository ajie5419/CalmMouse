import AppKit
import ServiceManagement
import CalmMouseCore

final class AppDelegate: NSObject, NSApplicationDelegate {
    private let settings = Settings.shared
    private let blocker = ScrollBlocker()
    private lazy var tap = EventTap(blocker: blocker)
    private let battery = BatteryMonitor()
    private let tapRecognizer = TapRecognizer()
    private lazy var tapToClick = TapController(recognizer: tapRecognizer)
    private let updater = UpdateChecker()
    private let mice = MouseEnvironment.shared
    private let pointerSpeed = PointerSpeedController()

    private var statusItem: NSStatusItem!
    private var settingsWindow: SettingsWindowController?
    private var onboardingWindow: OnboardingWindowController?
    private var permissionTimer: Timer?
    private var lowBatteryFlag = false

    // Menu items refreshed on open.
    private let statusLine = NSMenuItem(title: "", action: nil, keyEquivalent: "")
    /// One line per connected mouse that reports its charge; rebuilt each time the menu opens.
    private var batteryLines: [NSMenuItem] = []
    private let permissionItem = NSMenuItem(title: L("Grant Accessibility permission…"), action: #selector(openAccessibility), keyEquivalent: "")
    private let updateItem = NSMenuItem(title: "", action: #selector(openUpdate), keyEquivalent: "")
    private let enabledItem = NSMenuItem(title: L("mosE enabled"), action: #selector(toggleEnabled), keyEquivalent: "")
    private let perAppItem = NSMenuItem(title: L("Ignore scrolling in this app"), action: #selector(togglePerApp), keyEquivalent: "")
    private let starInviteItem = NSMenuItem(title: "", action: #selector(acceptStarInvite), keyEquivalent: "")
    /// How much of `tap.swallowedCount` is already in `settings.blockedScrollsTotal`.
    private var blockedScrollsSaved = 0

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        buildStatusItem()

        // Tap-to-click context: physical Magic Mouse buttons and real scrolling both veto taps.
        tap.onMagicButton = { [weak self] isDown, t in
            self?.tapToClick.physicalButton(isDown: isDown, at: t)
            GripProfileStore.shared.physicalButton(isDown: isDown)
        }
        tap.onMagicPhysicalClick = { [weak self] button, t in
            guard let self else { return }
            GripProfileStore.shared.notePhysicalClick(
                button: button,
                touches: self.tapToClick.lastRawTouches,
                at: t,
                baseEdgeMargin: self.settings.edgeRejectionMargin
            )
        }
        tap.onMagicScroll = { [weak self] magnitude, t in self?.tapToClick.scrollActivity(deltaMagnitude: magnitude, at: t) }
        tap.onMagicHorizontalScroll = { [weak self] t in self?.tapToClick.noteNativeHorizontalScroll(at: t) }
        tapToClick.onActiveTouchCountChanged = { [weak self] count in
            guard let self else { return }
            self.tap.updateActiveTouchCount(count, threeFingerMiddleEnabled: self.settings.threeFingerMiddleClick)
        }
        tapToClick.onDragPressChanged = { [weak self] clickState in self?.tap.syntheticDragClickState = clickState }
        tapToClick.onTwoFingerSwipeSuppressChanged = { [weak self] swiping in
            self?.updateMultiFingerScrollSuppression(swiping: swiping)
        }
        tapToClick.onCircleScrollSuppressChanged = { [weak self] _ in
            guard let self else { return }
            self.updateMultiFingerScrollSuppression(swiping: self.tapToClick.gestures.isTwoFingerVerticalSwiping)
        }
        tapToClick.onBrowserGestureFired = { [weak self] in
            self?.tap.withBlocker { $0.suppressExternally(until: MachTime.now() + 0.30) }
        }
        tapToClick.onPreClickDetected = { [weak self] in
            guard let self, self.settings.enabled else { return }
            let now = MachTime.now()
            if self.settings.preClickScrollLock {
                self.tap.withBlocker { $0.suppressPreClick(until: now + 0.09) }
            }
            if self.settings.preClickPointerFreeze {
                self.tap.notePreClick(at: now)
            }
        }
        tapToClick.onRestingHorizontalScroll = { [weak self] output in
            guard let self, self.settings.enabled else { return }
            let (cfg, isBlocked) = self.tap.withBlocker { ($0.config, $0.isBlocking(at: MachTime.now())) }
            guard !cfg.disableScrollEntirely, !cfg.blockHorizontalScroll else { return }
            let momentum = cfg.momentumEnabled ? cfg.momentumDecay : 0.0
            if case .ended = output {
                self.tapToClick.postSyntheticHorizontalScroll(
                    output, scale: 1.0, acceleration: cfg.scrollAcceleration,
                    reverse: cfg.reverseMagicMouseScroll,
                    smoothing: cfg.scrollSmoothing, momentumDecay: momentum
                )
                return
            }
            guard !isBlocked else { return }
            let scale = cfg.scrollSpeed * cfg.horizontalScrollSpeed
            self.tapToClick.postSyntheticHorizontalScroll(
                output, scale: scale, acceleration: cfg.scrollAcceleration,
                reverse: cfg.reverseMagicMouseScroll,
                smoothing: cfg.scrollSmoothing, momentumDecay: momentum
            )
        }
        tapToClick.onEdgeOnlyTouchChanged = { [weak self] edgeOnly in
            self?.tap.withBlocker { $0.edgeSuppressActive = edgeOnly }
        }
        tapToClick.onRawTouchFrame = { [weak self] touches, t in
            guard let self else { return }
            GripProfileStore.shared.handleFrame(touches, at: t, baseEdgeMargin: self.settings.edgeRejectionMargin)
        }
        GripProfileStore.shared.onParametersUpdated = { [weak self] in
            self?.applyGripParameters()
        }
        LiveTouchMonitor.shared.onVisualizationChanged = { [weak self] _ in
            guard let self, AXIsProcessTrusted() else { return }
            self.startTapIfWanted()
        }
        // A device just sent its first event: a mouse was connected or woke up. Look again,
        // but not inside the tap callback, which the WindowServer is waiting on.
        tap.onNewDevice = { [weak self] in
            DispatchQueue.main.async {
                self?.mice.refresh()
                self?.battery.poll()
            }
        }
        mice.refresh()
        // A mouse waking up or being connected with no window open.
        pointerSpeed.onMouseAppeared = { [weak self] in
            self?.mice.refresh()
            self?.battery.poll()
        }

        applySettings()

        NotificationCenter.default.addObserver(self, selector: #selector(settingsChanged),
                                               name: Settings.didChange, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(batteryWarned(_:)),
                                               name: BatteryMonitor.didWarn, object: nil)
        // Per-app rules follow the frontmost app.
        NSWorkspace.shared.notificationCenter.addObserver(
            self, selector: #selector(activeAppChanged),
            name: NSWorkspace.didActivateApplicationNotification, object: nil)
        // Recover cleanly from sleep/wake and screen unlock (Bluetooth reconnects and macOS
        // resets HID pointer acceleration and can disable event taps across sleep).
        NSWorkspace.shared.notificationCenter.addObserver(
            self, selector: #selector(systemDidWake),
            name: NSWorkspace.didWakeNotification, object: nil)
        NSWorkspace.shared.notificationCenter.addObserver(
            self, selector: #selector(systemDidWake),
            name: NSWorkspace.sessionDidBecomeActiveNotification, object: nil)
        updateActiveApp()

        battery.onUpdate = { [weak self] _ in
            DispatchQueue.main.async { self?.refreshStatusIcon() }
        }
        battery.otherMouseNames = { [weak self] in
            self?.mice.connected.filter { $0.kind != .magicMouse }.map(\.name) ?? []
        }
        battery.start()
        ConflictMonitor.shared.start(settings: settings, mice: mice)

        updater.onAvailabilityChanged = { [weak self] in self?.refreshMenu() }
        updater.start()

        ensurePermissionThenStart()

        NotificationCenter.default.addObserver(self, selector: #selector(sendFeedback),
                                               name: Feedback.sendRequested, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(exportDiagnostics),
                                               name: Diagnostics.exportRequested, object: nil)
        RuntimeMonitor.shared.provider = { [weak self] in
            self?.collectRuntimeMonitorSnapshot() ?? RuntimeMonitor.DataSnapshot()
        }
        RuntimeMonitor.shared.resetHandler = { [weak self] in
            self?.tap.resetMetrics()
            self?.tapToClick.resetMetrics()
        }
        _ = settings.firstLaunchDate        // starts the invite's one-week clock
        NotificationCenter.default.addObserver(self, selector: #selector(openOnboarding),
                                               name: .calmMouseShowOnboarding, object: nil)

        // First run: the welcome tour walks through permission, presets and a try-out.
        // Later runs with permission revoked: don't sit silently in the menu bar doing
        // nothing — show the window that explains what's missing.
        if !settings.onboardingCompleted {
            openOnboarding()
        } else if !AXIsProcessTrusted() {
            openSettings()
        }

        // `CalmMouse --status` asks for a snapshot from outside the process.
        DistributedNotificationCenter.default().addObserver(
            self, selector: #selector(statusRequested),
            name: StatusReporter.refreshRequest, object: nil)
    }

    /// Re-opening the app from Finder/Spotlight while it's already running shows the settings
    /// window (a menu-bar app with no windows otherwise looks like nothing happened).
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        openSettings()
        return true
    }

    func applicationWillTerminate(_ notification: Notification) {
        saveBlockedScrolls()
        GripProfileStore.shared.saveNow()
        // Hand every mouse back at its normal speed; the next launch sets it again.
        applyPointerSpeeds(enabled: false)
        tap.stop()
        tapToClick.stop()
        battery.stop()
    }

    // MARK: Permission + tap lifecycle

    private func ensurePermissionThenStart() {
        if AXIsProcessTrusted() {
            startTapIfWanted()
            return
        }
        // Ask for the system's grant dialog only on the first ungranted launch ever.
        // Each `prompt: true` call queues a fresh dialog that survives until dismissed,
        // so prompting every launch piles them up. After the one ask, our own windows
        // (onboarding, Settings → Permission) carry the "Open System Settings…" path.
        if !settings.accessibilityPromptShown {
            settings.accessibilityPromptShown = true
            let opts = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
            _ = AXIsProcessTrustedWithOptions(opts)
        }
        refreshStatusIcon()
        // Poll until the user flips the switch in System Settings; no relaunch needed.
        permissionTimer?.invalidate()
        permissionTimer = Timer.scheduledTimer(withTimeInterval: 1.5, repeats: true) { [weak self] timer in
            guard let self else { return }
            if AXIsProcessTrusted() {
                timer.invalidate()
                self.permissionTimer = nil
                self.startTapIfWanted()
            }
        }
    }

    private func startTapIfWanted() {
        if settings.enabled {
            tap.start()
        } else {
            tap.stop()
            tap.withBlocker { b in
                b.forceReleaseAllButtons(at: MachTime.now())
                b.edgeSuppressActive = false
                b.externalSuppressActive = false
            }
        }
        // Posting the synthetic clicks needs the same Accessibility grant as the event tap,
        // so tap-to-click rides the same lifecycle.
        if TapController.shouldRun(enabled: settings.enabled, tapToClick: settings.tapToClick,
                                   threeFingerMiddleClick: settings.threeFingerMiddleClick,
                                   browserGestures: settings.gestureConfig.hasAnyAction || settings.circleAppSwitcher,
                                   preClickScrollLock: settings.preClickScrollLock || settings.preClickPointerFreeze || (settings.momentumEnabled && settings.stopMomentumOnTouch),
                                   restingFingerHorizontalScroll: !settings.blockHorizontalScroll,
                                   edgeRejection: settings.edgeRejectionMargin > 0.001,
                                   gripLearning: settings.gripLearningEnabled,
                                   liveVisualization: LiveTouchMonitor.shared.isVisualizing,
                                   mouseType: settings.mouseType) {
            tapToClick.start()
        } else {
            tapToClick.stop()
        }
        refreshStatusIcon()
        writeStatusFile()
    }

    /// Every mouse's chosen speed, or its normal speed while mosE is paused or quitting.
    private func applyPointerSpeeds(enabled: Bool) {
        let effective = { (chosen: Double?) in PointerSpeedController.effectiveSpeed(chosen: chosen, enabled: enabled) }
        pointerSpeed.mouseType = settings.mouseType
        pointerSpeed.devices = settings.index
        pointerSpeed.enabled = enabled
        pointerSpeed.magicMouseSpeed = effective(settings.chosenMagicMouseTrackingSpeed)
        pointerSpeed.disableMagicMouseAcceleration = settings.disableMagicMouseAcceleration
        pointerSpeed.magicMouseAcceleration = settings.chosenMagicMouseAcceleration
        pointerSpeed.apply()
    }

    /// Lightweight hot-path refresh for learned grip parameters only — avoids touching IOKit
    /// pointer speeds, battery monitors, or device tables during active scrolling.
    private func applyGripParameters() {
        let grip = GripProfileStore.shared
        grip.learner.learningEnabled = settings.gripLearningEnabled
        var rules = settings.ruleSet
        var tc = settings.tapConfig
        if settings.gripAdaptiveEnabled {
            let p = grip.profile
            rules.base.scrollTiltRadians = p.effectiveScrollTiltRadians
            tc.rightSideStart = p.effectiveRightClickSplitX
            tapToClick.edgeRejection.leftMargin = p.effectiveLeftEdgeMargin(base: settings.edgeRejectionMargin)
            tapToClick.edgeRejection.rightMargin = p.effectiveRightEdgeMargin(base: settings.edgeRejectionMargin)
            let pre = p.effectivePreClickThreshold
            tapToClick.preClick.minPressSize = pre.minSize
            tapToClick.preClick.sizeJumpThreshold = pre.sizeJump
        } else {
            tapToClick.edgeRejection.margin = settings.edgeRejectionMargin
            tapToClick.preClick.minPressSize = 0.85
            tapToClick.preClick.sizeJumpThreshold = 0.22
        }
        tap.withBlocker { $0.rules = rules }
        tapRecognizer.config = tc
        grip.refreshPublished(baseEdgeMargin: settings.edgeRejectionMargin)
    }

    private func applySettings() {
        applyGripParameters()
        tapToClick.gestures.config = settings.gestureConfig
        tapToClick.circleGesture.enabled = settings.circleAppSwitcher
        tapToClick.preClick.enabled = settings.preClickScrollLock || settings.preClickPointerFreeze
        tap.withStateLock {
            tap.jitterFilter.enabled = settings.clickAntiJitter
            tap.preClickFreeze.enabled = settings.preClickPointerFreeze
            tap.proMotion120HzResampling = settings.proMotion120HzResampling
            tap.stopMomentumOnTouch = settings.stopMomentumOnTouch
            tap.treatUnknownContinuousAsMagicMouse = settings.treatUnknownContinuousAsMagicMouse
            tap.mouseType = settings.mouseType
            tap.devices = settings.index
        }
        tap.updateMovedTapEnabled()
        tap.updateActiveTouchCount(tapToClick.activeTouchCount, threeFingerMiddleEnabled: settings.threeFingerMiddleClick)
        applyPointerSpeeds(enabled: settings.enabled)
        battery.enabled = settings.batteryWarningEnabled
        battery.threshold = settings.batteryWarningThreshold
    }

    @objc private func settingsChanged() {
        applySettings()
        ConflictMonitor.shared.refresh()
        if AXIsProcessTrusted() { startTapIfWanted() } else { refreshStatusIcon() }
    }

    @objc private func activeAppChanged() { updateActiveApp() }

    @objc private func systemDidWake() {
        Diagnostics.record(.system, "system wake / unlock recovery")
        tap.withBlocker { b in
            b.forceReleaseAllButtons(at: MachTime.now())
            b.edgeSuppressActive = false
            b.externalSuppressActive = false
        }
        guard settings.enabled, AXIsProcessTrusted() else { return }
        tap.ensureEnabled()
        tapToClick.reattachAfterWake()
        // Re-apply HID pointer speed / linear acceleration and re-scan Bluetooth Magic Mouse
        // after a short settle delay once Bluetooth finishes reconnecting.
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak self] in
            guard let self, self.settings.enabled else { return }
            self.mice.refresh()
            self.applyPointerSpeeds(enabled: true)
            self.tapToClick.reattachAfterWake()
            self.battery.poll()
        }
    }

    private func updateActiveApp() {
        let app = NSWorkspace.shared.frontmostApplication
        RadialAppSwitcher.shared.noteActivated(app)
        let bid = app?.bundleIdentifier
        let changed = tap.withBlocker { b -> Bool in
            let diff = bid != b.activeBundleID
            b.setActiveApp(bundleID: bid)
            return diff
        }
        if changed {
            Diagnostics.record(.system, "active app -> \(bid ?? "unknown")")
        }
        updateMultiFingerScrollSuppression(swiping: tapToClick.gestures.isTwoFingerVerticalSwiping)
        refreshStatusIcon()
    }

    /// Suppresses Magic Mouse page scrolling while either two-finger vertical browser swiping
    /// or single-finger circle app-switching is active.
    private func updateMultiFingerScrollSuppression(swiping: Bool) {
        let gc = settings.gestureConfig
        let wantsVerticalSwipe = gc.enabled && (gc.twoFingerSwipeUp != .none || gc.twoFingerSwipeDown != .none)
        let circleActive = settings.enabled && settings.circleAppSwitcher && tapToClick.circleGesture.isSuppressingScroll
        tap.withBlocker { b in
            let appMatches = !gc.browsersOnly || BrowserApps.isBrowser(b.activeBundleID)
            let twoFingerActive = settings.enabled && wantsVerticalSwipe && appMatches && swiping
            b.externalSuppressActive = twoFingerActive || circleActive
        }
    }

    @objc private func statusRequested() { writeStatusFile() }

    @objc private func batteryWarned(_ note: Notification) {
        lowBatteryFlag = true
        refreshStatusIcon()
    }

    // MARK: Status item

    private func buildStatusItem() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        statusItem.button?.image = Self.icon(named: "magicmouse.fill")

        let menu = NSMenu()
        menu.delegate = self

        statusLine.isEnabled = false
        menu.addItem(statusLine)
        menu.addItem(permissionItem)
        updateItem.isHidden = true
        menu.addItem(updateItem)
        starInviteItem.isHidden = true
        menu.addItem(starInviteItem)

        // Only what gets switched often lives here: everything set once is in Settings.
        menu.addItem(enabledItem)
        menu.addItem(perAppItem)
        menu.addItem(.separator())

        let settingsItem = NSMenuItem(title: L("Settings…"), action: #selector(openSettings), keyEquivalent: ",")
        menu.addItem(settingsItem)
        menu.addItem(NSMenuItem(title: L("Send Feedback…"), action: #selector(sendFeedback), keyEquivalent: ""))
        menu.addItem(NSMenuItem(title: L("Quit mosE"), action: #selector(quit), keyEquivalent: "q"))

        for item in menu.items where item.action != nil { item.target = self }
        statusItem.menu = menu
    }

    private static func icon(named name: String) -> NSImage? {
        let image = NSImage(systemSymbolName: name, accessibilityDescription: "mosE")
        image?.isTemplate = true
        return image
    }

    /// Liquid Mouse: uses the native `magicmouse` SF Symbol silhouette filled from the bottom
    /// proportionally to the battery level, keeping 1× icon width and native template tinting.
    private static func liquidMouseIcon(percent: Int) -> NSImage? {
        guard let outline = NSImage(systemSymbolName: "magicmouse", accessibilityDescription: "mosE"),
              let fill = NSImage(systemSymbolName: "magicmouse.fill", accessibilityDescription: "mosE") else {
            return icon(named: "magicmouse.fill")
        }
        let size = outline.size
        guard size.width > 0, size.height > 0 else { return icon(named: "magicmouse.fill") }
        let clamped = max(0, min(100, percent))
        let image = NSImage(size: size, flipped: false) { rect in
            // Clip the filled symbol from the bottom edge proportionally to battery percentage.
            // Inset vertically by ~8% to match the symbol's inner body bounds.
            let bottomInset = rect.height * 0.08
            let bodyHeight = rect.height * 0.84
            let fillHeight = clamped > 0 ? max(bodyHeight * CGFloat(clamped) / 100.0, 1.5) : 0
            if fillHeight > 0 {
                NSGraphicsContext.saveGraphicsState()
                NSRect(x: 0, y: bottomInset, width: rect.width, height: fillHeight).clip()
                fill.draw(in: rect, from: .zero, operation: .sourceOver, fraction: 0.9)
                NSGraphicsContext.restoreGraphicsState()
            }
            outline.draw(in: rect, from: .zero, operation: .sourceOver, fraction: 1.0)
            return true
        }
        image.isTemplate = true
        return image
    }

    private func refreshStatusIcon() {
        guard let button = statusItem.button else { return }
        let trusted = AXIsProcessTrusted()
        let batteryPercent = battery.latest?.percent
        let isLow = lowBatteryFlag || (settings.batteryWarningEnabled && (batteryPercent.map { $0 <= settings.batteryWarningThreshold } ?? false))
        let normalIcon: NSImage? = (settings.showBatteryInMenuBar && batteryPercent != nil)
            ? Self.liquidMouseIcon(percent: batteryPercent!)
            : Self.icon(named: "magicmouse.fill")
        let batterySuffix = batteryPercent.map { " · \($0)%" } ?? ""

        // Always a Magic Mouse silhouette — in a crowded menu bar you need to know *which* app is
        // asking for something. State is carried by fill, tint and dimming instead of a new glyph.
        if !trusted {
            button.image = Self.icon(named: "magicmouse.fill")
            button.contentTintColor = .systemOrange
            button.toolTip = L("CalmMouse needs Accessibility permission")
        } else if !settings.enabled {
            button.image = (settings.showBatteryInMenuBar && batteryPercent != nil)
                ? Self.liquidMouseIcon(percent: batteryPercent!)
                : Self.icon(named: "magicmouse")
            button.contentTintColor = nil
            button.toolTip = L("CalmMouse is paused") + batterySuffix
        } else if !tap.isRunning {
            button.image = Self.icon(named: "magicmouse.fill")
            button.contentTintColor = .systemOrange
            button.toolTip = L("CalmMouse couldn't start its event tap")
        } else if isLow {
            button.image = normalIcon
            button.contentTintColor = .systemOrange
            button.toolTip = L("CalmMouse — active · Mouse battery low") + batterySuffix
        } else {
            button.image = normalIcon
            button.contentTintColor = nil
            button.toolTip = L("CalmMouse — active") + batterySuffix
        }
        // Only a deliberate pause dims the icon. Something that needs the user's attention must
        // stay at full strength — a faint warning in a crowded menu bar is no warning at all.
        button.appearsDisabled = trusted && !settings.enabled
        button.title = ""
        button.imagePosition = .imageOnly
    }

    private func refreshMenu() {
        let trusted = AXIsProcessTrusted()
        // The quick switches are all Magic Mouse ones; with only a wheel mouse around they
        // would do nothing, so they step aside.
        let hasMagicMouse = mice.devices(for: settings).contains { $0.kind == .magicMouse }
        // Words only when something is wrong. The switches below already say the rest.
        let tapFailed = trusted && settings.enabled && !tap.isRunning
        statusLine.title = L("⚠︎ Event tap failed to start")
        statusLine.isHidden = !tapFailed
        permissionItem.isHidden = trusted

        if let release = updater.availableRelease {
            updateItem.title = L("Update available — CalmMouse %@…", release.version)
            updateItem.isHidden = false
        } else {
            updateItem.isHidden = true
        }

        refreshBatteryLines()
        refreshStarInvite()

        enabledItem.state = settings.enabled ? .on : .off
        // App rules are about Magic Mouse scrolling.
        perAppItem.isHidden = !hasMagicMouse

        if let app = NSWorkspace.shared.frontmostApplication,
           let bundleID = app.bundleIdentifier, bundleID != Bundle.main.bundleIdentifier {
            let name = app.localizedName ?? bundleID
            perAppItem.title = L("Ignore scrolling in %@", name)
            perAppItem.isEnabled = true
            perAppItem.state = (settings.rule(for: bundleID)?.disableScrollEntirely == true) ? .on : .off
            perAppItem.representedObject = [bundleID, name]
        } else {
            perAppItem.title = L("Ignore scrolling in this app")
            perAppItem.isEnabled = false
            perAppItem.state = .off
            perAppItem.representedObject = nil
        }

        refreshStatusIcon()
    }

    /// Adds this launch's newly blocked scrolls to the running total.
    private func saveBlockedScrolls() {
        let session = tap.swallowedCount
        guard session > blockedScrollsSaved else { return }
        settings.blockedScrollsTotal += session - blockedScrollsSaved
        blockedScrollsSaved = session
    }

    /// The one-time "Star on GitHub?" line (see `SupportInvite`).
    private func refreshStarInvite() {
        saveBlockedScrolls()
        let now = Date()
        let total = settings.blockedScrollsTotal
        let visible = SupportInvite.isVisible(
            blockedTotal: total, firstLaunch: settings.firstLaunchDate,
            firstShown: settings.starInviteFirstShown, done: settings.starInviteDone, now: now)
        if visible, settings.starInviteFirstShown == nil { settings.starInviteFirstShown = now }
        let count = NumberFormatter.localizedString(from: NSNumber(value: total), number: .decimal)
        starInviteItem.title = L("⭐ %@ accidental scrolls stopped. Star on GitHub?", count)
        starInviteItem.isHidden = !visible
    }

    @objc private func acceptStarInvite() {
        settings.starInviteDone = true
        NSWorkspace.shared.open(Feedback.repository)
    }

    /// "Malik's Magic Mouse 96%" at the top of the menu, for each mouse that reports one.
    private func refreshBatteryLines() {
        guard let menu = statusItem.menu else { return }
        batteryLines.forEach(menu.removeItem)
        batteryLines = mice.connected.compactMap { mouse in
            guard mouse.kind == .magicMouse,
                  let percent = BatteryMonitor.percent(of: mouse.name, in: battery.readings) else { return nil }
            let line = NSMenuItem(title: "\(mouse.name) \(percent)%", action: nil, keyEquivalent: "")
            line.isEnabled = false
            return line
        }
        for (index, line) in batteryLines.enumerated() { menu.insertItem(line, at: index) }
    }

    private func writeStatusFile() {
        mice.refresh()
        let app = NSWorkspace.shared.frontmostApplication
        let bundleID = app?.bundleIdentifier
        StatusReporter.write(.init(
            updatedAt: Date(),
            version: (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String) ?? "dev",
            accessibilityTrusted: AXIsProcessTrusted(),
            enabled: settings.enabled,
            tapRunning: tap.isRunning,
            lastSeenDevice: tap.lastSeenDevice,
            lastSeenDeviceID: tap.lastSeenDeviceID,
            lastSeenDeviceKind: tap.lastSeenDeviceKind?.rawValue,
            mouseType: settings.mouseType.rawValue,
            connectedMice: mice.connected.map(\.summary),
            otherDevicesSeen: tap.otherDevicesSeen,
            unidentifiedScrolls: tap.unidentifiedScrolls,
            trackingSpeedWrites: pointerSpeed.lastWrites,
            eventsSwallowed: tap.swallowedCount,
            activeApp: bundleID,
            activeRule: bundleID.flatMap { settings.rule(for: $0) }?.name,
            batteryPercent: battery.latest?.percent,
            blockScrollWhileClicked: blocker.config.blockScrollWhileClicked,
            releaseGraceMs: Int(blocker.config.releaseGrace * 1000),
            deadZone: blocker.config.deadZone,
            momentumEnabled: blocker.config.momentumEnabled,
            tapToClick: settings.tapToClick,
            tapToClickListening: tapToClick.isListening,
            tapsPosted: tapToClick.tapsPosted,
            tapRightClick: settings.tapRightClick,
            rightTapsPosted: tapToClick.rightTapsPosted,
            threeFingerMiddleClick: settings.threeFingerMiddleClick,
            middleTapsPosted: tapToClick.middleTapsPosted,
            activeTouchCount: tapToClick.activeTouchCount,
            tapAndDrag: settings.tapAndDrag,
            dragsPosted: tapToClick.dragsPosted,
            tapFramesReceived: tapToClick.framesReceived,
            tapTouchesSeen: tapToClick.touchesSeen,
            tapLastRejection: tapRecognizer.lastRejection?.rawValue,
            tapLastRejectionAt: tapRecognizer.lastRejection == nil ? nil :
                String(format: "x=%.2f y=%.2f", tapRecognizer.lastRejectionX, tapRecognizer.lastRejectionY),
            tapRejections: tapRecognizer.rejectionCounts,
            settingsWindowOpen: settingsWindow?.window?.isVisible ?? false,
            scrollBlocker: blocker.debugSnapshot(at: MachTime.now()),
            dragConversionActive: tap.syntheticDragClickState != nil,
            otherMouseApps: ConflictMonitor.shared.conflicts.map(\.name),
            liveHID: pointerSpeed.readLiveHIDState(),
            featureMetrics: collectFeatureMetrics()
        ))
    }

    private func collectFeatureMetrics() -> FeatureMetrics {
        let tapCounts = tap.withStateLock {
            (
                tap.resampledActiveFrames,
                tap.resampledMomentumFrames,
                tap.stopOnTouchBrakes,
                tap.clickJitterSwallowed,
                tap.preClickPointerFreezes,
                tap.threeFingerMiddleConverted,
                tap.swallowedCount
            )
        }
        return FeatureMetrics(
            resampledActiveFrames: tapCounts.0,
            resampledMomentumFrames: tapCounts.1,
            stopOnTouchBrakes: tapCounts.2,
            restingHorizFrames: tapToClick.restingHorizFrames,
            clickJitterSwallowed: tapCounts.3,
            preClickScrollLocks: tapToClick.preClickScrollLocks,
            preClickPointerFreezes: tapCounts.4,
            edgeOnlySuppressedFrames: tapToClick.edgeOnlySuppressedFrames,
            threeFingerMiddleConverted: tapCounts.5,
            threeFingerMiddleTaps: tapToClick.middleTapsPosted,
            browserGesturesFired: tapToClick.browserGesturesFired,
            totalEventsSwallowed: tapCounts.6
        )
    }

    private func collectRuntimeMonitorSnapshot() -> RuntimeMonitor.DataSnapshot {
        RuntimeMonitor.DataSnapshot(
            tapRunning: tap.isRunning,
            multitouchListening: tapToClick.isListening,
            hid: pointerSpeed.readLiveHIDState(),
            metrics: collectFeatureMetrics(),
            updatedAt: Date()
        )
    }

    // MARK: Actions

    @objc private func toggleEnabled() { settings.enabled.toggle() }

    @objc private func togglePerApp(_ sender: NSMenuItem) {
        guard let pair = sender.representedObject as? [String], pair.count == 2 else { return }
        let (bundleID, name) = (pair[0], pair[1])
        let currentlyDisabled = settings.rule(for: bundleID)?.disableScrollEntirely == true
        settings.setScrollDisabled(!currentlyDisabled, forBundleID: bundleID, name: name)
    }

    /// Menu-bar entry for a pending update: open Settings on General, where the Updates
    /// section shows the notes and the Update Now button.
    @objc private func openUpdate() {
        showSettings(on: .general)
    }

    @objc private func openSettings() {
        showSettings(on: nil)
    }

    private func showSettings(on pane: SettingsPane?) {
        // Before the window exists, so it opens with the right pages.
        mice.refresh()
        if settingsWindow == nil {
            settingsWindow = SettingsWindowController(settings: settings, updater: updater)
        }
        if let pane { settingsWindow?.select(pane) }
        NSApp.activate(ignoringOtherApps: true)
        settingsWindow?.showWindow(nil)
        settingsWindow?.window?.makeKeyAndOrderFront(nil)
        lowBatteryFlag = false
        refreshStatusIcon()
    }

    @objc private func openOnboarding() {
        // A fresh controller per showing, so a re-run starts at the first step
        // instead of wherever the last tour was closed.
        if onboardingWindow?.window?.isVisible != true {
            onboardingWindow = OnboardingWindowController(
                settings: settings,
                blockedCount: { [weak self] in self?.tap.swallowedCount ?? 0 })
        }
        NSApp.activate(ignoringOtherApps: true)
        onboardingWindow?.showWindow(nil)
        onboardingWindow?.window?.makeKeyAndOrderFront(nil)
    }

    @objc private func openAccessibility() {
        let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!
        NSWorkspace.shared.open(url)
    }

    @objc private func exportDiagnostics() {
        mice.refresh()
        let info = Bundle.main.infoDictionary
        let ver = (info?["CFBundleShortVersionString"] as? String) ?? "dev"
        let build = (info?["CFBundleVersion"] as? String) ?? "dev"
        let grip = GripProfileStore.shared
        let conflicts = ConflictMonitor.shared.conflicts.map(\.name)
        let connectedMice = mice.connected.map(\.summary)
        let hid = pointerSpeed.readLiveHIDState()
        let fm = collectFeatureMetrics()
        let metadata: [(String, String)] = [
            ("App", "mosE \(ver) (\(build))"),
            ("macOS", Feedback.macOSVersion),
            ("Mac", Feedback.macModel),
            ("Accessibility", AXIsProcessTrusted() ? "granted" : "missing"),
            ("Enabled", "\(settings.enabled)"),
            ("Connected mice", connectedMice.isEmpty ? "none" : connectedMice.joined(separator: ", ")),
            ("Battery", battery.latest.map { "\($0.percent)%" } ?? "unknown"),
            ("Active app", blocker.activeBundleID ?? "none"),
            ("Conflicting mouse apps", conflicts.isEmpty ? "none" : conflicts.joined(separator: ", ")),
            ("Live HID read-back", "DPI=\(hid.magicMouseDPI.map(String.init) ?? "n/a") linear=\(hid.linearScaling.map(String.init) ?? "n/a") mouseAccel=\(hid.mouseAcceleration.map { String(format: "%.3f", $0) } ?? "n/a") trackpadAccel=\(hid.trackpadAcceleration.map { String(format: "%.3f", $0) } ?? "n/a") status=\(hid.verificationNote)"),
            ("ScrollBlocker", blocker.debugSnapshot(at: MachTime.now())),
            ("Scroll settings", "speed=\(settings.scrollSpeed)x horiz=\(settings.horizontalScrollSpeed)x accel=\(settings.scrollAcceleration) smooth=\(Int((settings.scrollSmoothing * 100).rounded()))% deadZone=\(Int(settings.deadZone))pt axisLock=\(settings.axisLock) momentum=\(settings.momentumEnabled)(\(Int((settings.momentumDecay * 100).rounded()))%) stopOnTouch=\(settings.stopMomentumOnTouch) resample120Hz=\(settings.proMotion120HzResampling)"),
            ("Protection settings", "blockWhileClick=\(settings.blockScrollWhileClicked) preClickScroll=\(settings.preClickScrollLock) preClickPointer=\(settings.preClickPointerFreeze) antiJitter=\(settings.clickAntiJitter) edgeMargin=\(Int((settings.edgeRejectionMargin * 100).rounded()))%"),
            ("Gesture settings", "tapToClick=\(settings.tapToClick) 3FingerMid=\(settings.threeFingerMiddleClick) browserGestures=\(settings.browserGesturesEnabled)"),
            ("Grip profile", "adaptive=\(settings.gripAdaptiveEnabled) learning=\(settings.gripLearningEnabled) samples=\(grip.totalSamples) (\(grip.confidencePercent)%) tilt=\(String(format: "%+.1f°", grip.scrollTiltDegrees)) edges=L\(grip.leftEdgePercent)%/R\(grip.rightEdgePercent)% split=\(grip.rightSplitPercent)%"),
            ("Feature counters", "120HzActive=\(fm.resampledActiveFrames) 120HzMomentum=\(fm.resampledMomentumFrames) stopOnTouch=\(fm.stopOnTouchBrakes) restingHoriz=\(fm.restingHorizFrames) clickJitter=\(fm.clickJitterSwallowed) preClickScroll=\(fm.preClickScrollLocks) preClickPointer=\(fm.preClickPointerFreezes) edgeRejected=\(fm.edgeOnlySuppressedFrames) 3FingerMidConv=\(fm.threeFingerMiddleConverted) 3FingerMidTap=\(fm.threeFingerMiddleTaps) browserGestures=\(fm.browserGesturesFired) swallowed=\(fm.totalEventsSwallowed)"),
        ]
        let report = Diagnostics.shared.formattedReport(metadata: metadata)

        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        let filename = "mosE-diagnostics-\(formatter.string(from: Date())).txt"

        NSApp.activate(ignoringOtherApps: true)
        let panel = NSSavePanel()
        panel.title = L("Export Diagnostics")
        panel.nameFieldStringValue = filename
        panel.canCreateDirectories = true
        if panel.runModal() == .OK, let url = panel.url {
            do {
                try report.write(to: url, atomically: true, encoding: .utf8)
                NSWorkspace.shared.activateFileViewerSelecting([url])
                Diagnostics.record(.system, "exported diagnostics report")
            } catch {
                NSSound.beep()
            }
        }
    }

    /// A new GitHub issue on the bug form, with this Mac's details filled in (see `Feedback`).
    @objc private func sendFeedback() {
        mice.refresh()
        let info = Bundle.main.infoDictionary
        let details = Feedback.Details(
            version: (info?["CFBundleShortVersionString"] as? String) ?? "dev",
            build: (info?["CFBundleVersion"] as? String) ?? "dev",
            macOS: Feedback.macOSVersion,
            model: Feedback.macModel,
            accessibilityTrusted: AXIsProcessTrusted(),
            enabled: settings.enabled,
            tapRunning: tap.isRunning,
            mouseType: settings.mouseType,
            tapToClick: settings.tapToClick,
            mice: mice.connected)
        NSWorkspace.shared.open(Feedback.issueURL(details))
    }

    @objc private func quit() { NSApp.terminate(nil) }
}

extension AppDelegate: NSMenuDelegate {
    func menuWillOpen(_ menu: NSMenu) {
        battery.poll()
        mice.refresh()
        refreshMenu()
    }
}
