import ServiceManagement
import SwiftUI

struct SettingsView: View {
    let manager: BrewServiceManager

    var body: some View {
        TabView {
            GeneralSettingsView()
                .tabItem { Label("General", systemImage: "gearshape") }
            ServicesSettingsView(manager: manager)
                .tabItem { Label("Services", systemImage: "list.bullet") }
        }
        .frame(width: 480)
        .onAppear {
            AppRouter.shared.windowDidAppear("settings")
            NSApp.activate()
        }
        .onDisappear {
            AppRouter.shared.windowDidDisappear("settings")
        }
    }
}

private struct GeneralSettingsView: View {
    @AppStorage(SettingsKey.refreshInterval) private var refreshInterval = SettingsKey.defaultRefreshInterval
    @AppStorage(SettingsKey.notificationsEnabled) private var notificationsEnabled = true
    @AppStorage(SettingsKey.showDashboardOnLaunch) private var showDashboardOnLaunch = true
    @AppStorage(SettingsKey.showRunningCount) private var showRunningCount = true
    @AppStorage(SettingsKey.notifyOnCrash) private var notifyOnCrash = true
    @AppStorage(SettingsKey.notifyOnUnexpectedStop) private var notifyOnUnexpectedStop = true
    @AppStorage(SettingsKey.notifyOnRestart) private var notifyOnRestart = true
    @State private var loginItemStatus = LoginItem.status
    @State private var loginItemError: String?

    var body: some View {
        Form {
            Section {
                Toggle(
                    "Launch Fermenter at login",
                    isOn: Binding(
                        get: { loginItemStatus == .enabled || loginItemStatus == .requiresApproval },
                        set: { enabled in
                            do {
                                try LoginItem.setEnabled(enabled)
                                loginItemError = nil
                            } catch {
                                loginItemError = error.localizedDescription
                            }
                            loginItemStatus = LoginItem.status
                        })
                )
                .disabled(!LoginItem.isSupported)

                if !LoginItem.isSupported {
                    Text("Available when running the packaged Fermenter.app (see scripts/build-app.sh).")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else if loginItemStatus == .requiresApproval {
                    HStack {
                        Text("Approve Fermenter in System Settings → General → Login Items.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Button("Open") { SMAppService.openSystemSettingsLoginItems() }
                            .controlSize(.small)
                    }
                }
                if let loginItemError {
                    Text(loginItemError)
                        .font(.caption)
                        .foregroundStyle(.red)
                }

                Toggle("Show the dashboard when Fermenter launches", isOn: $showDashboardOnLaunch)
                Toggle("Show the number of running services in the menu bar", isOn: $showRunningCount)
            }

            Section {
                Toggle("Notifications", isOn: $notificationsEnabled)
                    .disabled(!AppBundle.isPackaged)
                    .onChange(of: notificationsEnabled) { _, enabled in
                        if enabled {
                            Task { await ServiceNotifier.shared.requestAuthorization() }
                        }
                    }
                Group {
                    Toggle("When a service crashes", isOn: $notifyOnCrash)
                    Toggle("When a service stops without Fermenter asking it to", isOn: $notifyOnUnexpectedStop)
                    Toggle("When launchd restarts a service", isOn: $notifyOnRestart)
                    Text("Repeated restarts are combined into one “keeps crashing” alert.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .padding(.leading, 16)
                .disabled(!AppBundle.isPackaged || !notificationsEnabled)
                if !AppBundle.isPackaged {
                    Text("Notifications need the packaged Fermenter.app.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            Section {
                Picker("Check for changes every", selection: $refreshInterval) {
                    Text("2 seconds").tag(2.0)
                    Text("3 seconds").tag(3.0)
                    Text("5 seconds").tag(5.0)
                    Text("10 seconds").tag(10.0)
                    Text("30 seconds").tag(30.0)
                }
                Text(
                    "Uses launchctl, which is cheap. Homebrew itself is only queried when something changes, and at most every minute otherwise. Polling slows down while no Fermenter window is open."
                )
                .font(.caption)
                .foregroundStyle(.secondary)
            }

            Section {
                LabeledContent("Homebrew", value: BrewCLI.brewPath)
                LabeledContent("Version", value: AppBundle.version)
            }
        }
        .formStyle(.grouped)
        .onAppear { loginItemStatus = LoginItem.status }
    }
}

private struct ServicesSettingsView: View {
    let manager: BrewServiceManager

    var body: some View {
        Form {
            Section {
                if manager.services.isEmpty {
                    Text("No services found.")
                        .foregroundStyle(.secondary)
                }
                ForEach(manager.services) { service in
                    Toggle(
                        isOn: Binding(
                            get: { !manager.isHidden(service) },
                            set: { manager.setHidden(!$0, for: service.name) })
                    ) {
                        HStack(spacing: 6) {
                            StatusDot(status: service.status)
                            Text(service.name)
                        }
                    }
                }
            } header: {
                Text("Show in menu bar")
            } footer: {
                Text("Hidden services stay in the dashboard but are skipped by Start All / Stop All and crash notifications.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
    }
}
