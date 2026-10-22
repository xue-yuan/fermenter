import SwiftUI

public struct MenuBarView: View {
    let manager: BrewServiceManager
    @State private var searchText = ""
    @Environment(\.openWindow) private var openWindow

    public init(manager: BrewServiceManager) {
        self.manager = manager
    }

    private var filteredServices: [BrewService] {
        let services = manager.menuBarServices
        guard !searchText.isEmpty else { return services }
        return services.filter { $0.name.localizedCaseInsensitiveContains(searchText) }
    }

    private var failedServices: [BrewService] {
        manager.menuBarServices.filter { $0.status == .error }
    }

    public var body: some View {
        VStack(spacing: 0) {
            header

            Divider()

            if manager.menuBarServices.count > 6 {
                searchField
                Divider()
            }

            banners

            content

            Divider()

            footer
        }
        .frame(width: 340)
        .onAppear {
            AppRouter.shared.register(openWindow: openWindow)
            manager.setSurface(.menu, visible: true)
        }
        .onDisappear {
            manager.setSurface(.menu, visible: false)
        }
    }

    private var header: some View {
        HStack(spacing: 10) {
            HStack(spacing: 6) {
                Image(systemName: "leaf.fill")
                    .font(.title2)
                    .foregroundStyle(
                        .linearGradient(
                            colors: [.green, .emerald], startPoint: .topLeading,
                            endPoint: .bottomTrailing))
                Text("Fermenter")
                    .font(.headline)
                    .fontWeight(.bold)
            }

            Spacer()

            Button {
                Task { await manager.refreshServices() }
            } label: {
                Image(systemName: "arrow.clockwise")
                    .rotationEffect(.degrees(manager.isRefreshing ? 360 : 0))
                    .animation(
                        manager.isRefreshing
                            ? .linear(duration: 1).repeatForever(autoreverses: false) : .default,
                        value: manager.isRefreshing)
            }
            .help("Refresh services")

            Button {
                AppRouter.shared.showDashboard()
            } label: {
                Image(systemName: "macwindow")
            }
            .help("Open Dashboard")

            SettingsLink {
                Image(systemName: "gearshape")
            }
            .help("Settings")
        }
        .buttonStyle(.plain)
        .font(.system(size: 12, weight: .semibold))
        .foregroundStyle(.secondary)
        .padding(.horizontal, 16)
        .padding(.top, 12)
        .padding(.bottom, 10)
    }

    private var searchField: some View {
        HStack {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(.secondary)
                .font(.system(size: 11))
            TextField("Filter services…", text: $searchText)
                .textFieldStyle(.plain)
                .font(.system(size: 12))
            if !searchText.isEmpty {
                Button {
                    searchText = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.secondary)
                        .font(.system(size: 11))
                }
                .buttonStyle(.plain)
            }
        }
        .padding(6)
        .background(Color(nsColor: .controlBackgroundColor).opacity(0.4), in: RoundedRectangle(cornerRadius: 6))
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }

    @ViewBuilder
    private var banners: some View {
        if !failedServices.isEmpty {
            Banner(
                style: .error,
                title: failedServices.count == 1 ? "1 service failed" : "\(failedServices.count) services failed",
                message: failedServices.map { service in
                    service.exitCode.map { "\(service.name) (exit \($0))" } ?? service.name
                }.joined(separator: ", "))
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
        }

        if let failure = manager.actionFailure {
            Banner(
                style: .warning,
                title: failure.serviceName.map { "Couldn't change \($0)" } ?? "Some actions failed",
                message: failure.message,
                onDismiss: { manager.actionFailure = nil })
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
        }

        if let error = manager.syncError {
            Banner(style: .error, title: "Couldn't read services", message: error)
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
        }
    }

    @ViewBuilder
    private var content: some View {
        if !manager.hasLoadedOnce {
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text("Scanning services…")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .frame(height: 120)
        } else if !manager.isBrewInstalled {
            emptyState(
                title: "Homebrew not found",
                message: "Install Homebrew from brew.sh, then relaunch Fermenter.")
        } else if manager.menuBarServices.isEmpty {
            emptyState(
                title: manager.services.isEmpty ? "No services found" : "All services are hidden",
                message: manager.services.isEmpty
                    ? "Install a formula that provides a service, e.g. `brew install redis`."
                    : "Unhide services in Settings or from the dashboard.")
        } else if filteredServices.isEmpty {
            emptyState(title: "No matches", message: "No service matches “\(searchText)”.")
        } else {
            ScrollView {
                VStack(spacing: 2) {
                    ForEach(filteredServices) { service in
                        MenuBarServiceRow(
                            service: service, metrics: manager.metrics[service.name], manager: manager)
                    }
                }
                .padding(.vertical, 4)
            }
            .frame(maxHeight: 380)
            .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func emptyState(title: String, message: String) -> some View {
        VStack(spacing: 6) {
            Text(title)
                .font(.callout)
                .fontWeight(.medium)
                .foregroundStyle(.secondary)
            Text(message)
                .font(.caption2)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 20)
        }
        .frame(height: 140)
    }

    private var footer: some View {
        HStack(spacing: 8) {
            Button {
                Task { await manager.startAll() }
            } label: {
                Label("Start All", systemImage: "play.fill")
            }
            .tint(.green)
            .help("Start every stopped service (skips hidden and root services)")

            Button {
                Task { await manager.stopAll() }
            } label: {
                Label("Stop All", systemImage: "stop.fill")
            }
            .tint(.red)
            .help("Stop every running service (skips hidden and root services)")

            Spacer()

            Text("\(manager.runningCount) running")
                .font(.caption)
                .fontWeight(.semibold)
                .foregroundStyle(.secondary)

            Button("Quit") {
                NSApplication.shared.terminate(nil)
            }
        }
        .buttonStyle(.bordered)
        .controlSize(.small)
        .disabled(manager.isBulkOperationRunning)
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }
}

