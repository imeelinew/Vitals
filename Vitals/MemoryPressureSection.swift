import AppKit
import Darwin

enum MenuPanelLayout {
    static let width: CGFloat = 240
    static let margin: CGFloat = 14
    static var contentWidth: CGFloat { width - margin * 2 }
}

enum MemoryPressureLevel: Int32 {
    case normal = 1
    case warning = 2
    case critical = 4

    var label: String {
        switch self {
        case .normal: return "正常"
        case .warning: return "偏高"
        case .critical: return "紧张"
        }
    }

    var color: NSColor {
        switch self {
        case .normal: return .systemGreen
        case .warning: return .systemOrange
        case .critical: return .systemRed
        }
    }
}

struct MemoryPressureReading: Equatable {
    let percent: Int
    let level: MemoryPressureLevel
}

struct SystemMemorySnapshot {
    let pressurePercent: Int
    let level: MemoryPressureLevel
    let usedBytes: UInt64
    let totalBytes: UInt64
    let swapUsedBytes: UInt64
    let pageInsPerSecond: Int?
    let pageOutsPerSecond: Int?

    var usedOverTotalText: String {
        let usedGB = Double(usedBytes) / 1_073_741_824
        let totalGB = Double(totalBytes) / 1_073_741_824
        let roundedTotal = totalGB.rounded()
        let totalText = abs(totalGB - roundedTotal) < 0.05
            ? String(format: "%.0f", roundedTotal)
            : String(format: "%.1f", totalGB)
        return String(format: "%.1f / %@ GB", usedGB, totalText)
    }

    var swapText: String {
        let bytes = Double(swapUsedBytes)
        let gib = bytes / 1_073_741_824
        if gib >= 1 {
            return String(format: "%.2f GB", gib)
        }
        let mib = bytes / 1_048_576
        if mib >= 1 {
            return String(format: "%.0f MB", mib)
        }
        return "0 MB"
    }

    var pageInsText: String {
        guard let rate = pageInsPerSecond else { return "—" }
        return "\(rate) /秒"
    }

    var pageOutsText: String {
        guard let rate = pageOutsPerSecond else { return "—" }
        return "\(rate) /秒"
    }
}

final class MemoryPressureSampler {
    private struct PageSample {
        let timestamp: TimeInterval
        let pageins: UInt64
        let pageouts: UInt64
    }

    private let host = mach_host_self()
    private let pageSize = UInt64(vm_kernel_page_size)
    private let totalBytes = ProcessInfo.processInfo.physicalMemory
    private var previousSample: PageSample?

    func sample() -> SystemMemorySnapshot {
        let vmStats = readVMStatistics()
        let usedBytes = computeUsedBytes(from: vmStats)
        let pressurePercent = readKernelPressurePercent(fallbackUsedBytes: usedBytes)
        let level = readKernelPressureLevel()
        let swapUsedBytes = readSwapUsedBytes()

        let now = ProcessInfo.processInfo.systemUptime
        var pageInsPerSecond: Int?
        var pageOutsPerSecond: Int?

        if let vmStats {
            let currentIn = UInt64(vmStats.pageins)
            let currentOut = UInt64(vmStats.pageouts)
            if let prev = previousSample {
                let dt = now - prev.timestamp
                if dt > 0.05 {
                    let deltaIn = currentIn >= prev.pageins ? currentIn - prev.pageins : 0
                    let deltaOut = currentOut >= prev.pageouts ? currentOut - prev.pageouts : 0
                    pageInsPerSecond = Int((Double(deltaIn) / dt).rounded())
                    pageOutsPerSecond = Int((Double(deltaOut) / dt).rounded())
                }
            }
            previousSample = PageSample(timestamp: now, pageins: currentIn, pageouts: currentOut)
        }

        return SystemMemorySnapshot(
            pressurePercent: pressurePercent,
            level: level,
            usedBytes: usedBytes,
            totalBytes: totalBytes,
            swapUsedBytes: swapUsedBytes,
            pageInsPerSecond: pageInsPerSecond,
            pageOutsPerSecond: pageOutsPerSecond
        )
    }

