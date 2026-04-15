import AppKit
import Combine
import ServiceManagement
import UniformTypeIdentifiers

enum LaunchAtLoginError: LocalizedError {
    case unavailable

    var errorDescription: String? {
        switch self {
        case .unavailable:
            return "Launch at login is unavailable on this Mac."
        }
    }
}

@MainActor
final class LaunchAtLoginService {
    func isEnabled() -> Bool {
        if #available(macOS 13.0, *) {
            return SMAppService.mainApp.status == .enabled
        } else {
            return false
        }
    }

    func setEnabled(_ isEnabled: Bool) throws {
        guard #available(macOS 13.0, *) else {
            throw LaunchAtLoginError.unavailable
        }

        if isEnabled {
            try SMAppService.mainApp.register()
        } else {
            try SMAppService.mainApp.unregister()
        }
    }
}

struct MenuBarState {
    var isMonitoringEnabled: Bool
    var openAtLogin: Bool
    var showInMenuBar: Bool
}

@MainActor
final class MenuBarController: NSObject {
    private var statusItem: NSStatusItem?
    private var actions: MenuActions?

    func setVisible(_ isVisible: Bool, state: MenuBarState, actions: MenuActions) {
        self.actions = actions

        if isVisible {
            if statusItem == nil {
                statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
                statusItem?.button?.image = NSImage(systemSymbolName: "power.dotted", accessibilityDescription: "Close2Quit")
                statusItem?.button?.imagePosition = .imageOnly
            }

            rebuildMenu(state: state)
        } else {
            statusItem = nil
        }
    }

    private func rebuildMenu(state: MenuBarState) {
        guard let statusItem else { return }

        let menu = NSMenu()
        menu.autoenablesItems = false

        let monitoringItem = NSMenuItem(
            title: "Enable Close2Quit",
            action: #selector(toggleMonitoring),
            keyEquivalent: ""
        )
        monitoringItem.state = state.isMonitoringEnabled ? .on : .off
        monitoringItem.target = self
        menu.addItem(monitoringItem)

        let loginItem = NSMenuItem(
            title: "Open at Login",
            action: #selector(toggleOpenAtLogin),
            keyEquivalent: ""
        )
        loginItem.state = state.openAtLogin ? .on : .off
        loginItem.target = self
        menu.addItem(loginItem)

        let menuBarItem = NSMenuItem(
            title: "Show in Menu Bar",
            action: #selector(toggleShowInMenuBar),
            keyEquivalent: ""
        )
        menuBarItem.state = state.showInMenuBar ? .on : .off
        menuBarItem.target = self
        menu.addItem(menuBarItem)

        menu.addItem(.separator())

        let openItem = NSMenuItem(
            title: "Open Close2Quit",
            action: #selector(openDashboard),
            keyEquivalent: ""
        )
        openItem.target = self
        menu.addItem(openItem)

        statusItem.menu = menu
    }

    @objc private func toggleMonitoring() {
        actions?.toggleMonitoring()
    }

    @objc private func toggleOpenAtLogin() {
        actions?.toggleOpenAtLogin()
    }

    @objc private func toggleShowInMenuBar() {
        actions?.toggleShowInMenuBar()
    }

    @objc private func openDashboard() {
        actions?.openDashboard()
    }
}

struct MenuActions {
    let toggleMonitoring: () -> Void
    let toggleOpenAtLogin: () -> Void
    let toggleShowInMenuBar: () -> Void
    let openDashboard: () -> Void
}

enum AppPicker {
    @MainActor
    static func pickApplications() -> [MonitoredApp] {
        let panel = NSOpenPanel()
        panel.title = "Choose Apps"
        panel.message = "Select one or more applications."
        panel.prompt = "Add Apps"
        panel.allowsMultipleSelection = true
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.canCreateDirectories = false
        panel.allowedContentTypes = [.application]
        panel.directoryURL =
            FileManager.default.urls(for: .applicationDirectory, in: .localDomainMask).first ??
            URL(fileURLWithPath: "/Applications", isDirectory: true)

        NSApp.activate(ignoringOtherApps: true)

        guard panel.runModal() == .OK else {
            return []
        }

        return panel.urls.compactMap { url in
            guard url.pathExtension.lowercased() == "app" else {
                return nil
            }

            return MonitoredApp.make(from: url)
        }
    }
}

@MainActor
final class AccessibilityPermissionService: ObservableObject {
    @Published private(set) var isTrusted = AXIsProcessTrusted()

    func refresh(prompt: Bool = false) {
        let options = ["AXTrustedCheckOptionPrompt": prompt] as CFDictionary
        isTrusted = AXIsProcessTrustedWithOptions(options)
    }

    func openSettings() {
        guard let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") else {
            return
        }

        NSWorkspace.shared.open(url)
    }
}
