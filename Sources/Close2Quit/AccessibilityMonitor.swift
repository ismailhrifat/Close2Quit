import AppKit
import Foundation
import IOKit

@MainActor
final class AccessibilityMonitor {
    private struct ObservedApplication {
        let app: NSRunningApplication
        let axApplication: AXUIElement
        let observer: AXObserver
        var watchedWindowHashes: Set<Int> = []
        var lastNormalWindowCount: Int = 0
        /// The normal windows seen at the last refresh that found any. Used to tell
        /// a window that was really closed (its element dies) from one that only
        /// left the current Space, e.g. when another app goes full screen.
        var knownWindows: [AXUIElement] = []
        var refreshWorkItem: DispatchWorkItem?
        var terminateWorkItem: DispatchWorkItem?
    }

    private var settings: AppSettings = .default
    private var permissionGranted = false
    private var observedApplications: [pid_t: ObservedApplication] = [:]
    private let ownBundleID = Bundle.main.bundleIdentifier
    private var sleepSuppressionActive = false
    private var wakeRefreshWorkItem: DispatchWorkItem?
    private var idleRecoveryWorkItem: DispatchWorkItem?
    private let wakeRefreshDelay: TimeInterval = 8
    private let terminationGracePeriod: TimeInterval = 1.5
    private let idleSuppressionThreshold: TimeInterval = 30
    private let idleRecoveryDelay: TimeInterval = 5
    private let pollInterval: TimeInterval = 1.5
    private var pollTimer: Timer?
    private var lastSpaceChange: Date = .distantPast
    private let spaceChangeGracePeriod: TimeInterval = 3

    init() {
        let center = NSWorkspace.shared.notificationCenter
        center.addObserver(
            self,
            selector: #selector(applicationLaunched(_:)),
            name: NSWorkspace.didLaunchApplicationNotification,
            object: nil
        )
        center.addObserver(
            self,
            selector: #selector(applicationTerminated(_:)),
            name: NSWorkspace.didTerminateApplicationNotification,
            object: nil
        )
        center.addObserver(
            self,
            selector: #selector(workspaceWillSleep(_:)),
            name: NSWorkspace.willSleepNotification,
            object: nil
        )
        center.addObserver(
            self,
            selector: #selector(workspaceDidWake(_:)),
            name: NSWorkspace.didWakeNotification,
            object: nil
        )
        center.addObserver(
            self,
            selector: #selector(workspaceWillSleep(_:)),
            name: NSWorkspace.screensDidSleepNotification,
            object: nil
        )
        center.addObserver(
            self,
            selector: #selector(workspaceDidWake(_:)),
            name: NSWorkspace.screensDidWakeNotification,
            object: nil
        )

        let distributedCenter = DistributedNotificationCenter.default()
        distributedCenter.addObserver(
            self,
            selector: #selector(workspaceWillSleep(_:)),
            name: Notification.Name("com.apple.screenIsLocked"),
            object: nil
        )
        distributedCenter.addObserver(
            self,
            selector: #selector(workspaceDidWake(_:)),
            name: Notification.Name("com.apple.screenIsUnlocked"),
            object: nil
        )
        distributedCenter.addObserver(
            self,
            selector: #selector(workspaceWillSleep(_:)),
            name: Notification.Name("com.apple.screensaver.didstart"),
            object: nil
        )
        distributedCenter.addObserver(
            self,
            selector: #selector(workspaceDidWake(_:)),
            name: Notification.Name("com.apple.screensaver.didstop"),
            object: nil
        )

        center.addObserver(
            self,
            selector: #selector(activeSpaceDidChange(_:)),
            name: NSWorkspace.activeSpaceDidChangeNotification,
            object: nil
        )
    }

