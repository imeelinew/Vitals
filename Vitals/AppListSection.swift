import AppKit
import ApplicationServices
import Darwin

struct RunningAppInfo {
    let pid: pid_t
    let name: String
    let bundleIdentifier: String?
    let bundleURL: URL?
    var memoryBytes: UInt64 = 0

    var memoryText: String {
        Self.formatBytes(memoryBytes)
    }

    static func formatBytes(_ bytes: UInt64) -> String {
        let mb = Double(bytes) / 1_048_576
        if mb >= 1024 {
            return String(format: "%.1f GB", mb / 1024)
        }
        return String(format: "%.0f MB", mb)
    }
}

enum AppListSection {
    static let finderBundleID = "com.apple.finder"

    // PROC_PIDCOALITIONINFO is the Darwin proc_pidinfo flavor used by XNU, but
    // its declaration lives in Apple's private proc_info header. Keep the
    // small value type local instead of importing or retaining a heavyweight API.
    private struct ProcessCoalitionInfo {
        var resourceID: UInt64 = 0
        var jetsamID: UInt64 = 0
        var reserved1: UInt64 = 0
        var reserved2: UInt64 = 0
        var reserved3: UInt64 = 0
    }

    private static let procPIDCoalitionInfo: Int32 = 20
    private static let processPathBufferSize: UInt32 = 4_096

    static func runningApplications() -> [NSRunningApplication] {
        let ownPID = ProcessInfo.processInfo.processIdentifier
        return NSWorkspace.shared.runningApplications.filter {
            $0.activationPolicy == .regular
                && $0.processIdentifier != ownPID
                && $0.bundleIdentifier != finderBundleID
                && !$0.isTerminated
        }
    }

    static func collectAll() -> [RunningAppInfo] {
        autoreleasepool {
            var apps = runningApplications().map {
                RunningAppInfo(
                    pid: $0.processIdentifier,
                    name: $0.localizedName ?? $0.bundleIdentifier ?? "PID \($0.processIdentifier)",
                    bundleIdentifier: $0.bundleIdentifier,
                    bundleURL: $0.bundleURL
                )
            }
            aggregateMemory(into: &apps)
            return apps.sorted { $0.memoryBytes > $1.memoryBytes }
        }
    }

    private static func aggregateMemory(into groups: inout [RunningAppInfo]) {
        guard !groups.isEmpty else { return }

        var coalitionOwners: [UInt64: Int] = [:]
        var ambiguousCoalitions = Set<UInt64>()
        var bundleOwners: [String: Int] = [:]

        for index in groups.indices {
            if let coalitionID = resourceCoalitionID(for: groups[index].pid) {
                if coalitionOwners[coalitionID] == nil, !ambiguousCoalitions.contains(coalitionID) {
                    coalitionOwners[coalitionID] = index
                } else {
                    coalitionOwners.removeValue(forKey: coalitionID)
                    ambiguousCoalitions.insert(coalitionID)
                }
            }
            if let bundlePath = groups[index].bundleURL?.path {
                bundleOwners[bundlePath] = index
            }
        }

        let bufferCount = proc_listpids(UInt32(PROC_ALL_PIDS), 0, nil, 0)
        guard bufferCount > 0 else {
            sampleMainProcesses(into: &groups)
            return
        }

        let count = Int(bufferCount) / MemoryLayout<pid_t>.size
        var pids = [pid_t](repeating: 0, count: count)
        let actual = proc_listpids(UInt32(PROC_ALL_PIDS), 0, &pids, bufferCount)
        guard actual > 0 else {
            sampleMainProcesses(into: &groups)
            return
        }

        let actualCount = Int(actual) / MemoryLayout<pid_t>.size
        var pathBuffer = [CChar](repeating: 0, count: Int(processPathBufferSize))

        for pid in pids.prefix(actualCount) where pid > 0 {
            var owner: Int?
            if let coalitionID = resourceCoalitionID(for: pid) {
                owner = coalitionOwners[coalitionID]
            }

            if owner == nil {
                let length = proc_pidpath(pid, &pathBuffer, processPathBufferSize)
                if length > 0 {
                    let path = String(cString: pathBuffer)
                    if let bundlePath = outermostBundlePath(in: path) {
                        owner = bundleOwners[bundlePath]
                    }
                }
            }

            if let owner {
                groups[owner].memoryBytes &+= memoryBytes(for: pid)
            }
        }
    }

    private static func sampleMainProcesses(into groups: inout [RunningAppInfo]) {
        for index in groups.indices {
            groups[index].memoryBytes = memoryBytes(for: groups[index].pid)
        }
    }

    private static func outermostBundlePath(in executablePath: String) -> String? {
        guard let range = executablePath.range(of: ".app/") else { return nil }
        return String(executablePath[..<range.lowerBound]) + ".app"
    }

    private static func resourceCoalitionID(for pid: pid_t) -> UInt64? {
        var info = ProcessCoalitionInfo()
        let expectedSize = Int32(MemoryLayout<ProcessCoalitionInfo>.size)
        let size = proc_pidinfo(
            pid,
            procPIDCoalitionInfo,
            0,
            &info,
            expectedSize
        )
        guard size == expectedSize, info.resourceID != 0 else { return nil }
        return info.resourceID
    }

    private static func memoryBytes(for pid: pid_t) -> UInt64 {
        physicalFootprintBytes(for: pid) ?? residentBytes(for: pid)
    }

    private static func physicalFootprintBytes(for pid: pid_t) -> UInt64? {
        var info = rusage_info_v2()
        let result = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { rebound in
                proc_pid_rusage(pid, RUSAGE_INFO_V2, rebound)
            }
        }
        guard result == 0 else { return nil }
        return info.ri_phys_footprint
    }

    private static func residentBytes(for pid: pid_t) -> UInt64 {
        var info = proc_taskinfo()
        let size = proc_pidinfo(
            pid,
            PROC_PIDTASKINFO,
            0,
            &info,
            Int32(MemoryLayout<proc_taskinfo>.size)
        )
        guard size == Int32(MemoryLayout<proc_taskinfo>.size) else { return 0 }
        return info.pti_resident_size
    }
}

private enum AppIcon {
    static let size = NSSize(width: 20, height: 20)

    static func rendered(for bundleURL: URL?) -> NSImage? {
        guard let path = bundleURL?.path else { return nil }
        let source = NSWorkspace.shared.icon(forFile: path)
        guard source.isValid, source.size.width > 0, source.size.height > 0 else { return nil }

        return NSImage(size: size, flipped: false) { rect in
            NSGraphicsContext.current?.imageInterpolation = .high
            source.draw(
                in: rect,
                from: NSRect(origin: .zero, size: source.size),
                operation: .sourceOver,
                fraction: 1
            )
            return true
        }
    }
}

