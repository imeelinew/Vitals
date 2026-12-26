import AppKit

// Stand-ins for AppWorkspace.swift. No permissions or running apps required.
enum AppListSection {
    static let finderBundleID = "local.fixture"
    static var apps = (1...6).map {
        RunningAppInfo(pid: pid_t($0), name: "App \($0)", bundleIdentifier: "test.\($0)", bundleURL: nil)
    }
    static func runningPIDs() -> Set<pid_t> { Set(apps.map(\.pid)) }
    static func collectAll() -> [RunningAppInfo] { apps }
}

enum SafeAppPrefs {
    static var ids: Set<String> = ["test.6"]
    static func bundleIDs() -> Set<String> { ids }
    static func setBundleIDs(_ value: Set<String>) { ids = value }
}

enum AppProcessTerminator {
    static var requests: [pid_t] = []
    static func requestQuit(pid: pid_t) -> Bool {
        requests.append(pid)
        return true
    }
}

enum RunningAppWindowCloser {
    static func requestAccessIfNeeded() -> Bool { false }
    static func closeAll(excludingBundleIDs: Set<String>, quittingPIDs: Set<pid_t>) { fatalError() }
}

func testWorkspace() {
    _ = NSApplication.shared
    let view = AppListView()
    let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 240, height: 314),
                          styleMask: .borderless, backing: .buffered, defer: false)
    window.contentView?.addSubview(view)
    view.refresh()
    func mouse(_ type: NSEvent.EventType, _ x: CGFloat, _ y: CGFloat) {
        let event = NSEvent.mouseEvent(with: type, location: view.convert(NSPoint(x: x, y: y), to: nil),
                                      modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber,
                                      context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!
        if type == .leftMouseDown { view.mouseDown(with: event) } else { view.mouseUp(with: event) }
    }
    let original = view.frame.height
    mouse(.leftMouseDown, 215, 51)
    precondition(AppProcessTerminator.requests.isEmpty)
    mouse(.leftMouseUp, 80, 51)
    precondition(AppProcessTerminator.requests.isEmpty)

    // A replacement under the pointer must not inherit the previous press.
    mouse(.leftMouseDown, 215, 51)
    AppListSection.apps.removeFirst()
    view.refresh(runningPIDs: AppListSection.runningPIDs())
    mouse(.leftMouseUp, 215, 51)
    precondition(AppProcessTerminator.requests.isEmpty)
    precondition(view.frame.height == original - 32)

    AppListSection.apps.reverse()
    view.refresh()
    for _ in 0..<2 {
        mouse(.leftMouseDown, 215, 51)
        mouse(.leftMouseUp, 215, 51)
    }
    precondition(AppProcessTerminator.requests == [2])
    precondition(view.frame.height == original - 32)
    for y: CGFloat in [83, 147] {
        mouse(.leftMouseDown, 60, y)
        mouse(.leftMouseUp, 60, y)
    }
    let quit = view.subviews.compactMap { $0 as? NSButton }.first { $0.title == "退出 (2)" }!
    precondition(quit.isEnabled)
    quit.performClick(nil)
    precondition(AppProcessTerminator.requests == [2, 3, 5])
    for pid: pid_t in [3, 5, 2, 4] {
        AppListSection.apps.removeAll { $0.pid == pid }
        view.refresh(runningPIDs: AppListSection.runningPIDs())
    }
    // Empty workspace label occupies one slot above the remaining safe row.
    precondition(view.frame.height == original - 4 * 32)
    mouse(.leftMouseDown, 215, 115)
    mouse(.leftMouseUp, 215, 115)
    precondition(AppProcessTerminator.requests == [2, 3, 5])
}

func testGeometry() {
    for height: CGFloat in [650, 810, 900] {
        let area = CGRect(x: -1441, y: 30, width: 1441, height: height)
        let left = WindowPlacement.leftHalf.frame(in: area)
        let right = WindowPlacement.rightHalf.frame(in: area)
        precondition(left.maxX == right.minX && left.union(right) == area)
        precondition(WindowPlacement.maximize.frame(in: area) == area)
        precondition(area.contains(WindowPlacement.centered.frame(in: area)))
        precondition(WindowMovement.left.frame(from: left, in: area) == nil)
        precondition(WindowResize.height.frame(from: right, in: area, by: 10) == nil)
        precondition(area.insetBy(dx: 0, dy: 0.5).aligns(with: area))
    }
    precondition(WindowPlacement.allCases.filter(\.followsWorkArea) == [.maximize, .leftHalf, .rightHalf])
}

testWorkspace()
testGeometry()
print("Workspace and window geometry checks passed")