    /// Switching Spaces (entering or leaving full screen, changing desktops) makes
    /// apps on other Spaces report zero windows. Drop any quit that is waiting and
    /// re-read every app once things settle, so the counts match the new Space.
    @objc private func activeSpaceDidChange(_ notification: Notification) {
        lastSpaceChange = Date()

        for pid in Array(observedApplications.keys) {
            guard var observed = observedApplications[pid] else {
                continue
            }
            cancelPendingTermination(for: pid, observed: &observed)
            scheduleRefresh(for: pid, delay: 0.5)
        }
    }

    /// Safety net: some apps (Electron/Chromium ones) post the window-destroyed
    /// notification before their Accessibility window list has caught up, so the
    /// one-shot refresh still sees the closed window and nothing ever re-checks.
    /// Re-check every app that is known to have windows on a slow timer.
    private func startPolling() {
        guard pollTimer == nil else { return }

        let timer = Timer(timeInterval: pollInterval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.pollObservedApplications()
            }
        }
        timer.tolerance = 0.5
        RunLoop.main.add(timer, forMode: .common)
        pollTimer = timer
    }

    private func pollObservedApplications() {
        guard permissionGranted, settings.isMonitoringEnabled, !isSleepSuppressed else {
            return
        }

        for (pid, observed) in observedApplications
        where observed.lastNormalWindowCount > 0 || !observed.knownWindows.isEmpty {
            if observed.refreshWorkItem == nil {
                scheduleRefresh(for: pid, delay: 0)
            }
        }
    }

    func update(settings: AppSettings, permissionGranted: Bool) {
        self.settings = settings
        self.permissionGranted = permissionGranted

        guard permissionGranted, settings.isMonitoringEnabled else {
            detachAll()
            return
        }

        refreshObservedApplications()
        startPolling()
    }

    @objc private func applicationLaunched(_ notification: Notification) {
        guard permissionGranted, settings.isMonitoringEnabled,
              let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else {
            return
        }

        attachIfNeeded(to: app)
    }

    @objc private func applicationTerminated(_ notification: Notification) {
        guard let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else {
            return
        }

        detach(app.processIdentifier)
    }

    @objc private func workspaceWillSleep(_ notification: Notification) {
        beginSleepSuppression()
    }

    @objc private func workspaceDidWake(_ notification: Notification) {
        guard permissionGranted, settings.isMonitoringEnabled else {
            endSleepSuppression()
            return
        }

        beginSleepSuppression()
        scheduleWakeRefresh()
    }

    private func refreshObservedApplications() {
        let runningApps = NSWorkspace.shared.runningApplications
        let eligiblePIDs = Set(runningApps.filter(isEligible).map(\.processIdentifier))

        for pid in observedApplications.keys where !eligiblePIDs.contains(pid) {
            detach(pid)
        }

        for app in runningApps where eligiblePIDs.contains(app.processIdentifier) {
            attachIfNeeded(to: app)
        }
    }

    private func attachIfNeeded(to app: NSRunningApplication) {
        guard isEligible(app) else {
            detach(app.processIdentifier)
            return
        }

        if observedApplications[app.processIdentifier] != nil {
            scheduleRefresh(for: app.processIdentifier)
            return
        }

        var observer: AXObserver?
        let callback: AXObserverCallback = { _, element, notification, refcon in
            guard let refcon else { return }
            let monitor = Unmanaged<AccessibilityMonitor>.fromOpaque(refcon).takeUnretainedValue()
            monitor.handle(notification: notification as String, element: element)
        }

        let error = AXObserverCreate(app.processIdentifier, callback, &observer)
        guard error == .success, let observer else {
            return
        }

        let axApplication = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(axApplication, 1.0)
        let refcon = UnsafeMutableRawPointer(Unmanaged.passUnretained(self).toOpaque())
        let applicationNotifications = [
            kAXWindowCreatedNotification as String,
            kAXMainWindowChangedNotification as String,
            kAXFocusedWindowChangedNotification as String,
        ]

        for notification in applicationNotifications {
            AXObserverAddNotification(observer, axApplication, notification as CFString, refcon)
        }

        CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .defaultMode)

        observedApplications[app.processIdentifier] = ObservedApplication(
            app: app,
            axApplication: axApplication,
            observer: observer,
            lastNormalWindowCount: normalWindowCount(for: axApplication),
            knownWindows: normalWindows(for: axApplication)
        )

        scheduleRefresh(for: app.processIdentifier, delay: 0)
    }

    private func detachAll() {
        for pid in Array(observedApplications.keys) {
            detach(pid)
        }
    }

    private func detach(_ pid: pid_t) {
        guard let observed = observedApplications.removeValue(forKey: pid) else {
            return
        }

        observed.refreshWorkItem?.cancel()
        observed.terminateWorkItem?.cancel()
        CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observed.observer), .defaultMode)
    }

    private func isEligible(_ app: NSRunningApplication) -> Bool {
        guard !app.isTerminated,
              app.activationPolicy == .regular,
              settings.shouldMonitor(app, ownBundleID: ownBundleID) else {
            return false
        }

        return true
    }

    private func handle(notification: String, element: AXUIElement) {
        var pid: pid_t = 0
        AXUIElementGetPid(element, &pid)

        guard observedApplications[pid] != nil else {
            return
        }

        if notification == kAXUIElementDestroyedNotification as String {
            scheduleRefresh(for: pid, delay: 0)
            return
        }

        scheduleRefresh(for: pid)
    }

    private func scheduleRefresh(for pid: pid_t, delay: TimeInterval = 0.25) {
        guard var observed = observedApplications[pid] else {
            return
        }

        observed.refreshWorkItem?.cancel()

        let workItem = DispatchWorkItem { [weak self] in
            self?.refreshWindowState(for: pid)
        }

        observed.refreshWorkItem = workItem
        observedApplications[pid] = observed
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: workItem)
    }

    private func refreshWindowState(for pid: pid_t) {
        guard var observed = observedApplications[pid] else {
            return
        }

        if isSleepSuppressed {
            cancelPendingTermination(for: pid, observed: &observed)
            observed.refreshWorkItem = nil
            observedApplications[pid] = observed
            return
        }

        guard isEligible(observed.app) else {
            detach(pid)
            return
        }

        if observed.app.isHidden {
            cancelPendingTermination(for: pid, observed: &observed)
            observed.refreshWorkItem = nil
            observedApplications[pid] = observed
            return
        }

        refreshDestroyedWindowNotifications(for: &observed)

        let windows = normalWindows(for: observed.axApplication)
        let newCount = windows.count
        let previousCount = observed.lastNormalWindowCount
        observed.lastNormalWindowCount = newCount
        observed.refreshWorkItem = nil

        if newCount > 0 {
            observed.knownWindows = windows
            cancelPendingTermination(for: pid, observed: &observed)
        } else if previousCount >= 1, newCount == 0 {
            if windowsLeftCurrentSpace(observed) {
                cancelPendingTermination(for: pid, observed: &observed)
            } else {
                observed.knownWindows = []
                scheduleTerminationCheck(for: pid, observed: &observed)
            }
        }

        observedApplications[pid] = observed
    }

    private var isSleepSuppressed: Bool {
        sleepSuppressionActive
    }

    private func beginSleepSuppression() {
        sleepSuppressionActive = true
        wakeRefreshWorkItem?.cancel()
        wakeRefreshWorkItem = nil
        idleRecoveryWorkItem?.cancel()
        idleRecoveryWorkItem = nil

        for pid in observedApplications.keys {
            guard var observed = observedApplications[pid] else {
                continue
            }

            observed.refreshWorkItem?.cancel()
            observed.refreshWorkItem = nil
            observed.terminateWorkItem?.cancel()
            observed.terminateWorkItem = nil
            observedApplications[pid] = observed
        }
    }

    private func scheduleWakeRefresh() {
        wakeRefreshWorkItem?.cancel()

        let workItem = DispatchWorkItem { [weak self] in
            self?.refreshWindowBaselinesAfterWake()
        }

        wakeRefreshWorkItem = workItem
        DispatchQueue.main.asyncAfter(deadline: .now() + wakeRefreshDelay, execute: workItem)
    }

    private func refreshWindowBaselinesAfterWake() {
        wakeRefreshWorkItem = nil

        guard permissionGranted, settings.isMonitoringEnabled else {
            endSleepSuppression()
            return
        }

        refreshObservedApplications()

        for pid in observedApplications.keys {
            guard var observed = observedApplications[pid] else {
                continue
            }

            refreshDestroyedWindowNotifications(for: &observed)
            let windows = normalWindows(for: observed.axApplication)
            observed.lastNormalWindowCount = windows.count
            if !windows.isEmpty {
                observed.knownWindows = windows
            }
            observed.refreshWorkItem = nil
            observed.terminateWorkItem?.cancel()
            observed.terminateWorkItem = nil
            observedApplications[pid] = observed
        }

        endSleepSuppression()
    }

    private func endSleepSuppression() {
        sleepSuppressionActive = false
        idleRecoveryWorkItem?.cancel()
        idleRecoveryWorkItem = nil
    }

    private func scheduleTerminationCheck(for pid: pid_t, observed: inout ObservedApplication) {
        observed.terminateWorkItem?.cancel()

        let workItem = DispatchWorkItem { [weak self] in
            self?.performTerminationCheck(for: pid)
        }

        observed.terminateWorkItem = workItem
        DispatchQueue.main.asyncAfter(deadline: .now() + terminationGracePeriod, execute: workItem)
    }

    private func cancelPendingTermination(for pid: pid_t, observed: inout ObservedApplication) {
        observed.terminateWorkItem?.cancel()
        observed.terminateWorkItem = nil
        observedApplications[pid] = observed
    }

    private func performTerminationCheck(for pid: pid_t) {
        guard var observed = observedApplications[pid] else {
            return
        }

        observed.terminateWorkItem = nil

        guard !isSleepSuppressed,
              isEligible(observed.app),
              !observed.app.isHidden else {
            observedApplications[pid] = observed
            return
        }

        let windows = normalWindows(for: observed.axApplication)
        let currentCount = windows.count
        observed.lastNormalWindowCount = currentCount
        if currentCount > 0 {
            observed.knownWindows = windows
        }
        observedApplications[pid] = observed

        // A Space switch that started during the grace period also hides windows.
        if currentCount == 0, Date().timeIntervalSince(lastSpaceChange) < spaceChangeGracePeriod {
            return
        }

        if currentCount == 0 {
            if isSystemIdleSuppressed {
                beginSleepSuppression()
                scheduleIdleRecoveryRefresh()
                return
            }

            observed.app.terminate()
        }
    }

    private var isSystemIdleSuppressed: Bool {
        guard let idleTime = systemIdleTime() else {
            return false
        }

        return idleTime >= idleSuppressionThreshold
    }

    private func scheduleIdleRecoveryRefresh() {
        idleRecoveryWorkItem?.cancel()

        let workItem = DispatchWorkItem { [weak self] in
            self?.refreshWindowBaselinesAfterIdle()
        }

        idleRecoveryWorkItem = workItem
        DispatchQueue.main.asyncAfter(deadline: .now() + idleRecoveryDelay, execute: workItem)
    }

    private func refreshWindowBaselinesAfterIdle() {
        idleRecoveryWorkItem = nil

        if isSystemIdleSuppressed {
            scheduleIdleRecoveryRefresh()
            return
        }

        refreshWindowBaselinesAfterWake()
    }

    private func refreshDestroyedWindowNotifications(for observed: inout ObservedApplication) {
        let refcon = UnsafeMutableRawPointer(Unmanaged.passUnretained(self).toOpaque())

        for window in copyWindows(from: observed.axApplication) {
            let hash = Int(CFHash(window))
            if observed.watchedWindowHashes.contains(hash) {
                continue
            }

            let result = AXObserverAddNotification(
                observed.observer,
                window,
                kAXUIElementDestroyedNotification as CFString,
                refcon
            )

            if result == .success || result == .notificationAlreadyRegistered {
                observed.watchedWindowHashes.insert(hash)
            }
        }
    }

    private func normalWindowCount(for application: AXUIElement) -> Int {
        normalWindows(for: application).count
    }

    private func normalWindows(for application: AXUIElement) -> [AXUIElement] {
        copyWindows(from: application).filter(isNormalWindow(_:))
    }

    /// True when the app's windows still exist but are no longer on a Space being
    /// shown, so the app must not be quit. A closed window's element is dead
    /// (kAXErrorInvalidUIElement); a window on another Space stays alive.
    private func windowsLeftCurrentSpace(_ observed: ObservedApplication) -> Bool {
        let alive = observed.knownWindows.filter(isElementAlive(_:))
        guard !alive.isEmpty else {
            return false
        }

        if Date().timeIntervalSince(lastSpaceChange) < spaceChangeGracePeriod {
            return true
        }

        // Without a recent Space switch, a live window can also be one the app
        // only hid on close. Ask the window server which Space it is on.
        guard let visibleSpaces = SpaceInspector.visibleSpaceIDs() else {
            return false
        }

        return alive.contains { window in
            guard let spaces = SpaceInspector.spaceIDs(of: window) else {
                return false
            }
            return !spaces.isEmpty && spaces.isDisjoint(with: visibleSpaces)
        }
    }

    private func isElementAlive(_ element: AXUIElement) -> Bool {
        var value: CFTypeRef?
        let result = AXUIElementCopyAttributeValue(element, kAXRoleAttribute as CFString, &value)
        return result != .invalidUIElement
    }

    private func copyWindows(from application: AXUIElement) -> [AXUIElement] {
        var value: CFTypeRef?
        let result = AXUIElementCopyAttributeValue(application, kAXWindowsAttribute as CFString, &value)

        guard result == .success,
              let windows = value as? [AXUIElement] else {
            return []
        }

        return windows
    }

    private func isNormalWindow(_ window: AXUIElement) -> Bool {
        guard attributeValue(window, attribute: kAXRoleAttribute as CFString) as? String == kAXWindowRole as String else {
            return false
        }

        if let subrole = attributeValue(window, attribute: kAXSubroleAttribute as CFString) as? String {
            let ignoredSubroles: Set<String> = [
                kAXDialogSubrole as String,
                kAXSystemDialogSubrole as String,
                kAXFloatingWindowSubrole as String,
                kAXSystemFloatingWindowSubrole as String,
                kAXUnknownSubrole as String,
                "AXSheet",
                "AXDrawer",
            ]

            if ignoredSubroles.contains(subrole) {
                return false
            }

            if subrole != kAXStandardWindowSubrole as String {
                return false
            }
        }

        if let isModal = attributeValue(window, attribute: kAXModalAttribute as CFString) as? Bool, isModal {
            return false
        }

        return true
    }

    private func attributeValue(_ element: AXUIElement, attribute: CFString) -> AnyObject? {
        var value: CFTypeRef?
        let result = AXUIElementCopyAttributeValue(element, attribute, &value)
        guard result == .success else {
            return nil
        }
        return value
    }

    private func systemIdleTime() -> TimeInterval? {
        var iterator: io_iterator_t = 0
        let result = IOServiceGetMatchingServices(
            kIOMainPortDefault,
            IOServiceMatching("IOHIDSystem"),
            &iterator
        )

        guard result == KERN_SUCCESS else {
            return nil
        }

        defer { IOObjectRelease(iterator) }

        let entry = IOIteratorNext(iterator)
        guard entry != 0 else {
            return nil
        }

        defer { IOObjectRelease(entry) }

        guard let idleTime = IORegistryEntryCreateCFProperty(
            entry,
            "HIDIdleTime" as CFString,
            kCFAllocatorDefault,
            0
        )?.takeRetainedValue() as? NSNumber else {
            return nil
        }

        return idleTime.doubleValue / 1_000_000_000
    }
}
