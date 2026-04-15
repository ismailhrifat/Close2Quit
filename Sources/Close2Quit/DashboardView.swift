import AppKit
import SwiftUI

struct DashboardView: View {
    @ObservedObject var controller: AppController
    @ObservedObject var settingsStore: SettingsStore
    @ObservedObject var accessibilityPermission: AccessibilityPermissionService

    private var settings: AppSettings { settingsStore.settings }

    var body: some View {
        ZStack {
            Color(nsColor: .windowBackgroundColor)
                .ignoresSafeArea()

            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    header

                    if !accessibilityPermission.isTrusted {
                        permissionNotice
                    } else {
                        GroupBox {
                            VStack(spacing: 0) {
                                CheckboxRow(
                                    title: "Enable Close2Quit",
                                    isOn: Binding(
                                        get: { settings.isMonitoringEnabled },
                                        set: { controller.setMonitoringEnabled($0) }
                                    )
                                )

                                Divider()

                                CheckboxRow(
                                    title: "Open at Login",
                                    isOn: Binding(
                                        get: { settings.openAtLogin },
                                        set: { controller.setOpenAtLogin($0) }
                                    )
                                )

                                Divider()

                                CheckboxRow(
                                    title: "Show in Menu Bar",
                                    isOn: Binding(
                                        get: { settings.showInMenuBar },
                                        set: { controller.setShowInMenuBar($0) }
                                    )
                                )
                            }
                        } label: {
                            Text("Options")
                                .font(.system(size: 12, weight: .semibold))
                        }

                        GroupBox {
                            VStack(alignment: .leading, spacing: 14) {
                                HStack {
                                    Text("Mode")
                                        .foregroundStyle(.secondary)

                                    Spacer()

                                    Picker("Mode", selection: Binding(
                                        get: { settings.ruleMode },
                                        set: { controller.setRuleMode($0) }
                                    )) {
                                        ForEach(RuleMode.allCases) { ruleMode in
                                            Text(ruleMode.title).tag(ruleMode)
                                        }
                                    }
                                    .labelsHidden()
                                    .pickerStyle(.menu)
                                    .frame(width: 250, alignment: .trailing)
                                }

                                Divider()

                                HStack {
                                    Text("Selected Apps")
                                        .foregroundStyle(.secondary)

                                    Spacer()

                                    Button("Add Apps") {
                                        controller.addApplications()
                                    }
                                }

                                if settings.selectedApps.isEmpty {
                                    Text("No apps selected.")
                                        .foregroundStyle(.secondary)
                                        .padding(.top, 4)
                                } else {
                                    VStack(spacing: 0) {
                                        ForEach(settings.selectedApps) { app in
                                            SimpleAppRow(app: app) {
                                                controller.removeApplication(app)
                                            }

                                            if app.id != settings.selectedApps.last?.id {
                                                Divider()
                                            }
                                        }
                                    }
                                    .padding(.top, 4)
                                }
                            }
                        } label: {
                            Text("App Rules")
                                .font(.system(size: 12, weight: .semibold))
                        }

                        if let loginItemError = controller.loginItemError {
                            Text(loginItemError)
                                .font(.system(size: 12))
                                .foregroundStyle(.red)
                        }
                    }
                }
                .padding(18)
                .frame(maxWidth: .infinity, alignment: .topLeading)
            }
        }
        .preferredColorScheme(.dark)
    }

    private var header: some View {
        Text("Quit eligible apps when their last normal window closes.")
            .font(.system(size: 12))
            .foregroundStyle(.secondary)
    }

    private var permissionNotice: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Accessibility permission is required.")
                .font(.system(size: 13, weight: .medium))

            Text("Click the button below to let Close2Quit request permission from macOS.")
                .font(.system(size: 12))
                .foregroundStyle(.secondary)

            Button("Grant Accessibility Access") {
                controller.refreshAccessibilityPermission(prompt: true)
            }
        }
        .padding(12)
        .background(Color(nsColor: .controlBackgroundColor))
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
    }
}

private struct CheckboxRow: View {
    let title: String
    @Binding var isOn: Bool

    var body: some View {
        HStack(spacing: 12) {
            Text(title)
                .font(.system(size: 13))

            Spacer()

            Toggle("", isOn: $isOn)
                .labelsHidden()
                .toggleStyle(.checkbox)
        }
        .padding(.vertical, 10)
        .padding(.horizontal, 12)
    }
}

private struct SimpleAppRow: View {
    let app: MonitoredApp
    let onRemove: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            AppIconView(app: app)
                .frame(width: 28, height: 28)

            VStack(alignment: .leading, spacing: 4) {
                Text(app.displayName)
                    .font(.system(size: 13, weight: .medium))

                Text(app.bundleURLPath)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }

            Spacer()

            Button("Remove", action: onRemove)
        }
        .padding(.vertical, 8)
    }
}

private struct AppIconView: View {
    let app: MonitoredApp

    var body: some View {
        if let image = icon {
            Image(nsImage: image)
                .resizable()
                .interpolation(.high)
                .scaledToFit()
        } else {
            Image(systemName: "app.dashed")
                .resizable()
                .scaledToFit()
                .padding(6)
                .foregroundStyle(.secondary)
        }
    }

    private var icon: NSImage? {
        if !app.iconSourcePath.isEmpty, FileManager.default.fileExists(atPath: app.iconSourcePath) {
            return NSWorkspace.shared.icon(forFile: app.iconSourcePath)
        }

        if let resolvedPath = app.resolvedURL?.path {
            return NSWorkspace.shared.icon(forFile: resolvedPath)
        }

        return nil
    }
}