private enum SymbolCache {
    static func image(named name: String, pointSize: CGFloat, weight: NSFont.Weight = .medium) -> NSImage? {
        let config = NSImage.SymbolConfiguration(pointSize: pointSize, weight: weight)
        let symbol = NSImage(systemSymbolName: name, accessibilityDescription: nil)?
            .withSymbolConfiguration(config)
        symbol?.isTemplate = true
        return symbol
    }
}

private class PillActionButton: NSButton {
    enum Tone {
        case neutral
        case destructive
    }

    var tone: Tone = .neutral {
        didSet { needsDisplay = true }
    }

    private(set) var isHovered = false
    private var hoverTrackingArea: NSTrackingArea?

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let hoverTrackingArea {
            removeTrackingArea(hoverTrackingArea)
        }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        hoverTrackingArea = area
    }

    override func mouseEntered(with event: NSEvent) {
        isHovered = true
        needsDisplay = true
    }

    override func mouseExited(with event: NSEvent) {
        isHovered = false
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        let rect = bounds.insetBy(dx: 0.5, dy: 0.5)
        let path = NSBezierPath(roundedRect: rect, xRadius: 8, yRadius: 8)

        let fillColor: NSColor
        let strokeColor: NSColor
        let textColor: NSColor

        if !isEnabled {
            fillColor = NSColor.labelColor.withAlphaComponent(0.03)
            strokeColor = NSColor.labelColor.withAlphaComponent(0.06)
            textColor = NSColor.tertiaryLabelColor
        } else {
            switch tone {
            case .neutral:
                let alpha: CGFloat = isHighlighted ? 0.13 : (isHovered ? 0.10 : 0.06)
                fillColor = NSColor.labelColor.withAlphaComponent(alpha)
                strokeColor = NSColor.labelColor.withAlphaComponent(isHovered ? 0.14 : 0.09)
                textColor = NSColor.labelColor.withAlphaComponent(0.9)
            case .destructive:
                let alpha: CGFloat = isHighlighted ? 0.22 : (isHovered ? 0.17 : 0.11)
                fillColor = NSColor.systemRed.withAlphaComponent(alpha)
                strokeColor = NSColor.systemRed.withAlphaComponent(isHovered ? 0.36 : 0.22)
                textColor = NSColor.systemRed
            }
        }

        fillColor.setFill()
        path.fill()
        strokeColor.setStroke()
        path.lineWidth = 1
        path.stroke()

        let attributes: [NSAttributedString.Key: Any] = [
            .font: font ?? NSFont.systemFont(ofSize: 12, weight: .medium),
            .foregroundColor: textColor
        ]
        let text = title as NSString
        let size = text.size(withAttributes: attributes)
        text.draw(
            at: NSPoint(x: round(bounds.midX - size.width / 2), y: round(bounds.midY - size.height / 2)),
            withAttributes: attributes
        )
    }
}

private final class HoldDangerButton: PillActionButton {
    private static let holdDuration: Double = 1.05
    private static let frameInterval: TimeInterval = 1.0 / 60.0
    private static let retractionDuration: Double = 0.22
    private static let initialProgress: CGFloat = 0.03
    private static let holdTitle = "继续按住以清空"
    private static let holdTitleAttributes: [NSAttributedString.Key: Any] = [
        .font: NSFont.systemFont(ofSize: 12, weight: .medium),
        .foregroundColor: NSColor.systemRed
    ]
    private static let filledTitleAttributes: [NSAttributedString.Key: Any] = [
        .font: NSFont.systemFont(ofSize: 12, weight: .medium),
        .foregroundColor: NSColor.white
    ]

    private var holdProgress: CGFloat = 0
    private var hasConfirmation = false
    private var retractionTimer: Timer?

    override func mouseDown(with event: NSEvent) {
        guard isEnabled, let trackingWindow = window else {
            super.mouseDown(with: event)
            return
        }

        stopRetraction()
        holdProgress = 0
        hasConfirmation = false
        setHoldProgress(Self.initialProgress)

        let startedAt = DispatchTime.now().uptimeNanoseconds
        let eventMask: NSEvent.EventTypeMask = [.leftMouseDragged, .leftMouseUp]
        var didTrigger = false
        var wasCancelled = false
        var endedByMouseUp = false

        while !endedByMouseUp {
            guard window === trackingWindow, trackingWindow.isVisible else {
                wasCancelled = true
                break
            }

            if !wasCancelled, !didTrigger {
                let elapsedNanoseconds = DispatchTime.now().uptimeNanoseconds - startedAt
                let elapsed = Double(elapsedNanoseconds) / 1_000_000_000
                setHoldProgress(max(holdProgress, CGFloat(elapsed / Self.holdDuration)))

                if holdProgress >= 1 {
                    didTrigger = true
                    trackingWindow.displayIfNeeded()
                    hasConfirmation = true
                    sendAction(action, to: target)
                    hasConfirmation = false
                }
            }

            let deadline = Date(timeIntervalSinceNow: Self.frameInterval)
            guard let nextEvent = trackingWindow.nextEvent(
                matching: eventMask,
                until: deadline,
                inMode: .eventTracking,
                dequeue: true
            ) else {
                continue
            }

            switch nextEvent.type {
            case .leftMouseDragged:
                let point = convert(nextEvent.locationInWindow, from: nil)
                if !bounds.contains(point) {
                    wasCancelled = true
                    resetVisualState()
                }
            case .leftMouseUp:
                endedByMouseUp = true
            default:
                break
            }
        }

        if wasCancelled {
            resetVisualState()
        } else {
            startRetraction()
        }
    }

    func consumeConfirmation() -> Bool {
        defer { hasConfirmation = false }
        return hasConfirmation
    }

