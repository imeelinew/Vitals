import AppKit
import ApplicationServices
import Darwin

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

    static func runningPIDs() -> Set<pid_t> {
        Set(runningApplications().map(\.processIdentifier))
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

enum AppProcessTerminator {
    static func requestQuit(pid: pid_t) -> Bool {
        guard let app = NSRunningApplication(processIdentifier: pid),
              app.bundleIdentifier != AppListSection.finderBundleID else { return false }
        // A normal quit lets the application handle unsaved work or cancel quitting.
        return app.terminate()
    }
}

enum RunningAppWindowCloser {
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
