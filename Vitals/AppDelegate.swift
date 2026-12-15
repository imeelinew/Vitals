import AppKit
import Darwin

final class AppDelegate: NSObject, NSApplicationDelegate {
    private static let instanceLockPath = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Caches/com.eli.Vitals/instance.lock")

    private var instanceLockFD: Int32 = -1
    private var statusItem: NSStatusItem!
    private var menuBarPressureMonitor: MenuBarPressureMonitor?
    private let windowManagement = WindowManagementService()
    private let updateService = UpdateService()
    private let memoryPressureItem = NSMenuItem()
    private let appListItem = NSMenuItem()
    private var launchAtLoginItem: NSMenuItem?
    private var checkForUpdatesItem: NSMenuItem?

    func applicationDidFinishLaunching(_ notification: Notification) {
        guard acquireInstanceLock() else {
            NSApp.terminate(nil)
            return
        }

        ensureInitialLaunchAtLogin()
        migrateLaunchAtLoginIfNeeded()

        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let button = statusItem.button {
            button.imagePosition = .imageOnly
            button.imageScaling = .scaleNone
            button.setAccessibilityLabel("Vitals")
            button.toolTip = "Vitals"
        }

        let monitor = MenuBarPressureMonitor { [weak self] reading in
            self?.updateStatusItemIcon(for: reading)
        }
        menuBarPressureMonitor = monitor
        monitor.start()

        windowManagement.start()
        buildMenu()
    }

    func applicationWillTerminate(_ notification: Notification) {
        menuBarPressureMonitor?.stop()
        menuBarPressureMonitor = nil
        windowManagement.stop()
        guard instanceLockFD >= 0 else { return }
        flock(instanceLockFD, LOCK_UN)
        close(instanceLockFD)
        instanceLockFD = -1
    }

    private func acquireInstanceLock() -> Bool {
        let lockDirectory = Self.instanceLockPath.deletingLastPathComponent()
        do {
            try FileManager.default.createDirectory(at: lockDirectory, withIntermediateDirectories: true)
        } catch {
            print("[launch] unable to create instance-lock directory: \(error)")
            return true
        }

        let fd = open(Self.instanceLockPath.path, O_CREAT | O_RDWR | O_CLOEXEC, S_IRUSR | S_IWUSR)
        guard fd >= 0 else {
            print("[launch] unable to open instance lock: \(String(cString: strerror(errno)))")
            return true
        }

        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
            close(fd)
            return false
        }

