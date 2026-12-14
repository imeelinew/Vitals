import AppKit
import Darwin

final class AppDelegate: NSObject, NSApplicationDelegate {
    private static let instanceLockPath = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Caches/com.eli.Vitals/instance.lock")

    private var instanceLockFD: Int32 = -1
    private var statusItem: NSStatusItem!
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
            button.image = MenuBarIcon.symbolImage
            button.imagePosition = .imageOnly
            button.imageScaling = .scaleNone
            button.setAccessibilityLabel("Vitals")
            button.toolTip = "Vitals"
        }

        windowManagement.start()
        buildMenu()
    }

    func applicationWillTerminate(_ notification: Notification) {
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
}

extension AppDelegate: NSMenuDelegate {
    func menuNeedsUpdate(_ menu: NSMenu) {
        if let memoryPressure = memoryPressureItem.view as? MemoryPressureView {
            memoryPressure.refresh()
        } else {
            memoryPressureItem.view = MemoryPressureView()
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

private enum MenuBarIcon {
    // 15pt semibold `gauge.with.needle` (~15.5pt ink) matches Kit's menu bar icon height and visual center.
    private static let canvasSize: CGFloat = 18

    static var symbolImage: NSImage {
        guard let base = NSImage(
            systemSymbolName: "gauge.with.needle",
            accessibilityDescription: "Vitals"
        ) else { return NSImage() }
        let configuration = NSImage.SymbolConfiguration(pointSize: 15, weight: .semibold)
        let symbol = base.withSymbolConfiguration(configuration) ?? base
        let side = max(Self.canvasSize, max(symbol.size.width, symbol.size.height))
        let image = NSImage(size: NSSize(width: side, height: side), flipped: false) { bounds in
            let symbolRect = NSRect(
                x: (bounds.width - symbol.size.width) / 2,
                y: (bounds.height - symbol.size.height) / 2,
                width: symbol.size.width,
                height: symbol.size.height
            )
            symbol.draw(in: symbolRect)
            return true
        }
        image.isTemplate = true
        return image
    }
}
