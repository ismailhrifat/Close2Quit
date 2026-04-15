import AppKit
import Combine
import Foundation

enum RuleMode: String, Codable, CaseIterable, Identifiable {
    case allExcept
    case onlyListed

    var id: String { rawValue }

    var title: String {
        switch self {
        case .allExcept:
            return "All apps except the following"
        case .onlyListed:
            return "Only the following apps"
        }
    }
}

struct MonitoredApp: Codable, Identifiable, Hashable {
    let bundleID: String
    var displayName: String
    var bundleURLPath: String
    var bookmarkData: Data?
    var iconSourcePath: String

    var id: String { bundleID }

    var resolvedURL: URL? {
        if let bookmarkData {
            var isStale = false
            if let url = try? URL(
                resolvingBookmarkData: bookmarkData,
                options: [.withoutUI, .withoutMounting],
                relativeTo: nil,
                bookmarkDataIsStale: &isStale
            ) {
                return url
            }
        }

        guard !bundleURLPath.isEmpty else { return nil }
        return URL(fileURLWithPath: bundleURLPath)
    }

    func matches(_ app: NSRunningApplication) -> Bool {
        if let bundleIdentifier = app.bundleIdentifier, bundleIdentifier == bundleID {
            return true
        }

        guard let url = app.bundleURL?.standardizedFileURL else {
            return false
        }

        return resolvedURL?.standardizedFileURL == url
    }

    static func make(from url: URL) -> MonitoredApp? {
        let bundle = Bundle(url: url)
        guard let bundleID = bundle?.bundleIdentifier else {
            return nil
        }

        let displayName = FileManager.default.displayName(atPath: url.path)
        let bookmarkData = try? url.bookmarkData(options: .minimalBookmark, includingResourceValuesForKeys: nil, relativeTo: nil)

        return MonitoredApp(
            bundleID: bundleID,
            displayName: displayName,
            bundleURLPath: url.path,
            bookmarkData: bookmarkData,
            iconSourcePath: url.path
        )
    }
}

struct AppSettings: Codable, Equatable {
    var isMonitoringEnabled: Bool
    var openAtLogin: Bool
    var showInMenuBar: Bool
    var ruleMode: RuleMode
    var selectedApps: [MonitoredApp]

    static let `default` = AppSettings(
        isMonitoringEnabled: true,
        openAtLogin: false,
        showInMenuBar: false,
        ruleMode: .allExcept,
        selectedApps: []
    )

    func shouldMonitor(_ app: NSRunningApplication, ownBundleID: String?) -> Bool {
        guard let bundleID = app.bundleIdentifier, bundleID != ownBundleID else {
            return false
        }

        let matchesList = selectedApps.contains(where: { $0.matches(app) })

        switch ruleMode {
        case .allExcept:
            return !matchesList
        case .onlyListed:
            return matchesList
        }
    }
}

@MainActor
final class SettingsStore: ObservableObject {
    @Published private(set) var settings: AppSettings

    private let defaults: UserDefaults
    private let key = "close2quit.settings"
    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults

        if let data = defaults.data(forKey: key),
           let decoded = try? decoder.decode(AppSettings.self, from: data) {
            settings = decoded
        } else {
            settings = .default
        }
    }

    func setMonitoringEnabled(_ isEnabled: Bool) {
        settings.isMonitoringEnabled = isEnabled
        persist()
    }

    func setOpenAtLogin(_ isEnabled: Bool) {
        settings.openAtLogin = isEnabled
        persist()
    }

    func setShowInMenuBar(_ isEnabled: Bool) {
        settings.showInMenuBar = isEnabled
        persist()
    }

    func setRuleMode(_ ruleMode: RuleMode) {
        settings.ruleMode = ruleMode
        persist()
    }

    func addApps(_ apps: [MonitoredApp]) {
        var merged = Dictionary(uniqueKeysWithValues: settings.selectedApps.map { ($0.bundleID, $0) })
        for app in apps {
            merged[app.bundleID] = app
        }

        settings.selectedApps = merged.values.sorted { $0.displayName.localizedCaseInsensitiveCompare($1.displayName) == .orderedAscending }
        persist()
    }

    func removeApp(_ app: MonitoredApp) {
        settings.selectedApps.removeAll { $0.bundleID == app.bundleID }
        persist()
    }

    private func persist() {
        guard let data = try? encoder.encode(settings) else {
            return
        }

        defaults.set(data, forKey: key)
    }
}