    override func draw(_ dirtyRect: NSRect) {
        let buttonRect = bounds.insetBy(dx: 0.5, dy: 0.5)
        let path = NSBezierPath(roundedRect: buttonRect, xRadius: 8, yRadius: 8)

        guard holdProgress > 0 else {
            // Calm neutral at rest; softly hints danger only on hover.
            let fillColor: NSColor
            let strokeColor: NSColor
            let textColor: NSColor
            if !isEnabled {
                fillColor = NSColor.labelColor.withAlphaComponent(0.03)
                strokeColor = NSColor.labelColor.withAlphaComponent(0.06)
                textColor = NSColor.tertiaryLabelColor
            } else if isHovered {
                fillColor = NSColor.systemRed.withAlphaComponent(0.10)
                strokeColor = NSColor.systemRed.withAlphaComponent(0.28)
                textColor = NSColor.systemRed
            } else {
                fillColor = NSColor.labelColor.withAlphaComponent(0.055)
                strokeColor = NSColor.labelColor.withAlphaComponent(0.10)
                textColor = NSColor.labelColor.withAlphaComponent(0.85)
            }

            fillColor.setFill()
            path.fill()
            strokeColor.setStroke()
            path.lineWidth = 1
            path.stroke()

            let attributes: [NSAttributedString.Key: Any] = [
                .font: font ?? NSFont.systemFont(ofSize: 12, weight: .medium),
                .foregroundColor: textColor
            ]
            let text = title as NSString
            let size = text.size(withAttributes: attributes)
            text.draw(
                at: NSPoint(x: round(bounds.midX - size.width / 2), y: round(bounds.midY - size.height / 2)),
                withAttributes: attributes
            )
            return
        }

        NSColor.systemRed.withAlphaComponent(0.12).setFill()
        path.fill()
        NSColor.systemRed.withAlphaComponent(0.35).setStroke()
        path.lineWidth = 1
        path.stroke()

        let progressRect = NSRect(
            x: buttonRect.minX,
            y: buttonRect.minY,
            width: buttonRect.width * holdProgress,
            height: buttonRect.height
        )
        NSGraphicsContext.saveGraphicsState()
        path.addClip()
        NSColor.systemRed.setFill()
        progressRect.fill()
        NSGraphicsContext.restoreGraphicsState()

        let title = Self.holdTitle as NSString
        let size = title.size(withAttributes: Self.holdTitleAttributes)
        let titlePoint = NSPoint(
            x: round(bounds.midX - size.width / 2),
            y: round(bounds.midY - size.height / 2)
        )
        title.draw(at: titlePoint, withAttributes: Self.holdTitleAttributes)

        NSGraphicsContext.saveGraphicsState()
        path.addClip()
        NSBezierPath(rect: progressRect).addClip()
        title.draw(at: titlePoint, withAttributes: Self.filledTitleAttributes)
        NSGraphicsContext.restoreGraphicsState()
    }

    private func setHoldProgress(_ progress: CGFloat) {
        let clamped = min(max(progress, 0), 1)
        guard clamped != holdProgress else { return }
        holdProgress = clamped
        needsDisplay = true
        displayIfNeeded()
    }

    private func startRetraction() {
        stopRetraction()
        let startingProgress = holdProgress
        guard startingProgress > 0 else {
            resetVisualState()
            return
        }

        let startedAt = DispatchTime.now().uptimeNanoseconds
        let timer = Timer(timeInterval: Self.frameInterval, repeats: true) { [weak self] timer in
            guard let self else {
                timer.invalidate()
                return
            }

            let elapsedNanoseconds = DispatchTime.now().uptimeNanoseconds - startedAt
            let elapsed = Double(elapsedNanoseconds) / 1_000_000_000
            let fraction = min(elapsed / Self.retractionDuration, 1)
            let remaining = 1 - fraction
            self.setHoldProgress(startingProgress * CGFloat(remaining * remaining * remaining))

            if fraction >= 1 {
                self.resetVisualState()
            }
        }
        retractionTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    private func stopRetraction() {
        retractionTimer?.invalidate()
        retractionTimer = nil
    }

    private func resetVisualState() {
        stopRetraction()
        holdProgress = 0
        hasConfirmation = false
        needsDisplay = true
        displayIfNeeded()
    }

    deinit {
        retractionTimer?.invalidate()
    }
}

enum SafeAppPrefs {
    private static let key = "appList.safeAppBundleIDs"
    private static let defaults = UserDefaults.standard

    static func bundleIDs() -> Set<String> {
        Set(defaults.stringArray(forKey: key) ?? [])
    }

    static func setBundleIDs(_ ids: Set<String>) {
        defaults.set(Array(ids).sorted(), forKey: key)
    }
}

private enum AppProcessTerminator {
    static func requestQuit(pid: pid_t) {
        guard let app = NSRunningApplication(processIdentifier: pid),
              app.bundleIdentifier != AppListSection.finderBundleID else { return }
        // A normal quit lets the application handle unsaved work or cancel quitting.
        _ = app.terminate()
    }
}

private enum RunningAppWindowCloser {
    static func requestAccessIfNeeded() -> Bool {
        guard !AXIsProcessTrusted() else { return true }
        let promptKey = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
        _ = AXIsProcessTrustedWithOptions([promptKey: true] as CFDictionary)
        return false
    }

    static func closeAll(excludingBundleIDs safeIDs: Set<String>, quittingPIDs: Set<pid_t>) {
        autoreleasepool {
            closeAllRunningApplicationWindows(excludingBundleIDs: safeIDs, quittingPIDs: quittingPIDs)
        }
    }

    private static func closeAllRunningApplicationWindows(excludingBundleIDs safeIDs: Set<String>, quittingPIDs: Set<pid_t>) {
        guard AXIsProcessTrusted() else { return }

        let ownPID = ProcessInfo.processInfo.processIdentifier
        for app in NSWorkspace.shared.runningApplications {
            guard app.processIdentifier != ownPID, app.activationPolicy != .prohibited else { continue }
            // Leave save/cancel handling entirely to apps already asked to quit.
            guard !quittingPIDs.contains(app.processIdentifier) else { continue }
            if let bundleID = app.bundleIdentifier,
               bundleID != AppListSection.finderBundleID,
               safeIDs.contains(bundleID) { continue }
            closeWindows(of: app.processIdentifier)
        }
    }

    private static func closeWindows(of pid: pid_t) {
        let application = AXUIElementCreateApplication(pid)
        var windowsValue: CFTypeRef?
        guard AXUIElementCopyAttributeValue(
            application,
            kAXWindowsAttribute as CFString,
            &windowsValue
        ) == .success, let windows = windowsValue as? [AXUIElement] else { return }

        for window in windows {
            var closeButtonValue: CFTypeRef?
            guard AXUIElementCopyAttributeValue(
                window,
                kAXCloseButtonAttribute as CFString,
                &closeButtonValue
            ) == .success, let closeButtonValue else { continue }

            let closeButton = closeButtonValue as! AXUIElement
            _ = AXUIElementPerformAction(closeButton, kAXPressAction as CFString)
        }
    }
}

final class AppListView: NSView {
    private enum InlineAction: Equatable {
        case shield
        case quit
    }

    private struct Row {
        var frame: NSRect
        let pid: pid_t
        let icon: NSImage?
        let name: String
        let memoryBytes: UInt64
        let memoryText: String
        let bundleIdentifier: String?
        let isSafe: Bool
        var isSelected: Bool
        var opacity: CGFloat = 1
    }

