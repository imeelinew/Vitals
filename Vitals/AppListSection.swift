import AppKit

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

final class AppListView: NSView {
    private enum InlineAction: Equatable {
        case shield
        case quit
    }

    private struct Row {
        var frame: NSRect
        let app: RunningAppInfo
        let icon: NSImage?
        let memoryText: String
        var pid: pid_t { app.pid }
        var bundleIdentifier: String? { app.bundleIdentifier }
        let isSafe: Bool
        var isSelected: Bool
        var opacity: CGFloat = 1
    }

    private var rows: [Row] = []
    private var departingRows: [Row] = []
    private var pendingQuits: [pid_t: TimeInterval] = [:]
    private var pressedQuitPID: pid_t?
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
    private let panelWidth: CGFloat = MenuPanelLayout.width
    private let margin: CGFloat = MenuPanelLayout.margin
    private var contentWidth: CGFloat { MenuPanelLayout.contentWidth }
    private let headerY: CGFloat = 8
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
        .foregroundColor: NSColor.secondaryLabelColor
    ]
    private let emptyStateAttributes: [NSAttributedString.Key: Any] = [
        .font: NSFont.systemFont(ofSize: 12, weight: .regular),
        .foregroundColor: NSColor.tertiaryLabelColor
    ]

    // Symbols
    private let quitSymbol = SymbolCache.image(named: "xmark", pointSize: 10.5, weight: .semibold)
    private let shieldAddSymbol = SymbolCache.image(named: "shield", pointSize: 11.5, weight: .medium)
    private let shieldRemoveSymbol = SymbolCache.image(named: "shield.slash", pointSize: 11.5, weight: .medium)
    private let selectedBadgeSymbol = NSImage(systemSymbolName: "checkmark.circle.fill", accessibilityDescription: nil)?
        .withSymbolConfiguration(
            NSImage.SymbolConfiguration(pointSize: 16, weight: .regular)
                .applying(.init(paletteColors: [.white, .controlAccentColor]))
        )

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

        let timer = Timer(timeInterval: 0.2, repeats: true) { [weak self] _ in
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
        let runningPIDs = AppListSection.runningPIDs()
        // terminate() acknowledges delivery only. A save prompt can delay or cancel it.
        let now = ProcessInfo.processInfo.systemUptime
        let count = pendingQuits.count
        pendingQuits = pendingQuits.filter { now < $0.value }
        if count != pendingQuits.count {
            syncHoverWithCurrentMouse()
            needsDisplay = true
        }
        guard runningPIDs != Set(rows.map(\.pid)) else { return }
        refresh(runningPIDs: runningPIDs)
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

    func refresh(runningPIDs: Set<pid_t>? = nil) {
        let previousRows = rows
        let previousHeader = safeHeaderFrame
        let previousHeaderOpacity = safeHeaderOpacity
        let previousHeight = frame.height
        listAnimationTimer?.invalidate()
        listAnimationTimer = nil
        // Keep survivors in the same slots relative to one another while the menu
        // is open. Exits alone need neither a process scan nor fresh icon rendering.
        let known = Set(rows.map(\.pid))
        let apps: [RunningAppInfo]
        if let runningPIDs, runningPIDs.isSubset(of: known) {
            apps = rows.filter { runningPIDs.contains($0.pid) }.map(\.app)
        } else {
            let snapshot = AppListSection.collectAll()
            let byPID = Dictionary(uniqueKeysWithValues: snapshot.map { ($0.pid, $0) })
            apps = rows.compactMap { byPID[$0.pid] } + snapshot.filter { !known.contains($0.pid) }
        }
        rebuildRows(from: apps)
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
        let removed = (previousRows + departingRows).filter {
            !targetPIDs.contains($0.pid) && $0.opacity > 0
        }
        let targetBottom = targets.last?.frame.maxY ?? (headerY + headerHeight + headerBottomGap + rowHeight)
        let previousBottom = previousHeight - (actionBarTopGap + actionBarHeight + bottomPadding)
        let initialEmptyOpacity = previousRows.contains { !$0.isSafe } ? 0 : emptyStateOpacity
        let startedAt = ProcessInfo.processInfo.systemUptime
        let fadeDuration = removed.isEmpty && !(previousHeader != nil && targetHeader == nil) ? 0.0 : 0.085
        let movementDuration = 0.18

        func render(fade: CGFloat, movement progress: CGFloat, in view: AppListView) {
            let selected = Set(view.selectedRows.map(\.pid))
            view.rows = targets.map { target in
                var row = target
                if let start = starts[target.pid] {
                    row.frame.origin.y = start.frame.minY + (target.frame.minY - start.frame.minY) * progress
                    row.opacity = start.opacity + (1 - start.opacity) * progress
                } else {
                    row.frame.origin.y += 6 * (1 - progress)
                    row.opacity = progress
                }
                row.isSelected = selected.contains(target.pid)
                return row
            }
            view.departingRows = fade >= 1 ? [] : removed.map { source in
                var row = source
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
            view.emptyStateOpacity = initialEmptyOpacity + (1 - initialEmptyOpacity) * progress
            view.layoutButtons(contentBottom: previousBottom + (targetBottom - previousBottom) * progress)
            view.syncHoverWithCurrentMouse()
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
        let icons = Dictionary(uniqueKeysWithValues: rows.map { ($0.pid, $0.icon) })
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
            appendRows(normal, isSafe: false, icons: icons, selectedPIDs: selectedPIDs, y: &y)
        } else if !safe.isEmpty {
            // Leave room for the quiet "工作区已清空" note above Safe Zone.
            y += rowHeight + rowSpacing
        }

        if !safe.isEmpty {
            y += sectionSpacing - rowSpacing
            safeHeaderFrame = NSRect(x: margin, y: y, width: contentWidth, height: sectionHeaderHeight)
            y += sectionHeaderHeight + 6
            appendRows(safe, isSafe: true, icons: icons, selectedPIDs: selectedPIDs, y: &y)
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

    private func appendRows(_ infos: [RunningAppInfo], isSafe: Bool, icons: [pid_t: NSImage?], selectedPIDs: Set<pid_t>, y: inout CGFloat) {
        for info in infos {
            rows.append(Row(
                frame: NSRect(
                    x: margin - rowHorizontalBleed,
                    y: y,
                    width: contentWidth + rowHorizontalBleed * 2,
                    height: rowHeight
                ),
                app: info,
                icon: icons[info.pid] ?? AppIcon.rendered(for: info.bundleURL),
                memoryText: info.memoryText,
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
        guard !hasSelection, listAnimationTimer == nil, pendingQuits[row.pid] == nil else { return nil }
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
            let title = "安全区" as NSString
            let titleSize = title.size(withAttributes: sectionHeaderAttributes)
            title.draw(
                at: NSPoint(x: frame.minX, y: round(frame.midY - titleSize.height / 2)),
                withAttributes: sectionHeaderAttributes
            )
            let dividerX = ceil(frame.minX + titleSize.width + 8)
            let dividerWidth = frame.maxX - dividerX
            if dividerWidth > 0 {
                NSColor.separatorColor.setFill()
                NSRect(x: dividerX, y: floor(frame.midY), width: dividerWidth, height: 1).fill()
            }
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
            let totalBytes = normalRows.reduce(UInt64(0)) { $0 &+ $1.app.memoryBytes }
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

        // NSImage drawing can reset the context alpha. Composite the whole row once.
        let alpha = row.opacity * (pendingQuits[row.pid] != nil ? 0.45 : 1)
        guard alpha > 0 else { return }
        let context = NSGraphicsContext.current?.cgContext
        if alpha < 1 {
            context?.setAlpha(alpha)
            context?.beginTransparencyLayer(auxiliaryInfo: nil)
        }
        defer { if alpha < 1 { context?.endTransparencyLayer() } }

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
        let showInlineActions = isHovered && !hasSelection && listAnimationTimer == nil && pendingQuits[row.pid] == nil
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
            let badgeSize = selectedBadgeSymbol?.size ?? NSSize(width: 16, height: 16)
            let badgeRect = NSRect(
                x: row.frame.maxX - rowHorizontalBleed - badgeSize.width,
                y: round(row.frame.midY - badgeSize.height / 2),
                width: badgeSize.width,
                height: badgeSize.height
            )
            selectedBadgeSymbol?.draw(
                in: badgeRect,
                from: .zero,
                operation: .sourceOver,
                fraction: 1,
                respectFlipped: true,
                hints: nil
            )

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
        (row.app.name as NSString).draw(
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
        let rendered = NSImage(size: rect.size, flipped: false) { bounds in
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
        pressedQuitPID = nil
        let point = convert(event.locationInWindow, from: nil)

        if hasSelection, cancelSelectionRect().contains(point) {
            clearSelection()
            return
        }

        // Ignore clicks aimed at a departing action instead of selecting its successor.
        guard listAnimationTimer == nil else { return }
        if event.modifierFlags.contains(.control), toggleSafeZone(at: event.locationInWindow) {
            return
        }

        if let idx = rows.firstIndex(where: { $0.frame.contains(point) }),
           let action = inlineAction(at: point, in: rows[idx]) {
            switch action {
            case .quit:
                pressedQuitPID = rows[idx].pid
            case .shield:
                if let bundleID = rows[idx].bundleIdentifier {
                    SafeAppPrefs.setBundleIDs(SafeAppPrefs.bundleIDs().symmetricDifference([bundleID]))
                    refresh()
                }
            }
            return
        }

        if rows.contains(where: { pendingQuits[$0.pid] != nil && $0.frame.contains(point) }) { return }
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

        if let pid = pressedQuitPID {
            pressedQuitPID = nil
            let point = convert(event.locationInWindow, from: nil)
            guard let row = rows.first(where: { $0.pid == pid }),
                  inlineAction(at: point, in: row) == .quit else { return }
            requestQuit(pid)
            return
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
        guard listAnimationTimer == nil, let index = rows.firstIndex(where: { $0.frame.contains(point) }),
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

    private func requestQuit(_ pid: pid_t) {
        guard pendingQuits[pid] == nil, AppProcessTerminator.requestQuit(pid: pid) else { return }
        pendingQuits[pid] = ProcessInfo.processInfo.systemUptime + 2
        needsDisplay = true
    }

    @objc private func quitSelected() {
        guard canQuitSelected else { return }
        let pids = selectedRows.map(\.pid)
        for pid in pids { requestQuit(pid) }
        clearSelection()
    }

    @objc private func quitAllButtonPressed() {
        guard quitAllButton.consumeConfirmation(),
              RunningAppWindowCloser.requestAccessIfNeeded() else { return }

        let safeIDs = SafeAppPrefs.bundleIDs()
        let pids = Set(rows.lazy.filter { !$0.isSafe }.map(\.pid))
        for pid in pids { requestQuit(pid) }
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