    private func readVMStatistics() -> vm_statistics64? {
        var info = vm_statistics64()
        var count = mach_msg_type_number_t(MemoryLayout<vm_statistics64>.size / MemoryLayout<integer_t>.size)
        let kr = withUnsafeMutablePointer(to: &info) { ptr -> kern_return_t in
            ptr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { intPtr in
                host_statistics64(host, HOST_VM_INFO64, intPtr, &count)
            }
        }
        return kr == KERN_SUCCESS ? info : nil
    }

    private func computeUsedBytes(from info: vm_statistics64?) -> UInt64 {
        guard let info else { return 0 }
        let internalPages = UInt64(info.internal_page_count)
        let purgeablePages = UInt64(info.purgeable_count)
        let appPages = internalPages > purgeablePages ? internalPages - purgeablePages : 0
        let wiredPages = UInt64(info.wire_count)
        let compressedPages = UInt64(info.compressor_page_count)
        return (appPages &+ wiredPages &+ compressedPages) &* pageSize
    }

    static func readCompactPressure() -> MemoryPressureReading {
        MemoryPressureReading(
            percent: readKernelPressurePercent() ?? 0,
            level: readKernelPressureLevel()
        )
    }

    static func readKernelPressurePercent() -> Int? {
        var freeLevel: Int32 = -1
        var size = MemoryLayout<Int32>.size
        guard sysctlbyname("kern.memorystatus_level", &freeLevel, &size, nil, 0) == 0,
              freeLevel >= 0, freeLevel <= 100 else {
            return nil
        }
        return 100 - Int(freeLevel)
    }

    static func readKernelPressureLevel() -> MemoryPressureLevel {
        var rawLevel: Int32 = 1
        var size = MemoryLayout<Int32>.size
        guard sysctlbyname("kern.memorystatus_vm_pressure_level", &rawLevel, &size, nil, 0) == 0 else {
            return .normal
        }
        return MemoryPressureLevel(rawValue: rawLevel) ?? .normal
    }

    private func readKernelPressurePercent(fallbackUsedBytes: UInt64) -> Int {
        if let percent = Self.readKernelPressurePercent() {
            return percent
        }
        guard totalBytes > 0 else { return 0 }
        let fallback = Int((Double(fallbackUsedBytes) / Double(totalBytes) * 100).rounded())
        return min(max(fallback, 0), 100)
    }

    private func readKernelPressureLevel() -> MemoryPressureLevel {
        Self.readKernelPressureLevel()
    }

    private func readSwapUsedBytes() -> UInt64 {
        var swap = xsw_usage()
        var size = MemoryLayout<xsw_usage>.size
        guard sysctlbyname("vm.swapusage", &swap, &size, nil, 0) == 0 else { return 0 }
        return swap.xsu_used
    }
}

final class MemoryPressureView: NSView {
    private let sampler = MemoryPressureSampler()
    private var snapshot: SystemMemorySnapshot
    private var displayedProgress: CGFloat
    private var targetProgress: CGFloat
    private var refreshTimer: Timer?
    private var animationTimer: Timer?

    // Layout geometry
    private let panelWidth = MenuPanelLayout.width
    private let margin = MenuPanelLayout.margin
    private var contentWidth: CGFloat { MenuPanelLayout.contentWidth }
    private let headerY: CGFloat = 8
    private let headerHeight: CGFloat = 18
    private let headerBodyGap: CGFloat = 10
    private let ringSize: CGFloat = 68
    private let ringStrokeWidth: CGFloat = 6.5
    private let ringMetricsGap: CGFloat = 14
    private let metricRowCount: CGFloat = 4
    private let bottomPadding: CGFloat = 10

    private var totalHeight: CGFloat {
        headerY + headerHeight + headerBodyGap + ringSize + bottomPadding
    }