    private var rows: [Row] = []
    private var departingRows: [Row] = []
    private var quittingPIDs = Set<pid_t>()
    private var listAnimationTimer: Timer?
    private var safeHeaderOpacity: CGFloat = 1
    private var emptyStateOpacity: CGFloat = 1
    private var safeHeaderFrame: NSRect?
    private var hasNormalRows = false

    private var hoveredRowIdx: Int?
    private var hoveredAction: InlineAction?
    private var isCancelSelectionHovered = false
    private var hoverTrackingArea: NSTrackingArea?

    private var anchorIdx: Int?
    private var dragStartIdx: Int?
    private var dragLastIdx: Int?
    private var dragStartPoint: NSPoint?
    private var dragDidMove = false
    private var dragDirection = 0
    private var dragTargetSelected = false

    private var runningAppsTimer: Timer?
    private let safeZoneButton = PillActionButton()
    private let quitButton = PillActionButton()
    private let quitAllButton = HoldDangerButton()

    // Layout geometry
    private let panelWidth: CGFloat = 276
    private let margin: CGFloat = 14
    private var contentWidth: CGFloat { panelWidth - margin * 2 }
    private let headerY: CGFloat = 10
    private let headerHeight: CGFloat = 20
    private let headerBottomGap: CGFloat = 8
    private let rowHeight: CGFloat = 30
    private let rowSpacing: CGFloat = 2
    private let rowHorizontalBleed: CGFloat = 6
    private let sectionSpacing: CGFloat = 12
    private let sectionHeaderHeight: CGFloat = 16
    private let iconSize: CGFloat = 20
    private let iconNameGap: CGFloat = 9
    private let inlineButtonSize: CGFloat = 22
    private let inlineButtonGap: CGFloat = 4
    private let actionBarHeight: CGFloat = 34
    private let actionBarTopGap: CGFloat = 12
    private let bottomPadding: CGFloat = 10
    private let buttonGap: CGFloat = 8

    // Typography
    private let titleAttributes: [NSAttributedString.Key: Any] = [
        .font: NSFont.systemFont(ofSize: 13, weight: .semibold),
        .foregroundColor: NSColor.labelColor
    ]
    private let headerMetaAttributes: [NSAttributedString.Key: Any] = [
        .font: NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .regular),
        .foregroundColor: NSColor.tertiaryLabelColor
    ]
    private let cancelLinkAttributes: [NSAttributedString.Key: Any] = [
        .font: NSFont.systemFont(ofSize: 11, weight: .medium),
        .foregroundColor: NSColor.controlAccentColor
    ]
    private let nameAttributes: [NSAttributedString.Key: Any]
    private let safeNameAttributes: [NSAttributedString.Key: Any]
    private let memoryAttributes: [NSAttributedString.Key: Any] = [
        .font: NSFont.monospacedDigitSystemFont(ofSize: 11.5, weight: .regular),
        .foregroundColor: NSColor.secondaryLabelColor
    ]
    private let safeMemoryAttributes: [NSAttributedString.Key: Any] = [
        .font: NSFont.monospacedDigitSystemFont(ofSize: 11.5, weight: .regular),
        .foregroundColor: NSColor.tertiaryLabelColor
    ]
    private let sectionHeaderAttributes: [NSAttributedString.Key: Any] = [
        .font: NSFont.systemFont(ofSize: 11, weight: .medium),
        .foregroundColor: NSColor.tertiaryLabelColor
    ]
    private let emptyStateAttributes: [NSAttributedString.Key: Any] = [
        .font: NSFont.systemFont(ofSize: 12, weight: .regular),
        .foregroundColor: NSColor.tertiaryLabelColor
    ]

    // Symbols
    private let quitSymbol = SymbolCache.image(named: "xmark", pointSize: 10.5, weight: .semibold)
    private let shieldAddSymbol = SymbolCache.image(named: "shield", pointSize: 11.5, weight: .medium)
    private let shieldRemoveSymbol = SymbolCache.image(named: "shield.slash", pointSize: 11.5, weight: .medium)
    private let shieldHeaderSymbol = SymbolCache.image(named: "shield.fill", pointSize: 9.5, weight: .medium)
    private let checkSymbol = SymbolCache.image(named: "checkmark", pointSize: 9.5, weight: .bold)

    override var isFlipped: Bool { true }

