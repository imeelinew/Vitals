import AppKit
import ApplicationServices

final class WindowController {
    // One record owns both tracking and animation; transient records leave on completion.
    private final class State {
        let pid: pid_t
        let application: AXUIElement
        let electron: Bool
        var placement: WindowPlacement = .centered
        var requested: CGRect
        var observed: CGRect
        var animation: Task<Void, Never>?
        var generation = 0

        init(_ application: NSRunningApplication, frame: CGRect) {
            pid = application.processIdentifier
            self.application = AXUIElementCreateApplication(pid)
            electron = WindowAnimator.isElectron(application)
            requested = frame
            observed = frame
        }

        func cancelAnimation() {
            generation &+= 1
            animation?.cancel()
            animation = nil
        }
    }

    private var windows: [AccessibleWindow: State] = [:]
    private let animator = WindowAnimator()

    deinit {
        for state in windows.values { state.animation?.cancel() }
    }

    func moveFocusedWindow(to placement: WindowPlacement) {
        guard let (application, window, frame, screen) = focusedWindow(), window.canResize else { return }

        let state = windows[window] ?? State(application, frame: frame)
        windows[window] = state
        state.placement = placement
        state.observed = frame
        animate(window, state: state, from: frame, to: placement.frame(in: screen.workArea))
    }

    func startResizingFocusedWindow(_ axis: WindowResize, speed: CGFloat,
                                   whileHeld: @escaping () -> Bool,
                                   completion: @escaping () -> Void) -> Task<Void, Never>? {
        guard let (application, window, frame, screen) = focusedWindow(), window.canResize,
              axis.frame(from: frame, in: screen.workArea, by: speed / 60) != nil else { return nil }
        remove(window)
        let animator = animator
        let pid = application.processIdentifier
        let accessibleApplication = AXUIElementCreateApplication(pid)
        return Task { @MainActor in
            await animator.resizeCentered(window, application: accessibleApplication, pid: pid,
                                          from: frame, on: screen, axis: axis, speed: speed, whileHeld: whileHeld)
            if !Task.isCancelled { completion() }
        }
    }

    func startMovingFocusedWindow(_ direction: WindowMovement,
                                  whileHeld: @escaping () -> Bool,
                                  completion: @escaping () -> Void) -> Task<Void, Never>? {
        guard let (application, window, frame, screen) = focusedWindow(), window.canMove,
              direction.frame(from: frame, in: screen.workArea) != nil else { return nil }
        // Resolve once per hold; the animator only validates the same focused window.
        remove(window)
        let animator = animator
        let pid = application.processIdentifier
        let accessibleApplication = AXUIElementCreateApplication(pid)
        return Task { @MainActor in
            await animator.shift(window, application: accessibleApplication, pid: pid,
                                 from: frame, on: screen, direction: direction, whileHeld: whileHeld)
            // A cancelled older direction must never clear a newer hold.
            if !Task.isCancelled { completion() }
        }
    }

    private func focusedWindow() -> (NSRunningApplication, AccessibleWindow, CGRect, ScreenArea)? {
        guard AXIsProcessTrusted(),
              let application = NSWorkspace.shared.frontmostApplication,
              application.processIdentifier != ProcessInfo.processInfo.processIdentifier,
              let window = AccessibleWindow.focused(in: AXUIElementCreateApplication(application.processIdentifier)),
              let frame = window.frame,
              let screen = ScreenArea.containing(frame, in: ScreenArea.current) else { return nil }
        return (application, window, frame, screen)
    }

    func adoptMaximizedWindows(of pid: pid_t? = nil) {
        guard AXIsProcessTrusted() else { return }
        let applications: [NSRunningApplication]
        if let pid {
            guard let application = NSRunningApplication(processIdentifier: pid) else { return }
            applications = [application]
        } else {
            applications = NSWorkspace.shared.runningApplications.filter {
                $0.activationPolicy == .regular && !$0.isTerminated
                    && $0.processIdentifier != ProcessInfo.processInfo.processIdentifier
            }
        }
        let screens = ScreenArea.current
        for application in applications {
            for window in AccessibleWindow.all(in: AXUIElementCreateApplication(application.processIdentifier)) {
                guard windows[window] == nil, window.isStandardUnminimized,
                      let frame = window.frame,
                      let screen = ScreenArea.containing(frame, in: screens),
                      frame.resemblesMaximized(in: screen), window.canResize else { continue }
                let state = State(application, frame: frame)
                state.placement = .maximize
                state.requested = screen.workArea
                windows[window] = state
                if !frame.aligns(with: screen.workArea) {
                    animate(window, state: state, from: frame, to: screen.workArea)
                }
            }
        }
    }

    @discardableResult
    func reconcileTrackedWindows(respectManualChanges: Bool = true) -> Bool {
        guard AXIsProcessTrusted() else {
            for state in windows.values { state.cancelAnimation() }
            windows.removeAll()
            return true
        }
        let screens = ScreenArea.current
        var settled = true
        for (window, state) in windows where state.placement.followsWorkArea {
            guard let frame = window.movableFrame,
                  let screen = ScreenArea.containing(frame, in: screens) else {
                remove(window)
                continue
            }
            let target = state.placement.frame(in: screen.workArea)
            let targetChanged = !target.matches(state.requested, tolerance: 1)
            if frame.aligns(with: target) {
                if targetChanged { state.cancelAnimation() }
                state.requested = target
                state.observed = frame
                continue
            }
            // A manually detached half must not snap back on the next Dock change.
            let detachedHalf = state.placement != .maximize && !frame.matches(target, tolerance: 8)
            if state.animation == nil, !frame.matches(state.observed, tolerance: 8),
               detachedHalf || (respectManualChanges && !targetChanged) {
                remove(window)
                continue
            }
            settled = false
            state.observed = frame
            if targetChanged || state.animation == nil {
                animate(window, state: state, from: frame, to: target)
            }
        }
        return settled
    }

    func removeWindows(of pid: pid_t) {
        for (window, state) in windows where state.pid == pid { remove(window) }
    }

    private func remove(_ window: AccessibleWindow) {
        windows.removeValue(forKey: window)?.cancelAnimation()
    }

    private func animate(_ window: AccessibleWindow, state: State, from start: CGRect, to target: CGRect) {
        state.cancelAnimation()
        state.requested = target
        let generation = state.generation
        let animator = animator
        state.animation = Task { @MainActor [weak self, weak state] in
            guard let state else { return }
            await animator.move(window, application: state.application, pid: state.pid,
                                from: start, to: target, electron: state.electron, fillsHeight: state.placement.followsWorkArea)
            guard !Task.isCancelled, state.generation == generation, let self else { return }
            state.animation = nil
            // A minimum width can make a half impossible. Don't keep retrying
            // it on every activation after the animator exhausted its retries.
            guard state.placement.followsWorkArea, let frame = window.frame,
                  state.placement == .maximize || frame.aligns(with: target) else {
                windows.removeValue(forKey: window)
                return
            }
            state.observed = frame
        }
    }
}