        instanceLockFD = fd
        return true
    }

    private func ensureInitialLaunchAtLogin() {
        let key = "didInitialLaunchAtLoginSetup"
        let defaults = UserDefaults.standard
        guard !defaults.bool(forKey: key) else { return }
        try? LaunchAtLogin.enable()
        defaults.set(true, forKey: key)
    }

    private func migrateLaunchAtLoginIfNeeded() {
        do {
            try LaunchAtLogin.migrateIfNeeded()
        } catch {
            print("[launch] unable to migrate launch-at-login state: \(error)")
        }
    }

    private func buildMenu() {
        let menu = NSMenu()
        menu.delegate = self

        menu.addItem(memoryPressureItem)
        menu.addItem(.separator())
        menu.addItem(appListItem)
        menu.addItem(.separator())

        let moreItem = NSMenuItem(title: "更多", action: nil, keyEquivalent: "")
        let moreMenu = NSMenu()

        let launchItem = NSMenuItem(title: "开机自启", action: #selector(toggleLaunchAtLogin), keyEquivalent: "")
        launchItem.target = self
        launchItem.state = LaunchAtLogin.isEnabled ? .on : .off
        moreMenu.addItem(launchItem)
        self.launchAtLoginItem = launchItem

        let checkItem = NSMenuItem(title: "检查更新…", action: #selector(checkForUpdates), keyEquivalent: "")
        checkItem.target = self
        moreMenu.addItem(checkItem)
        self.checkForUpdatesItem = checkItem

        moreItem.submenu = moreMenu
        menu.addItem(moreItem)

        let quitItem = NSMenuItem(title: "退出 Vitals", action: #selector(quit), keyEquivalent: "q")
        quitItem.target = self
        menu.addItem(quitItem)

        statusItem.menu = menu
    }

    @objc private func toggleLaunchAtLogin() {
        do {
            if LaunchAtLogin.isEnabled {
                try LaunchAtLogin.disable()
            } else {
                try LaunchAtLogin.enable()
            }
        } catch {
            print("[launch] error: \(error)")
        }
        launchAtLoginItem?.state = LaunchAtLogin.isEnabled ? .on : .off
    }

    @objc private func checkForUpdates() {
        updateService.checkForUpdates()
    }

    @objc private func quit() {
        NSApp.terminate(nil)
    }

    private func updateStatusItemIcon(for reading: MemoryPressureReading) {
        guard let button = statusItem.button else { return }
        button.image = MenuBarIcon.ringImage(
            progress: CGFloat(reading.percent) / 100,
            level: reading.level
        )
        button.setAccessibilityValue("\(reading.percent)%")
    }
}

extension AppDelegate: NSMenuDelegate {
    func menuNeedsUpdate(_ menu: NSMenu) {
        if let memoryPressure = memoryPressureItem.view as? MemoryPressureView {
            memoryPressure.refresh()
        } else {
            let memoryPressure = MemoryPressureView()
            memoryPressure.onSnapshotUpdate = { [weak self] snapshot in
                self?.menuBarPressureMonitor?.sync(
                    percent: snapshot.pressurePercent,
                    level: snapshot.level
                )
            }
            memoryPressureItem.view = memoryPressure
            menuBarPressureMonitor?.sync(
                percent: memoryPressure.currentSnapshot.pressurePercent,
                level: memoryPressure.currentSnapshot.level
            )
        }

        let appList = appListItem.view as? AppListView ?? AppListView()
        appListItem.view = appList
        appList.refresh()

        launchAtLoginItem?.state = LaunchAtLogin.isEnabled ? .on : .off
        checkForUpdatesItem?.isEnabled = updateService.canCheckForUpdates
    }

    func menuDidClose(_ menu: NSMenu) {
        memoryPressureItem.view = nil
        appListItem.view = nil

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
            malloc_zone_pressure_relief(nil, 0)
        }
    }
}

private final class MenuBarPressureMonitor: NSObject {
    private static let pollIntervalSeconds = 5
    private static let pollLeewaySeconds = 1
    private static let percentQuantizationStep = 2

    private let onRenderChange: (MemoryPressureReading) -> Void
    private var timer: DispatchSourceTimer?
    private var pressureSource: DispatchSourceMemoryPressure?
    private var lastRendered: MemoryPressureReading?
    private var isPaused = false

    init(onRenderChange: @escaping (MemoryPressureReading) -> Void) {
        self.onRenderChange = onRenderChange
        super.init()
    }

    deinit {
        stop()
    }

    func start() {
        guard pressureSource == nil else { return }

        refresh()
        startTimer()
        startPressureSource()

        let center = NSWorkspace.shared.notificationCenter
        center.addObserver(
            self,
            selector: #selector(handlePause),
            name: NSWorkspace.screensDidSleepNotification,
            object: nil
        )
        center.addObserver(
            self,
            selector: #selector(handleResume),
            name: NSWorkspace.screensDidWakeNotification,
            object: nil
        )
        center.addObserver(
            self,
            selector: #selector(handlePause),
            name: NSWorkspace.sessionDidResignActiveNotification,
            object: nil
        )
        center.addObserver(
            self,
            selector: #selector(handleResume),
            name: NSWorkspace.sessionDidBecomeActiveNotification,
            object: nil
        )
    }

    func stop() {
        NSWorkspace.shared.notificationCenter.removeObserver(self)
        stopTimer()
        pressureSource?.cancel()
        pressureSource = nil
    }

    func sync(percent: Int, level: MemoryPressureLevel) {
        apply(MemoryPressureReading(percent: percent, level: level))
    }

    private func refresh() {
        apply(MemoryPressureSampler.readCompactPressure())
    }

    private func apply(_ reading: MemoryPressureReading) {
        let clamped = min(max(reading.percent, 0), 100)
        let step = Self.percentQuantizationStep
        let quantized = min(100, ((clamped + step / 2) / step) * step)
        let candidate = MemoryPressureReading(percent: quantized, level: reading.level)
        guard candidate != lastRendered else { return }
        lastRendered = candidate
        onRenderChange(candidate)
    }

    private func startTimer() {
        guard timer == nil, !isPaused else { return }
        let source = DispatchSource.makeTimerSource(queue: .main)
        source.schedule(
            deadline: .now() + .seconds(Self.pollIntervalSeconds),
            repeating: .seconds(Self.pollIntervalSeconds),
            leeway: .seconds(Self.pollLeewaySeconds)
        )
        source.setEventHandler { [weak self] in
            self?.refresh()
        }
        source.resume()
        timer = source
    }

    private func stopTimer() {
        timer?.cancel()
        timer = nil
    }

    private func startPressureSource() {
        let source = DispatchSource.makeMemoryPressureSource(
            eventMask: [.normal, .warning, .critical],
            queue: .main
        )
        source.setEventHandler { [weak self] in
            guard let self, !self.isPaused else { return }
            self.refresh()
        }
        source.resume()
        pressureSource = source
    }

    @objc private func handlePause() {
        isPaused = true
        stopTimer()
    }

    @objc private func handleResume() {
        isPaused = false
        refresh()
        startTimer()
    }
}

private enum MenuBarIcon {
    // 18pt canvas with 15.5pt ring matches the previous 15pt semibold gauge symbol's height and visual center.
    private static let canvasSize: CGFloat = 18
    private static let ringDiameter: CGFloat = 15.5
    private static let progressStrokeWidth: CGFloat = 2.5
    private static let trackStrokeWidth: CGFloat = 1.5

    static func ringImage(progress: CGFloat, level: MemoryPressureLevel) -> NSImage {
        let clamped = min(max(progress, 0), 1)
        let isTemplate = (level == .normal)

        let image = NSImage(
            size: NSSize(width: canvasSize, height: canvasSize),
            flipped: true
        ) { bounds in
            guard let ctx = NSGraphicsContext.current?.cgContext else { return false }

            let center = CGPoint(x: bounds.midX, y: bounds.midY)
            let radius = (ringDiameter - progressStrokeWidth) / 2

            let trackColor: CGColor
            let progressColor: CGColor
            if isTemplate {
                // Template mode lets macOS tint the ring with native menu bar black/white & vibrancy.
                trackColor = NSColor.black.withAlphaComponent(0.26).cgColor
                progressColor = NSColor.black.cgColor
            } else {
                let isDark = NSAppearance.currentDrawing().bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
                trackColor = NSColor.labelColor.withAlphaComponent(isDark ? 0.30 : 0.24).cgColor
                progressColor = alertColor(for: level, isDark: isDark).cgColor
            }

            ctx.saveGState()

            // Thin background track to create clear visual hierarchy against the bold progress arc.
            ctx.setStrokeColor(trackColor)
            ctx.setLineWidth(trackStrokeWidth)
            ctx.addArc(center: center, radius: radius, startAngle: 0, endAngle: .pi * 2, clockwise: false)
            ctx.strokePath()

            // Bold progress arc starting at 12 o'clock and sweeping clockwise in flipped coordinates.
            if clamped > 0 {
                let startAngle = -CGFloat.pi / 2
                let endAngle = startAngle + CGFloat.pi * 2 * clamped
                ctx.setStrokeColor(progressColor)
                ctx.setLineWidth(progressStrokeWidth)
                ctx.setLineCap(.round)
                ctx.addArc(center: center, radius: radius, startAngle: startAngle, endAngle: endAngle, clockwise: false)
                ctx.strokePath()
            }

            ctx.restoreGState()
            return true
        }
        image.isTemplate = isTemplate
        return image
    }

    private static func alertColor(for level: MemoryPressureLevel, isDark: Bool) -> NSColor {
        switch level {
        case .normal:
            return .labelColor
        case .warning:
            return isDark
                ? .systemOrange
                : NSColor(srgbRed: 0.85, green: 0.42, blue: 0.0, alpha: 1.0)
        case .critical:
            return isDark
                ? .systemRed
                : NSColor(srgbRed: 0.84, green: 0.14, blue: 0.16, alpha: 1.0)
        }
    }
}