    init() {
        let truncatingStyle = NSMutableParagraphStyle()
        truncatingStyle.lineBreakMode = .byTruncatingTail
        nameAttributes = [
            .font: NSFont.systemFont(ofSize: 13, weight: .regular),
            .foregroundColor: NSColor.labelColor,
            .paragraphStyle: truncatingStyle
        ]
        safeNameAttributes = [
            .font: NSFont.systemFont(ofSize: 13, weight: .regular),
            .foregroundColor: NSColor.secondaryLabelColor,
            .paragraphStyle: truncatingStyle
        ]

        super.init(frame: NSRect(x: 0, y: 0, width: panelWidth, height: 100))

        configureButton(safeZoneButton, tone: .neutral, action: #selector(toggleSelectedSafeZone))
        configureButton(quitButton, tone: .destructive, action: #selector(quitSelected))
        configureButton(quitAllButton, tone: .neutral, action: #selector(quitAllButtonPressed))
        quitAllButton.title = "长按清空工作区"
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let hoverTrackingArea {
            removeTrackingArea(hoverTrackingArea)
        }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .mouseMoved, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        hoverTrackingArea = area
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        runningAppsTimer?.invalidate()
        runningAppsTimer = nil
        if window == nil {
            listAnimationTimer?.invalidate()
            listAnimationTimer = nil
            departingRows.removeAll()
            hoveredRowIdx = nil
            hoveredAction = nil
            isCancelSelectionHovered = false
            return
        }

        let timer = Timer(timeInterval: 0.5, repeats: true) { [weak self] _ in
            self?.refreshIfRunningAppsChanged()
        }
        // Keep checking during menu tracking, when main-queue delays may not run.
        RunLoop.main.add(timer, forMode: .common)
        runningAppsTimer = timer
    }

    deinit {
        runningAppsTimer?.invalidate()
        listAnimationTimer?.invalidate()
    }

    private func refreshIfRunningAppsChanged() {
        let runningPIDs = Set(AppListSection.runningApplications().map(\.processIdentifier))
        quittingPIDs.formIntersection(runningPIDs)
        guard runningPIDs != Set(rows.map(\.pid)) else { return }
        refresh()
    }

    private func configureButton(_ button: PillActionButton, tone: PillActionButton.Tone, action: Selector) {
        button.isBordered = false
        button.tone = tone
        button.font = .systemFont(ofSize: 12, weight: .medium)
        button.target = self
        button.action = action
        button.isEnabled = false
        addSubview(button)
    }

    func refresh() {
        let previousRows = rows
        let previousHeader = safeHeaderFrame
        let previousHeaderOpacity = safeHeaderOpacity
        let previousHeight = frame.height
        listAnimationTimer?.invalidate()
        listAnimationTimer = nil
        autoreleasepool {
            rebuildRows(from: AppListSection.collectAll())
        }
        let layoutChanged = previousRows.map(\.pid) != rows.map(\.pid)
            || previousHeader != safeHeaderFrame
        if layoutChanged, window?.isVisible == true,
           !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            animateListChange(from: previousRows, header: previousHeader,
                              headerOpacity: previousHeaderOpacity, height: previousHeight)
        } else {
            departingRows.removeAll()
            safeHeaderOpacity = 1
            emptyStateOpacity = 1
            layoutButtons()
        }
        syncHoverWithCurrentMouse()
        needsDisplay = true
    }

    private func animateListChange(from previousRows: [Row], header previousHeader: NSRect?,
                                   headerOpacity previousHeaderOpacity: CGFloat, height previousHeight: CGFloat) {
        let targets = rows
        let targetHeader = safeHeaderFrame
        let targetPIDs = Set(targets.map(\.pid))
        let starts = Dictionary(uniqueKeysWithValues: previousRows.map { ($0.pid, $0) })
        let removed = previousRows.filter { !targetPIDs.contains($0.pid) } + departingRows
        let targetBottom = targets.last?.frame.maxY ?? (headerY + headerHeight + headerBottomGap + rowHeight)
        let previousBottom = previousHeight - (actionBarTopGap + actionBarHeight + bottomPadding)
        let startedAt = ProcessInfo.processInfo.systemUptime
        let fadeDuration = removed.isEmpty && !(previousHeader != nil && targetHeader == nil) ? 0.0 : 0.11
        let movementDuration = 0.22

        func render(fade: CGFloat, movement progress: CGFloat, in view: AppListView) {
            view.rows = targets.map { target in
                var row = target
                if let start = starts[target.pid] {
                    row.frame.origin.y = start.frame.minY + (target.frame.minY - start.frame.minY) * progress
                    row.opacity = start.opacity + (1 - start.opacity) * progress
                } else {
                    row.frame.origin.y += 6 * (1 - progress)
                    row.opacity = progress
                }
                row.isSelected = view.rows.first(where: { $0.pid == target.pid })?.isSelected ?? target.isSelected
                return row
            }
            view.departingRows = removed.map { source in
                var row = source
                row.frame.origin.x += 10 * fade
                row.opacity *= 1 - fade
                return row
            }
            if let targetHeader {
                var header = targetHeader
                if let previousHeader {
                    header.origin.y = previousHeader.minY + (targetHeader.minY - previousHeader.minY) * progress
                }
                view.safeHeaderFrame = header
                let startOpacity = previousHeader == nil ? 0 : previousHeaderOpacity
                view.safeHeaderOpacity = startOpacity + (1 - startOpacity) * progress
            } else {
                view.safeHeaderFrame = fade < 1 ? previousHeader : nil
                view.safeHeaderOpacity = previousHeaderOpacity * (1 - fade)
            }
            view.emptyStateOpacity = previousRows.isEmpty ? 1 : progress
            view.layoutButtons(contentBottom: previousBottom + (targetBottom - previousBottom) * progress)
            view.needsDisplay = true
        }

        render(fade: 0, movement: 0, in: self)
        let timer = Timer(timeInterval: 1.0 / 60.0, repeats: true) { [weak self] timer in
            guard let self else {
                timer.invalidate()
                return
            }
            let elapsed = ProcessInfo.processInfo.systemUptime - startedAt
            let fade = fadeDuration == 0 ? 1 : min(elapsed / fadeDuration, 1)
            let movement = min(max((elapsed - fadeDuration) / movementDuration, 0), 1)
            render(fade: CGFloat(fade), movement: CGFloat(1 - pow(1 - movement, 3)), in: self)
            if movement >= 1 {
                timer.invalidate()
                self.listAnimationTimer = nil
                self.departingRows.removeAll()
                self.syncHoverWithCurrentMouse()
            }
        }
        listAnimationTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    private func rebuildRows(from apps: [RunningAppInfo]) {
        let selectedPIDs = Set(rows.lazy.filter(\.isSelected).map(\.pid))
        rows.removeAll(keepingCapacity: true)
        safeHeaderFrame = nil
        anchorIdx = nil
        dragStartIdx = nil
        dragLastIdx = nil
        dragStartPoint = nil
        dragDidMove = false
        dragDirection = 0

        let safeIDs = SafeAppPrefs.bundleIDs()
        var normal: [RunningAppInfo] = []
        var safe: [RunningAppInfo] = []
        normal.reserveCapacity(apps.count)
        safe.reserveCapacity(safeIDs.count)

        for info in apps {
            if let bundleID = info.bundleIdentifier, safeIDs.contains(bundleID) {
                safe.append(info)
            } else {
                normal.append(info)
            }
        }

        hasNormalRows = !normal.isEmpty
        var y = headerY + headerHeight + headerBottomGap

        if !normal.isEmpty {
            appendRows(normal, isSafe: false, selectedPIDs: selectedPIDs, y: &y)
        } else if !safe.isEmpty {
            // Leave room for the quiet "工作区已清空" note above Safe Zone.
            y += rowHeight + rowSpacing
        }

        if !safe.isEmpty {
            y += sectionSpacing - rowSpacing
            safeHeaderFrame = NSRect(x: margin, y: y, width: contentWidth, height: sectionHeaderHeight)
            y += sectionHeaderHeight + 6
            appendRows(safe, isSafe: true, selectedPIDs: selectedPIDs, y: &y)
        }

        updateButtons()
    }

    private func layoutButtons(contentBottom: CGFloat? = nil) {
        let contentBottom = contentBottom ?? rows.last?.frame.maxY ?? (headerY + headerHeight + headerBottomGap + rowHeight)
        let barY = contentBottom + actionBarTopGap
        let halfWidth = (contentWidth - buttonGap) / 2

        safeZoneButton.frame = NSRect(x: margin, y: barY, width: halfWidth, height: actionBarHeight)
        quitButton.frame = NSRect(x: margin + halfWidth + buttonGap, y: barY, width: halfWidth, height: actionBarHeight)
        quitAllButton.frame = NSRect(x: margin, y: barY, width: contentWidth, height: actionBarHeight)

        setFrameSize(NSSize(width: panelWidth, height: barY + actionBarHeight + bottomPadding))
    }

    private func appendRows(_ infos: [RunningAppInfo], isSafe: Bool, selectedPIDs: Set<pid_t>, y: inout CGFloat) {
        for info in infos {
            rows.append(Row(
                frame: NSRect(
                    x: margin - rowHorizontalBleed,
                    y: y,
                    width: contentWidth + rowHorizontalBleed * 2,
                    height: rowHeight
                ),
                pid: info.pid,
                icon: AppIcon.rendered(for: info.bundleURL),
                name: info.name,
                memoryBytes: info.memoryBytes,
                memoryText: info.memoryText,
                bundleIdentifier: info.bundleIdentifier,
                isSafe: isSafe,
                isSelected: selectedPIDs.contains(info.pid)
            ))
            y += rowHeight + rowSpacing
        }
    }

    // MARK: - Inline Action Geometry

    private func quitActionRect(for row: Row) -> NSRect {
        NSRect(
            x: row.frame.maxX - rowHorizontalBleed - inlineButtonSize,
            y: round(row.frame.midY - inlineButtonSize / 2),
            width: inlineButtonSize,
            height: inlineButtonSize
        )
    }

    private func shieldActionRect(for row: Row) -> NSRect {
        let rightEdge = row.isSafe
            ? row.frame.maxX - rowHorizontalBleed
            : quitActionRect(for: row).minX - inlineButtonGap
        return NSRect(
            x: rightEdge - inlineButtonSize,
            y: round(row.frame.midY - inlineButtonSize / 2),
            width: inlineButtonSize,
            height: inlineButtonSize
        )
    }

    private func cancelSelectionRect() -> NSRect {
        let text = "取消" as NSString
        let size = text.size(withAttributes: cancelLinkAttributes)
        return NSRect(
            x: margin + contentWidth - size.width - 6,
            y: headerY - 1,
            width: size.width + 8,
            height: headerHeight + 2
        )
    }

    private func inlineAction(at point: NSPoint, in row: Row) -> InlineAction? {
        guard !hasSelection else { return nil }
        if !row.isSafe, quitActionRect(for: row).contains(point) {
            return .quit
        }
        if row.bundleIdentifier != nil, shieldActionRect(for: row).contains(point) {
            return .shield
        }
        return nil
    }

    // MARK: - Drawing

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        drawHeader()

        if !hasNormalRows {
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current?.cgContext.setAlpha(emptyStateOpacity)
            let emptyY = headerY + headerHeight + headerBottomGap
            let emptyText = "工作区已清空" as NSString
            let size = emptyText.size(withAttributes: emptyStateAttributes)
            emptyText.draw(
                at: NSPoint(x: margin, y: round(emptyY + (rowHeight - size.height) / 2)),
                withAttributes: emptyStateAttributes
            )
            NSGraphicsContext.restoreGraphicsState()
        }

        if let frame = safeHeaderFrame {
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current?.cgContext.setAlpha(safeHeaderOpacity)
            var textX = frame.minX
            if let symbol = shieldHeaderSymbol {
                let symbolRect = NSRect(
                    x: frame.minX,
                    y: round(frame.midY - symbol.size.height / 2),
                    width: symbol.size.width,
                    height: symbol.size.height
                )
                drawTintedSymbol(symbol, in: symbolRect, color: NSColor.tertiaryLabelColor)
                textX = symbolRect.maxX + 4
            }
            let title = "安全区" as NSString
            let titleSize = title.size(withAttributes: sectionHeaderAttributes)
            title.draw(
                at: NSPoint(x: textX, y: round(frame.midY - titleSize.height / 2)),
                withAttributes: sectionHeaderAttributes
            )
            NSGraphicsContext.restoreGraphicsState()
        }

        for row in departingRows where dirtyRect.intersects(row.frame) {
            drawRow(row, isHovered: false, hoveredAction: nil)
        }
        for (index, row) in rows.enumerated() where dirtyRect.intersects(row.frame) {
            let isRowHovered = hoveredRowIdx == index
            drawRow(row, isHovered: isRowHovered, hoveredAction: isRowHovered ? hoveredAction : nil)
        }
    }

    private func drawHeader() {
        let title = "工作区" as NSString
        let titleSize = title.size(withAttributes: titleAttributes)
        title.draw(
            at: NSPoint(x: margin, y: round(headerY + (headerHeight - titleSize.height) / 2)),
            withAttributes: titleAttributes
        )

        if hasSelection {
            let cancelRect = cancelSelectionRect()
            if isCancelSelectionHovered {
                NSColor.controlAccentColor.withAlphaComponent(0.10).setFill()
                NSBezierPath(roundedRect: cancelRect, xRadius: 5, yRadius: 5).fill()
            }
            let cancelText = "取消" as NSString
            let cancelSize = cancelText.size(withAttributes: cancelLinkAttributes)
            cancelText.draw(
                at: NSPoint(
                    x: round(cancelRect.midX - cancelSize.width / 2),
                    y: round(headerY + (headerHeight - cancelSize.height) / 2)
                ),
                withAttributes: cancelLinkAttributes
            )

            let countText = "已选 \(selectedRows.count) 项" as NSString
            let countSize = countText.size(withAttributes: headerMetaAttributes)
            countText.draw(
                at: NSPoint(
                    x: cancelRect.minX - countSize.width - 8,
                    y: round(headerY + (headerHeight - countSize.height) / 2)
                ),
                withAttributes: headerMetaAttributes
            )
        } else {
            let normalRows = rows.filter { !$0.isSafe }
            guard !normalRows.isEmpty else { return }
            let totalBytes = normalRows.reduce(UInt64(0)) { $0 &+ $1.memoryBytes }
            let summary = "\(normalRows.count) 个应用 · \(RunningAppInfo.formatBytes(totalBytes))" as NSString
            let summarySize = summary.size(withAttributes: headerMetaAttributes)
            summary.draw(
                at: NSPoint(
                    x: margin + contentWidth - summarySize.width,
                    y: round(headerY + (headerHeight - summarySize.height) / 2)
                ),
                withAttributes: headerMetaAttributes
            )
        }
    }

    private func drawRow(_ row: Row, isHovered: Bool, hoveredAction: InlineAction?) {
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }

        let effectiveAlpha = quittingPIDs.contains(row.pid) ? row.opacity * 0.45 : row.opacity
        NSGraphicsContext.current?.cgContext.setAlpha(effectiveAlpha)

        // Row capsule background
        if row.isSelected {
            let alpha: CGFloat = isHovered ? 0.18 : 0.13
            NSColor.controlAccentColor.withAlphaComponent(alpha).setFill()
            NSBezierPath(roundedRect: row.frame, xRadius: 7, yRadius: 7).fill()
        } else if isHovered {
            NSColor.labelColor.withAlphaComponent(0.06).setFill()
            NSBezierPath(roundedRect: row.frame, xRadius: 7, yRadius: 7).fill()
        }

        // App icon (locked horizontal axis regardless of selection or hover)
        let iconRect = NSRect(
            x: margin,
            y: round(row.frame.midY - iconSize / 2),
            width: iconSize,
            height: iconSize
        )
        row.icon?.draw(
            in: iconRect,
            from: NSRect(origin: .zero, size: AppIcon.size),
            operation: .sourceOver,
            fraction: 1,
            respectFlipped: true,
            hints: nil
        )

        let nameX = iconRect.maxX + iconNameGap
        let showInlineActions = isHovered && !hasSelection
        let trailingRightEdge: CGFloat

        if showInlineActions {
            var leftMostButton = row.frame.maxX - rowHorizontalBleed
            if !row.isSafe {
                let quitRect = quitActionRect(for: row)
                drawInlineActionButton(
                    symbol: quitSymbol,
                    in: quitRect,
                    isHovered: hoveredAction == .quit,
                    isDestructive: true
                )
                leftMostButton = quitRect.minX
            }
            if row.bundleIdentifier != nil {
                let shieldRect = shieldActionRect(for: row)
                drawInlineActionButton(
                    symbol: row.isSafe ? shieldRemoveSymbol : shieldAddSymbol,
                    in: shieldRect,
                    isHovered: hoveredAction == .shield,
                    isDestructive: false
                )
                leftMostButton = shieldRect.minX
            }
            trailingRightEdge = leftMostButton - 8
        } else if row.isSelected {
            let badgeSize: CGFloat = 16
            let badgeRect = NSRect(
                x: row.frame.maxX - rowHorizontalBleed - badgeSize,
                y: round(row.frame.midY - badgeSize / 2),
                width: badgeSize,
                height: badgeSize
            )
            NSColor.controlAccentColor.setFill()
            NSBezierPath(ovalIn: badgeRect).fill()
            if let check = checkSymbol {
                let checkRect = NSRect(
                    x: round(badgeRect.midX - check.size.width / 2),
                    y: round(badgeRect.midY - check.size.height / 2),
                    width: check.size.width,
                    height: check.size.height
                )
                drawTintedSymbol(check, in: checkRect, color: .white)
            }

            let memAttrs = row.isSafe ? safeMemoryAttributes : memoryAttributes
            let memSize = (row.memoryText as NSString).size(withAttributes: memAttrs)
            let memX = badgeRect.minX - 8 - memSize.width
            (row.memoryText as NSString).draw(
                at: NSPoint(x: memX, y: round(row.frame.midY - memSize.height / 2)),
                withAttributes: memAttrs
            )
            trailingRightEdge = memX - 8
        } else {
            let memAttrs = row.isSafe ? safeMemoryAttributes : memoryAttributes
            let memSize = (row.memoryText as NSString).size(withAttributes: memAttrs)
            let memX = row.frame.maxX - rowHorizontalBleed - memSize.width
            (row.memoryText as NSString).draw(
                at: NSPoint(x: memX, y: round(row.frame.midY - memSize.height / 2)),
                withAttributes: memAttrs
            )
            trailingRightEdge = memX - 8
        }

        let titleAttrs = row.isSafe ? safeNameAttributes : nameAttributes
        let nameWidth = max(trailingRightEdge - nameX, 20)
        let singleLineHeight = ("Ag" as NSString).size(withAttributes: titleAttrs).height
        (row.name as NSString).draw(
            in: NSRect(
                x: nameX,
                y: round(row.frame.midY - singleLineHeight / 2),
                width: nameWidth,
                height: singleLineHeight
            ),
            withAttributes: titleAttrs
        )
    }

    private func drawInlineActionButton(symbol: NSImage?, in rect: NSRect, isHovered: Bool, isDestructive: Bool) {
        let bgColor: NSColor
        let fgColor: NSColor
        if isDestructive {
            bgColor = isHovered
                ? NSColor.systemRed.withAlphaComponent(0.18)
                : NSColor.labelColor.withAlphaComponent(0.06)
            fgColor = isHovered ? NSColor.systemRed : NSColor.secondaryLabelColor
        } else {
            bgColor = isHovered
                ? NSColor.labelColor.withAlphaComponent(0.13)
                : NSColor.labelColor.withAlphaComponent(0.06)
            fgColor = isHovered ? NSColor.labelColor : NSColor.secondaryLabelColor
        }

        bgColor.setFill()
        NSBezierPath(roundedRect: rect, xRadius: 6, yRadius: 6).fill()

        guard let symbol else { return }
        let symbolRect = NSRect(
            x: round(rect.midX - symbol.size.width / 2),
            y: round(rect.midY - symbol.size.height / 2),
            width: symbol.size.width,
            height: symbol.size.height
        )
        drawTintedSymbol(symbol, in: symbolRect, color: fgColor)
    }

    private func drawTintedSymbol(_ symbol: NSImage, in rect: NSRect, color: NSColor) {
        guard let tinted = symbol.copy() as? NSImage else { return }
        tinted.isTemplate = false
        let rendered = NSImage(size: rect.size, flipped: true) { bounds in
            tinted.draw(in: bounds)
            color.setFill()
            bounds.fill(using: .sourceAtop)
            return true
        }
        rendered.draw(
            in: rect,
            from: .zero,
            operation: .sourceOver,
            fraction: 1,
            respectFlipped: true,
            hints: nil
        )
    }

    // MARK: - Hover & Mouse Interaction

    override func mouseMoved(with event: NSEvent) {
        updateHover(at: convert(event.locationInWindow, from: nil))
    }

    override func mouseExited(with event: NSEvent) {
        if hoveredRowIdx != nil || hoveredAction != nil || isCancelSelectionHovered {
            hoveredRowIdx = nil
            hoveredAction = nil
            isCancelSelectionHovered = false
            needsDisplay = true
        }
    }

    private func syncHoverWithCurrentMouse() {
        guard let window else { return }
        let screenPoint = NSEvent.mouseLocation
        let windowPoint = window.convertPoint(fromScreen: screenPoint)
        let localPoint = convert(windowPoint, from: nil)
        if bounds.contains(localPoint) {
            updateHover(at: localPoint)
        } else if hoveredRowIdx != nil || hoveredAction != nil || isCancelSelectionHovered {
            hoveredRowIdx = nil
            hoveredAction = nil
            isCancelSelectionHovered = false
        }
    }

    private func updateHover(at point: NSPoint) {
        let newCancelHovered = hasSelection && cancelSelectionRect().contains(point)
        let newRowIdx = rows.firstIndex { $0.frame.contains(point) }
        let newAction: InlineAction? = newRowIdx.flatMap { inlineAction(at: point, in: rows[$0]) }

        if newRowIdx != hoveredRowIdx
            || newAction != hoveredAction
            || newCancelHovered != isCancelSelectionHovered {
            hoveredRowIdx = newRowIdx
            hoveredAction = newAction
            isCancelSelectionHovered = newCancelHovered
            needsDisplay = true
        }
    }

    override func mouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)

