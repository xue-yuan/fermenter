import SwiftUI

public struct MenuBarView: View {
    @ObservedObject var manager: BrewServiceManager
    @State private var searchText = ""
    public var onOpenDashboard: () -> Void

    public init(manager: BrewServiceManager, onOpenDashboard: @escaping () -> Void) {
        self.manager = manager
        self.onOpenDashboard = onOpenDashboard
    }

    private var filteredServices: [BrewService] {
        if searchText.isEmpty {
            return manager.services
        } else {
            return manager.services.filter { $0.name.localizedCaseInsensitiveContains(searchText) }
        }
    }

    public var body: some View {
        VStack(spacing: 0) {
            HStack {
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

                Button(action: {
                    Task {
                        await manager.refreshServices()
                    }
                }) {
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundColor(.secondary)
                        .rotationEffect(.degrees(manager.isRefreshing ? 360 : 0))
                        .animation(
                            manager.isRefreshing
                                ? .linear(duration: 1).repeatForever(autoreverses: false)
                                : .default, value: manager.isRefreshing)
                }
                .buttonStyle(.plain)
                .help("Refresh services")

                Button(action: onOpenDashboard) {
                    Image(systemName: "macwindow")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundColor(.secondary)
                }
                .buttonStyle(.plain)
                .help("Open Dashboard")
            }
            .padding(.horizontal, 16)
            .padding(.top, 12)
            .padding(.bottom, 10)

            Divider()

            HStack {
                Image(systemName: "magnifyingglass")
                    .foregroundColor(.secondary)
                    .font(.system(size: 11))
                TextField("Filter services...", text: $searchText)
                    .textFieldStyle(.plain)
                    .font(.system(size: 12))
                if !searchText.isEmpty {
                    Button(action: { searchText = "" }) {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundColor(.secondary)
                            .font(.system(size: 11))
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(6)
            .background(Color(NSColor.controlBackgroundColor).opacity(0.4))
            .cornerRadius(6)
            .padding(.horizontal, 12)
            .padding(.vertical, 8)

            Divider()

            if manager.hasErrorService {
                let failedNames = manager.services.filter { $0.status == .error }.map { $0.name }
                    .joined(separator: ", ")
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.title3)
                    VStack(alignment: .leading, spacing: 1) {
                        Text("Service Execution Error")
                            .fontWeight(.bold)
                            .font(.system(size: 11))
                        Text(failedNames)
                            .font(.system(size: 9))
                    }
                    Spacer()
                }
                .padding(8)
                .background(Color.red.opacity(0.85))
                .foregroundColor(.white)
                .cornerRadius(6)
                .padding(.horizontal, 12)
                .padding(.vertical, 6)

                Divider()
            }

            if manager.services.isEmpty {
                VStack(spacing: 8) {
                    Text("No services found")
                        .font(.callout)
                        .fontWeight(.medium)
                        .foregroundColor(.secondary)
                    Text("Make sure Homebrew is running and services are configured.")
                        .font(.caption2)
                        .foregroundColor(.secondary)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 20)
                }
                .frame(height: 180)
            } else {
                ScrollView {
                    VStack(spacing: 2) {
                        ForEach(filteredServices) { service in
                            MenuBarServiceRow(service: service, manager: manager)
                        }
                    }
                    .padding(.vertical, 4)
                }
                .frame(maxHeight: 300)
            }

            Divider()

            HStack(spacing: 12) {
                Button(action: {
                    Task { await manager.startAll() }
                }) {
                    Label("Start All", systemImage: "play.fill")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .tint(.green)
                .disabled(manager.isWorking)

                Button(action: {
                    Task { await manager.stopAll() }
                }) {
                    Label("Stop All", systemImage: "stop.fill")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .tint(.red)
                .disabled(manager.isWorking)

                Spacer()
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)

            Divider()

            HStack {
                let runningCount = manager.services.filter { $0.status == .started }.count
                Text("\(runningCount) Running")
                    .font(.caption)
                    .fontWeight(.semibold)
                    .foregroundColor(.secondary)

                Spacer()

                Button("Quit") {
                    NSApplication.shared.terminate(nil)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(Color(NSColor.windowBackgroundColor).opacity(0.2))
        }
        .frame(width: 320)
        .task {
            manager.startMonitoring()
        }
    }
}

struct MenuBarServiceRow: View {
    let service: BrewService
    @ObservedObject var manager: BrewServiceManager
    @State private var isPending = false
    @State private var isHovered = false

    var body: some View {
        HStack(spacing: 12) {
            Circle()
                .fill(statusColor)
                .frame(width: 8, height: 8)
                .shadow(color: statusColor.opacity(0.5), radius: 2)

            VStack(alignment: .leading, spacing: 2) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(service.name)
                        .font(.system(size: 13, weight: .medium))
                    if let port = service.port {
                        Text(":\(String(port))")
                            .font(.system(size: 10, weight: .semibold, design: .monospaced))
                            .foregroundColor((service.isPortActive ?? false) ? .green : .secondary)
                    }
                    if service.status == .error {
                        Text("ERROR")
                            .font(.system(size: 8, weight: .bold))
                            .foregroundColor(.white)
                            .padding(.horizontal, 4)
                            .padding(.vertical, 1)
                            .background(Color.red)
                            .cornerRadius(3)
                    }
                }
                if let user = service.user, !user.isEmpty {
                    Text("run as: \(user)")
                        .font(.system(size: 10))
                        .foregroundColor(.secondary)
                }
            }

            Spacer()

            if isPending {
                ProgressView()
                    .controlSize(.small)
                    .scaleEffect(0.7)
                    .frame(width: 40, height: 20)
            } else {
                HStack(spacing: 10) {
                    Button(action: {
                        Task {
                            isPending = true
                            await manager.restart(service: service)
                            isPending = false
                        }
                    }) {
                        Image(systemName: "arrow.clockwise")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundColor(.secondary)
                    }
                    .buttonStyle(.plain)
                    .help("Restart service")
                    .opacity(isHovered ? 1.0 : 0.4)

                    Toggle(
                        "",
                        isOn: Binding(
                            get: { service.status == .started },
                            set: { newValue in
                                Task {
                                    isPending = true
                                    if newValue {
                                        await manager.start(service: service)
                                    } else {
                                        await manager.stop(service: service)
                                    }
                                    isPending = false
                                }
                            }
                        )
                    )
                    .toggleStyle(.switch)
                    .labelsHidden()
                    .controlSize(.mini)
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(
            RoundedRectangle(cornerRadius: 6)
                .fill(
                    isHovered
                        ? Color(NSColor.selectedContentBackgroundColor).opacity(0.15) : Color.clear)
        )
        .padding(.horizontal, 4)
        .onHover { hovering in
            withAnimation(.easeOut(duration: 0.15)) {
                isHovered = hovering
            }
        }
    }

    private var statusColor: Color {
        switch service.status {
        case .started: return .green
        case .stopped, .none: return .gray
        case .error: return .red
        case .unknown, .other: return .orange
        }
    }
}

extension Color {
    static let emerald = Color(red: 16 / 255, green: 185 / 255, blue: 129 / 255)
}