    // Typography
    private let titleAttributes: [NSAttributedString.Key: Any] = [
        .font: NSFont.systemFont(ofSize: 13, weight: .semibold),
        .foregroundColor: NSColor.labelColor
    ]
    private let ringPercentAttributes: [NSAttributedString.Key: Any] = [
        .font: NSFont.monospacedDigitSystemFont(ofSize: 15.5, weight: .semibold),
        .foregroundColor: NSColor.labelColor
    ]
    private let ringSubLabelAttributes: [NSAttributedString.Key: Any] = [
        .font: NSFont.systemFont(ofSize: 9.5, weight: .regular),
        .foregroundColor: NSColor.secondaryLabelColor
    ]
    private let metricLabelAttributes: [NSAttributedString.Key: Any] = [
        .font: NSFont.systemFont(ofSize: 11, weight: .regular),
        .foregroundColor: NSColor.secondaryLabelColor
    ]
    private let metricValueAttributes: [NSAttributedString.Key: Any] = [
        .font: NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .regular),
        .foregroundColor: NSColor.labelColor
    ]
    private let mutedMetricValueAttributes: [NSAttributedString.Key: Any] = [
        .font: NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .regular),
        .foregroundColor: NSColor.tertiaryLabelColor
    ]

    var onSnapshotUpdate: ((SystemMemorySnapshot) -> Void)?
    var currentSnapshot: SystemMemorySnapshot { snapshot }

    override var isFlipped: Bool { true }

    init() {
        let initial = sampler.sample()
        snapshot = initial
        let initialProgress = CGFloat(initial.pressurePercent) / 100
        displayedProgress = initialProgress
        targetProgress = initialProgress
        super.init(frame: NSRect(x: 0, y: 0, width: MenuPanelLayout.width, height: 114))
        setFrameSize(NSSize(width: panelWidth, height: totalHeight))
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        stopTimers()
        guard window != nil else { return }

        // First tick fires quickly (0.5s) to populate real page-in/out rates, then updates every 1s.
        scheduleNextRefresh(after: 0.5)
    }

    deinit {
        stopTimers()
    }

    func refresh() {
        updateSnapshot(animated: window?.isVisible == true)
    }

    private func scheduleNextRefresh(after interval: TimeInterval) {
        refreshTimer?.invalidate()
        let timer = Timer(timeInterval: interval, repeats: false) { [weak self] _ in
            guard let self, self.window != nil else { return }
            self.updateSnapshot(animated: true)
            self.scheduleNextRefresh(after: 1.0)
        }
        refreshTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    private func updateSnapshot(animated: Bool) {
        let next = sampler.sample()
        snapshot = next
        onSnapshotUpdate?(next)
        let nextProgress = CGFloat(next.pressurePercent) / 100

        if animated,
           abs(nextProgress - displayedProgress) > 0.002,
           !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            animateRing(to: nextProgress)
        } else {
            animationTimer?.invalidate()
            animationTimer = nil
            displayedProgress = nextProgress
            targetProgress = nextProgress
            needsDisplay = true
        }
    }

    private func animateRing(to target: CGFloat) {
        animationTimer?.invalidate()
        let start = displayedProgress
        targetProgress = target
        let startedAt = ProcessInfo.processInfo.systemUptime
        let duration: TimeInterval = 0.28

        let timer = Timer(timeInterval: 1.0 / 60.0, repeats: true) { [weak self] timer in
            guard let self else {
                timer.invalidate()
                return
            }
            let elapsed = ProcessInfo.processInfo.systemUptime - startedAt
            let t = min(max(elapsed / duration, 0), 1)
            let eased = CGFloat(1 - pow(1 - t, 3))
            self.displayedProgress = start + (target - start) * eased
            self.needsDisplay = true
            if t >= 1 {
                timer.invalidate()
                self.animationTimer = nil
                self.displayedProgress = target
            }
        }
        animationTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    private func stopTimers() {
        refreshTimer?.invalidate()
        refreshTimer = nil
        animationTimer?.invalidate()
        animationTimer = nil
    }

    // MARK: - Drawing

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        drawHeader()
        drawRing()
        drawMetrics()
    }

    private func drawHeader() {
        let title = "内存压力" as NSString
        let titleSize = title.size(withAttributes: titleAttributes)
        title.draw(
            at: NSPoint(x: margin, y: round(headerY + (headerHeight - titleSize.height) / 2)),
            withAttributes: titleAttributes
        )

        let badgeColor = snapshot.level.color
        let badgeAttrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 10.5, weight: .medium),
            .foregroundColor: badgeColor
        ]
        let badgeText = snapshot.level.label as NSString
        let textSize = badgeText.size(withAttributes: badgeAttrs)
        let horizontalPadding: CGFloat = 6
        let badgeHeight: CGFloat = 17
        let badgeWidth = ceil(textSize.width + horizontalPadding * 2)
        let badgeRect = NSRect(
            x: margin + contentWidth - badgeWidth,
            y: round(headerY + (headerHeight - badgeHeight) / 2),
            width: badgeWidth,
            height: badgeHeight
        )

        badgeColor.withAlphaComponent(0.13).setFill()
        NSBezierPath(roundedRect: badgeRect, xRadius: 5, yRadius: 5).fill()

        badgeText.draw(
            at: NSPoint(
                x: round(badgeRect.midX - textSize.width / 2),
                y: round(badgeRect.midY - textSize.height / 2)
            ),
            withAttributes: badgeAttrs
        )
    }

    private func drawRing() {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }

        let bodyY = headerY + headerHeight + headerBodyGap
        let ringRect = NSRect(x: margin, y: bodyY, width: ringSize, height: ringSize)
        let center = CGPoint(x: ringRect.midX, y: ringRect.midY)
        let radius = (ringSize - ringStrokeWidth) / 2

        ctx.saveGState()

        // Track circle
        ctx.setStrokeColor(NSColor.labelColor.withAlphaComponent(0.09).cgColor)
        ctx.setLineWidth(ringStrokeWidth)
        ctx.addArc(center: center, radius: radius, startAngle: 0, endAngle: .pi * 2, clockwise: false)
        ctx.strokePath()

        // Progress arc (starts at 12 o'clock, sweeps clockwise in flipped coordinates)
        let clamped = min(max(displayedProgress, 0), 1)
        if clamped > 0 {
            let startAngle = -CGFloat.pi / 2
            let endAngle = startAngle + CGFloat.pi * 2 * clamped
            ctx.setStrokeColor(snapshot.level.color.cgColor)
            ctx.setLineWidth(ringStrokeWidth)
            ctx.setLineCap(.round)
            ctx.addArc(center: center, radius: radius, startAngle: startAngle, endAngle: endAngle, clockwise: false)
            ctx.strokePath()
        }

        ctx.restoreGState()

        // Center percentage + label
        let percentText = "\(snapshot.pressurePercent)%" as NSString
        let subText = "压力" as NSString
        let percentSize = percentText.size(withAttributes: ringPercentAttributes)
        let subSize = subText.size(withAttributes: ringSubLabelAttributes)
        let verticalGap: CGFloat = 0
        let combinedHeight = percentSize.height + verticalGap + subSize.height
        let startY = round(center.y - combinedHeight / 2)

        percentText.draw(
            at: NSPoint(x: round(center.x - percentSize.width / 2), y: startY),
            withAttributes: ringPercentAttributes
        )
        subText.draw(
            at: NSPoint(x: round(center.x - subSize.width / 2), y: startY + percentSize.height + verticalGap),
            withAttributes: ringSubLabelAttributes
        )
    }

    private func drawMetrics() {
        let bodyY = headerY + headerHeight + headerBodyGap
        let metricsX = margin + ringSize + ringMetricsGap
        let rightEdge = margin + contentWidth
        let rowHeight = ringSize / metricRowCount

        let items: [(String, String, Bool)] = [
            ("已用", snapshot.usedOverTotalText, false),
            ("交换", snapshot.swapText, snapshot.swapUsedBytes == 0),
            ("换入", snapshot.pageInsText, snapshot.pageInsPerSecond == nil),
            ("换出", snapshot.pageOutsText, snapshot.pageOutsPerSecond == nil)
        ]

        for (index, item) in items.enumerated() {
            let rowTop = bodyY + CGFloat(index) * rowHeight
            let label = item.0 as NSString
            let value = item.1 as NSString
            let valueAttrs = item.2 ? mutedMetricValueAttributes : metricValueAttributes

            let labelSize = label.size(withAttributes: metricLabelAttributes)
            let valueSize = value.size(withAttributes: valueAttrs)

            label.draw(
                at: NSPoint(x: metricsX, y: round(rowTop + (rowHeight - labelSize.height) / 2)),
                withAttributes: metricLabelAttributes
            )
            value.draw(
                at: NSPoint(x: rightEdge - valueSize.width, y: round(rowTop + (rowHeight - valueSize.height) / 2)),
                withAttributes: valueAttrs
            )
        }
    }
}