struct MenuBarServiceRow: View {
    let service: BrewService
    let metrics: ServiceMetrics?
    let manager: BrewServiceManager
    @State private var isHovered = false

    private var isPending: Bool { manager.pendingServices.contains(service.name) }

    var body: some View {
        HStack(spacing: 10) {
            StatusDot(status: service.status)

            VStack(alignment: .leading, spacing: 2) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(service.name)
                        .font(.system(size: 13, weight: .medium))
                        .lineLimit(1)
                    if let port = service.port {
                        Text(":\(String(port))")
                            .font(.system(size: 10, weight: .semibold, design: .monospaced))
                            .foregroundStyle(service.isPortActive == true ? .green : .secondary)
                    }
                    if service.isRoot {
                        Image(systemName: "lock.fill")
                            .font(.system(size: 9))
                            .foregroundStyle(.secondary)
                            .help("Runs as root; changes ask for your password")
                    }
                    if service.status == .error {
                        Text(service.exitCode.map { "EXIT \($0)" } ?? "ERROR")
                            .font(.system(size: 8, weight: .bold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 4)
                            .padding(.vertical, 1)
                            .background(Color.red, in: RoundedRectangle(cornerRadius: 3))
                    }
                }
                if let subtitle {
                    Text(subtitle)
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }

            Spacer()

            if isPending {
                ProgressView()
                    .controlSize(.small)
                    .frame(width: 52, height: 20)
            } else {
                HStack(spacing: 10) {
                    Button {
                        Task { await manager.restart(service: service) }
                    } label: {
                        Image(systemName: "arrow.clockwise")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .help("Restart service")
                    .opacity(isHovered ? 1.0 : 0)
                    .disabled(service.status.isStopped)

                    Toggle(
                        "",
                        isOn: Binding(
                            get: { service.status == .started },
                            set: { newValue in
                                Task {
                                    if newValue {
                                        await manager.start(service: service)
                                    } else {
                                        await manager.stop(service: service)
                                    }
                                }
                            }
                        )
                    )
                    .toggleStyle(.switch)
                    .labelsHidden()
                    .controlSize(.mini)
                    .disabled(manager.isBulkOperationRunning)
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(
            RoundedRectangle(cornerRadius: 6)
                .fill(isHovered ? Color(nsColor: .selectedContentBackgroundColor).opacity(0.15) : Color.clear)
        )
        .padding(.horizontal, 4)
        .contentShape(Rectangle())
        .onHover { hovering in
            withAnimation(.easeOut(duration: 0.15)) {
                isHovered = hovering
            }
        }
        .contextMenu {
            ServiceActionsMenu(service: service, manager: manager, showDashboardItem: true)
        }
    }

    private var subtitle: String? {
        if service.status == .started, let metrics {
            var parts = [Format.cpu(metrics.cpuPercent) + " CPU", Format.memory(metrics)]
            if let start = metrics.startDate { parts.append("up " + Format.uptime(since: start)) }
            return parts.joined(separator: " · ")
        }
        if let user = service.user, !user.isEmpty, service.status == .started {
            return "run as \(user)"
        }
        return nil
    }
}
