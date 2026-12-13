import AppKit
import Combine
import CoreServices
import SwiftUI

@MainActor
final class AppController: NSObject, ObservableObject, NSApplicationDelegate, NSWindowDelegate {
    let settingsStore = SettingsStore()
    let accessibilityPermission = AccessibilityPermissionService()

    @Published private(set) var loginItemError: String?

    private let launchAtLoginService = LaunchAtLoginService()
    private let menuBarController = MenuBarController()
    private let accessibilityMonitor = AccessibilityMonitor()
    private var window: NSWindow?
    private var cancellables = Set<AnyCancellable>()
    private var permissionPollTimer: Timer?
    private var suppressAutomaticDashboardPresentation = false
    private var hasEvaluatedInitialPresentation = false
    // Holding an activity token stops macOS App Nap from throttling timers and
    // Accessibility callbacks while the app sits in the menu bar. Without it,
    // pending quits only run once the dashboard is brought to the front.
    private var backgroundActivity: NSObjectProtocol?

    func applicationWillFinishLaunching(_ notification: Notification) {
        suppressAutomaticDashboardPresentation = wasLaunchedAtLogin()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.appearance = NSAppearance(named: .darkAqua)
        NSApp.setActivationPolicy(.accessory)
        NSApp.disableRelaunchOnLogin()
        backgroundActivity = ProcessInfo.processInfo.beginActivity(
            options: [.userInitiatedAllowingIdleSystemSleep, .automaticTerminationDisabled, .suddenTerminationDisabled],
            reason: "Monitor application windows for close events"
        )
        configureBindings()
        reconcileLaunchAtLoginState()
        accessibilityPermission.refresh()
        refreshMonitoring()
        refreshActivationPolicy()

        DispatchQueue.main.async { [weak self] in
            self?.evaluateInitialPresentation()
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    func applicationShouldSaveApplicationState(_ app: NSApplication) -> Bool {
        false
    }

    func applicationShouldRestoreApplicationState(_ app: NSApplication) -> Bool {
        false
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        accessibilityPermission.refresh()
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        presentDashboardFromUserAction()
        return true
    }

    func windowWillClose(_ notification: Notification) {
        window = nil
        DispatchQueue.main.async { [weak self] in
            self?.refreshActivationPolicy()
        }
    }

    func showDashboard() {
        if window == nil {
            let rootView = DashboardView(
                controller: self,
                settingsStore: settingsStore,
                accessibilityPermission: accessibilityPermission
            )
            let hostingController = NSHostingController(rootView: rootView)

            let newWindow = NSWindow(contentViewController: hostingController)
            newWindow.delegate = self
            newWindow.title = "Close2Quit"
            newWindow.appearance = NSAppearance(named: .darkAqua)
            let initialSize = dashboardWindowSize()
            newWindow.setContentSize(initialSize)
            newWindow.minSize = initialSize
            newWindow.center()
            newWindow.isReleasedWhenClosed = false
            newWindow.titleVisibility = .visible
            newWindow.titlebarAppearsTransparent = false
            newWindow.toolbarStyle = .automatic
            newWindow.backgroundColor = .windowBackgroundColor
            newWindow.isMovableByWindowBackground = false
            newWindow.isRestorable = false
            window = newWindow
        }

        updateWindowSize(animated: false)
        refreshActivationPolicy()
        window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    func toggleMonitoring() {
        settingsStore.setMonitoringEnabled(!settingsStore.settings.isMonitoringEnabled)
    }

    func setMonitoringEnabled(_ isEnabled: Bool) {
        settingsStore.setMonitoringEnabled(isEnabled)

        guard !isEnabled else {
            return
        }

        if settingsStore.settings.showInMenuBar {
            settingsStore.setShowInMenuBar(false)
        }

        window?.close()
        NSApp.terminate(nil)
    }

    func setShowInMenuBar(_ isEnabled: Bool) {
        settingsStore.setShowInMenuBar(isEnabled)
    }

    func setRuleMode(_ ruleMode: RuleMode) {
        settingsStore.setRuleMode(ruleMode)
    }

    func addApplications() {
        let apps = AppPicker.pickApplications()
        settingsStore.addApps(apps)
    }

    func removeApplication(_ app: MonitoredApp) {
        settingsStore.removeApp(app)
    }

    func openAccessibilitySettings() {
        accessibilityPermission.openSettings()
    }

    func refreshAccessibilityPermission(prompt: Bool) {
        accessibilityPermission.refresh(prompt: prompt)

        if prompt, !accessibilityPermission.isTrusted {
            startPermissionPolling()
        }
    }

    func setOpenAtLogin(_ isEnabled: Bool) {
        do {
            try launchAtLoginService.setEnabled(isEnabled)
            loginItemError = nil
            settingsStore.setOpenAtLogin(isEnabled)
            refreshMenuBar()
        } catch {
            loginItemError = error.localizedDescription
            reconcileLaunchAtLoginState()
        }
    }

    private func configureBindings() {
        settingsStore.$settings
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                self?.refreshMonitoring()
                self?.refreshMenuBar()
            }
            .store(in: &cancellables)

        accessibilityPermission.$isTrusted
            .receive(on: RunLoop.main)
            .sink { [weak self] isTrusted in
                guard let self else { return }

                if isTrusted {
                    self.stopPermissionPolling()
                }

                self.updateWindowSize(animated: true)
                self.refreshMonitoring()
            }
            .store(in: &cancellables)
    }

    private func reconcileLaunchAtLoginState() {
        let systemValue = launchAtLoginService.isEnabled()
        if settingsStore.settings.openAtLogin != systemValue {
            settingsStore.setOpenAtLogin(systemValue)
        }
    }

    private func refreshMonitoring() {
        accessibilityMonitor.update(
            settings: settingsStore.settings,
            permissionGranted: accessibilityPermission.isTrusted
        )
    }

    private func refreshMenuBar() {
        let state = MenuBarState(
            isMonitoringEnabled: settingsStore.settings.isMonitoringEnabled,
            openAtLogin: settingsStore.settings.openAtLogin,
            showInMenuBar: settingsStore.settings.showInMenuBar
        )

        menuBarController.setVisible(
            settingsStore.settings.showInMenuBar,
            state: state,
            actions: MenuActions(
                toggleMonitoring: { [weak self] in
                    self?.toggleMonitoring()
                },
                toggleOpenAtLogin: { [weak self] in
                    guard let self else { return }
                    self.setOpenAtLogin(!self.settingsStore.settings.openAtLogin)
                },
                toggleShowInMenuBar: { [weak self] in
                    guard let self else { return }
                    self.setShowInMenuBar(!self.settingsStore.settings.showInMenuBar)
                },
                openDashboard: { [weak self] in
                    self?.presentDashboardFromUserAction()
                }
            )
        )
    }

    private func startPermissionPolling() {
        guard permissionPollTimer == nil else {
            return
        }

        permissionPollTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            guard let self else { return }
            Task { @MainActor in
                self.accessibilityPermission.refresh()
            }
        }
    }

    private func stopPermissionPolling() {
        permissionPollTimer?.invalidate()
        permissionPollTimer = nil
    }

    private func dashboardWindowSize() -> NSSize {
        if accessibilityPermission.isTrusted {
            return NSSize(width: 400, height: 420)
        } else {
            return NSSize(width: 400, height: 200)
        }
    }

    private func updateWindowSize(animated: Bool) {
        guard let window else {
            return
        }

        let size = dashboardWindowSize()
        window.minSize = size

        let frame = window.frameRect(forContentRect: NSRect(origin: .zero, size: size))
        var updatedFrame = window.frame
        updatedFrame.origin.y += updatedFrame.height - frame.height
        updatedFrame.size = frame.size

        window.setFrame(updatedFrame, display: true, animate: animated)
    }

    private func wasLaunchedAtLogin() -> Bool {
        guard let event = NSAppleEventManager.shared().currentAppleEvent else {
            return false
        }

        return event.paramDescriptor(forKeyword: AEKeyword(keyAELaunchedAsLogInItem)) != nil
    }

    private func presentDashboardFromUserAction() {
        suppressAutomaticDashboardPresentation = false
        showDashboard()
    }

    private func evaluateInitialPresentation() {
        guard !hasEvaluatedInitialPresentation else {
            return
        }

        hasEvaluatedInitialPresentation = true

        if NSApp.isActive {
            presentDashboardFromUserAction()
        } else {
            suppressAutomaticDashboardPresentation = true
            refreshActivationPolicy()
        }
    }

    private func refreshActivationPolicy() {
        let hasVisibleDashboardWindow = window?.isVisible == true && window?.isMiniaturized == false
        let desiredPolicy: NSApplication.ActivationPolicy = hasVisibleDashboardWindow ? .regular : .accessory

        if NSApp.activationPolicy() != desiredPolicy {
            NSApp.setActivationPolicy(desiredPolicy)
        }
    }
}
