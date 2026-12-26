import AppKit

class PillActionButton: NSButton {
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

final class HoldDangerButton: PillActionButton {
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
                    // A queued mouse-up must win if the tracking loop was delayed.
                    guard NSEvent.pressedMouseButtons & 1 != 0 else {
                        wasCancelled = true
                        break
                    }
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
