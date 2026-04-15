import AppKit
import Foundation

@MainActor
final class AccessibilityMonitor {
    private struct ObservedApplication {
        let app: NSRunningApplication
        let axApplication: AXUIElement
        let observer: AXObserver
        var watchedWindowHashes: Set<Int> = []
        var lastNormalWindowCount: Int = 0
        var refreshWorkItem: DispatchWorkItem?
    }

    private var settings: AppSettings = .default
    private var permissionGranted = false
    private var observedApplications: [pid_t: ObservedApplication] = [:]
    private let ownBundleID = Bundle.main.bundleIdentifier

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
    }

    func update(settings: AppSettings, permissionGranted: Bool) {
        self.settings = settings
        self.permissionGranted = permissionGranted

        guard permissionGranted, settings.isMonitoringEnabled else {
            detachAll()
            return
        }

        refreshObservedApplications()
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
        let refcon = UnsafeMutableRawPointer(Unmanaged.passUnretained(self).toOpaque())
        let applicationNotifications = [
            kAXWindowCreatedNotification as String,
            kAXMainWindowChangedNotification as String,
            kAXFocusedWindowChangedNotification as String,
            kAXApplicationHiddenNotification as String,
            kAXApplicationShownNotification as String,
        ]

        for notification in applicationNotifications {
            AXObserverAddNotification(observer, axApplication, notification as CFString, refcon)
        }

        CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .defaultMode)

        observedApplications[app.processIdentifier] = ObservedApplication(
            app: app,
            axApplication: axApplication,
            observer: observer,
            lastNormalWindowCount: normalWindowCount(for: axApplication)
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

        guard isEligible(observed.app) else {
            detach(pid)
            return
        }

        refreshDestroyedWindowNotifications(for: &observed)

        let newCount = normalWindowCount(for: observed.axApplication)
        let previousCount = observed.lastNormalWindowCount
        observed.lastNormalWindowCount = newCount
        observed.refreshWorkItem = nil
        observedApplications[pid] = observed

        if previousCount == 1, newCount == 0 {
            observed.app.terminate()
        }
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
        copyWindows(from: application)
            .filter(isNormalWindow(_:))
            .count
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
}