        if hasSelection, cancelSelectionRect().contains(point) {
            clearSelection()
            return
        }

        if event.modifierFlags.contains(.control), toggleSafeZone(at: event.locationInWindow) {
            return
        }

        if let idx = rows.firstIndex(where: { $0.frame.contains(point) }),
           let action = inlineAction(at: point, in: rows[idx]) {
            switch action {
            case .quit:
                let pid = rows[idx].pid
                quittingPIDs.insert(pid)
                needsDisplay = true
                AppProcessTerminator.requestQuit(pid: pid)
            case .shield:
                if let bundleID = rows[idx].bundleIdentifier {
                    SafeAppPrefs.setBundleIDs(SafeAppPrefs.bundleIDs().symmetricDifference([bundleID]))
                    refresh()
                }
            }
            return
        }

        dragStartPoint = point
        dragStartIdx = rows.firstIndex { $0.frame.contains(point) }
        dragLastIdx = dragStartIdx
        dragDidMove = false
        dragDirection = 0
        if let start = dragStartIdx {
            dragTargetSelected = !rows[start].isSelected
        }
    }

    override func mouseDragged(with event: NSEvent) {
        guard let start = dragStartIdx, let startPoint = dragStartPoint else { return }
        let point = convert(event.locationInWindow, from: nil)
        let dx = point.x - startPoint.x
        let dy = point.y - startPoint.y
        if !dragDidMove, sqrt(dx * dx + dy * dy) < 3 { return }
        if !dragDidMove {
            dragDidMove = true
            rows[start].isSelected = dragTargetSelected
            anchorIdx = start
            hoveredAction = nil
            needsDisplay = true
            updateButtons()
        }
        guard let current = rows.firstIndex(where: { $0.frame.contains(point) }),
              let last = dragLastIdx, current != last else { return }
        let direction = current > last ? 1 : -1
        if dragDirection != 0, direction != dragDirection {
            dragTargetSelected.toggle()
        }
        dragDirection = direction
        for index in min(last, current)...max(last, current) {
            rows[index].isSelected = dragTargetSelected
        }
        dragLastIdx = current
        needsDisplay = true
        updateButtons()
    }

    override func mouseUp(with event: NSEvent) {
        defer {
            dragStartIdx = nil
            dragLastIdx = nil
            dragStartPoint = nil
            dragDidMove = false
            dragDirection = 0
        }

        guard let start = dragStartIdx, !dragDidMove else { return }
        if event.modifierFlags.contains(.shift), let anchor = anchorIdx {
            let target = !rows[start].isSelected
            for index in min(anchor, start)...max(anchor, start) {
                rows[index].isSelected = target
            }
        } else {
            rows[start].isSelected.toggle()
            anchorIdx = start
        }
        syncHoverWithCurrentMouse()
        needsDisplay = true
        updateButtons()
    }

    override func rightMouseDown(with event: NSEvent) {
        if toggleSafeZone(at: event.locationInWindow) { return }
        super.rightMouseDown(with: event)
    }

    private func toggleSafeZone(at location: NSPoint) -> Bool {
        let point = convert(location, from: nil)
        guard let index = rows.firstIndex(where: { $0.frame.contains(point) }),
              let bundleID = rows[index].bundleIdentifier else { return false }
        SafeAppPrefs.setBundleIDs(SafeAppPrefs.bundleIDs().symmetricDifference([bundleID]))
        refresh()
        return true
    }

    private func clearSelection() {
        for index in rows.indices {
            rows[index].isSelected = false
        }
        anchorIdx = nil
        isCancelSelectionHovered = false
        updateButtons()
        syncHoverWithCurrentMouse()
        needsDisplay = true
    }

    private var selectedRows: [Row] { rows.filter(\.isSelected) }
    private var hasSelection: Bool { rows.contains(where: \.isSelected) }

    private var canQuitSelected: Bool {
        let selected = selectedRows
        return !selected.isEmpty && !selected.contains(where: \.isSafe)
    }

    private var canClearWorkspace: Bool {
        rows.contains { !$0.isSafe }
            || !NSRunningApplication.runningApplications(withBundleIdentifier: AppListSection.finderBundleID).isEmpty
    }

    private func updateButtons() {
        let selected = selectedRows
        let inSelectionMode = !selected.isEmpty

        safeZoneButton.isHidden = !inSelectionMode
        quitButton.isHidden = !inSelectionMode
        quitAllButton.isHidden = inSelectionMode

        if inSelectionMode {
            let eligible = selected.filter { $0.bundleIdentifier != nil }
            if eligible.allSatisfy(\.isSafe) {
                safeZoneButton.title = "移出安全区"
            } else if eligible.allSatisfy({ !$0.isSafe }) {
                safeZoneButton.title = "移入安全区"
            } else {
                safeZoneButton.title = "切换安全区"
            }
            safeZoneButton.isEnabled = !eligible.isEmpty
            quitButton.title = "退出 (\(selected.count))"
            quitButton.isEnabled = canQuitSelected
        } else {
            quitAllButton.isEnabled = canClearWorkspace
            quitAllButton.title = canClearWorkspace ? "长按清空工作区" : "工作区已清空"
        }
    }

    @objc private func quitSelected() {
        guard canQuitSelected else { return }
        let pids = rows.lazy.filter(\.isSelected).map(\.pid)
        for pid in pids {
            quittingPIDs.insert(pid)
            AppProcessTerminator.requestQuit(pid: pid)
        }
        clearSelection()
    }

    @objc private func quitAllButtonPressed() {
        guard quitAllButton.consumeConfirmation(),
              RunningAppWindowCloser.requestAccessIfNeeded() else { return }

        let safeIDs = SafeAppPrefs.bundleIDs()
        let pids = Set(rows.lazy.filter { !$0.isSafe }.map(\.pid))
        for pid in pids {
            quittingPIDs.insert(pid)
            AppProcessTerminator.requestQuit(pid: pid)
        }
        needsDisplay = true
        RunningAppWindowCloser.closeAll(excludingBundleIDs: safeIDs, quittingPIDs: pids)
    }

    @objc private func toggleSelectedSafeZone() {
        let bundleIDs = Set(selectedRows.compactMap(\.bundleIdentifier))
        SafeAppPrefs.setBundleIDs(SafeAppPrefs.bundleIDs().symmetricDifference(bundleIDs))
        clearSelection()
        refresh()
    }
}
