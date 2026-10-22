import SwiftUI

struct ServiceDetailView: View {
    let service: BrewService
    let metrics: ServiceMetrics?
    let manager: BrewServiceManager
    let editor: ConfigEditorModel
    @State private var logs = LogSessionModel()
    @State private var tab: Tab = .logs

    enum Tab: String, CaseIterable, Identifiable {
        case logs = "Logs"
        case config = "Configuration"
        case info = "Info"

        var id: String { rawValue }
    }

    private var isPending: Bool { manager.pendingServices.contains(service.name) }

    var body: some View {
        VStack(spacing: 0) {
            header
                .padding(.horizontal, 20)
                .padding(.top, 16)
                .padding(.bottom, 12)

            if let failure = manager.actionFailure,
                failure.serviceName == nil || failure.serviceName == service.name
            {
                Banner(
                    style: .error,
                    title: failure.serviceName.map { "Couldn't change \($0)" } ?? "Some actions failed",
                    message: failure.message,
                    onDismiss: { manager.actionFailure = nil })
                .padding(.horizontal, 20)
                .padding(.bottom, 12)
            }

            Picker("View", selection: $tab) {
                ForEach(Tab.allCases) { Text($0.rawValue).tag($0) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .padding(.horizontal, 20)
            .padding(.bottom, 10)

            Divider()

            switch tab {
            case .logs:
                LogConsoleView(service: service, model: logs)
            case .config:
                ConfigEditorView(service: service, manager: manager, model: editor)
            case .info:
                ServiceInfoView(service: service, metrics: metrics)
            }
        }
        .navigationTitle(service.name)
        .task(id: service.id) {
            await editor.load(service: service)
        }
    }

    // MARK: - Header

    private var header: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .center, spacing: 10) {
                Text(service.name)
                    .font(.largeTitle)
                    .fontWeight(.bold)
                    .lineLimit(1)
                    .textSelection(.enabled)

                Badge(
                    text: service.statusDescription,
                    systemImage: service.status == .error ? "exclamationmark.triangle.fill" : nil,
                    color: service.status.color)

                if service.isRoot {
                    Badge(text: "root", systemImage: "lock.fill", color: .orange)
                        .help("System daemon. Changes ask for an administrator password.")
                }

                Spacer()

                actions
            }

            stats
        }
    }

    @ViewBuilder
    private var actions: some View {
        HStack(spacing: 8) {
            if isPending {
                ProgressView()
                    .controlSize(.small)
                    .padding(.trailing, 4)
            }

            Button {
                Task { await manager.restart(service: service) }
            } label: {
                Label("Restart", systemImage: "arrow.clockwise")
            }
            .disabled(isPending || service.status.isStopped)

            if service.status == .started || service.status == .scheduled {
                Button(role: .destructive) {
                    Task { await manager.stop(service: service) }
                } label: {
                    Label("Stop", systemImage: "stop.fill")
                }
                .buttonStyle(.borderedProminent)
                .tint(.red)
                .disabled(isPending)
            } else {
                Button {
                    Task { await manager.start(service: service) }
                } label: {
                    Label(service.status == .error ? "Restart" : "Start", systemImage: "play.fill")
                }
                .buttonStyle(.borderedProminent)
                .tint(.green)
                .disabled(isPending)
            }

            Menu {
                ServiceActionsMenu(service: service, manager: manager)
            } label: {
                Image(systemName: "ellipsis")
            }
            .menuIndicator(.hidden)
            .fixedSize()
        }
        .controlSize(.regular)
    }

    private var stats: some View {
        HStack(spacing: 10) {
            StatTile(title: "PID", value: service.pid.map(String.init) ?? "—")
            StatTile(
                title: "Uptime",
                value: metrics?.startDate.map { Format.uptime(since: $0) } ?? "—")
            StatTile(title: "CPU", value: service.status == .started ? Format.cpu(metrics?.cpuPercent) : "—")
            StatTile(
                title: "Memory",
                value: metrics.map { Format.memory($0) } ?? "—",
                detail: metrics.flatMap { $0.processCount > 1 ? "\($0.processCount) processes" : nil })
                .help(metrics?.memoryAccuracy.explanation ?? "")
            portTile
        }
    }

    @ViewBuilder
    private var portTile: some View {
        if let port = service.port {
            let active = service.isPortActive == true
            let extra = service.ports.filter { $0 != port }
            StatTile(
                title: "Port",
                value: String(port),
                detail: active
                    ? (extra.isEmpty ? "Listening" : "+ " + extra.map(String.init).joined(separator: ", "))
                    : "Not listening",
                valueColor: active ? .green : .secondary
            )
            .contextMenu {
                Button("Copy localhost:\(String(port))") { Desktop.copy("localhost:\(port)") }
                Button("Open http://localhost:\(String(port))") { Desktop.openURL("http://localhost:\(port)") }
                if let url = ServiceCatalog.connectionURL(for: service, port: port) {
                    Button("Copy \(url)") { Desktop.copy(url) }
                }
            }
        } else {
            StatTile(title: "Port", value: "—")
        }
    }
}

private struct StatTile: View {
    let title: String
    let value: String
    var detail: String?
    var valueColor: Color = .primary

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title.uppercased())
                .font(.system(size: 9, weight: .semibold))
                .foregroundStyle(.secondary)
            Text(value)
                .font(.system(size: 15, weight: .semibold, design: .rounded))
                .monospacedDigit()
                .foregroundStyle(valueColor)
                .lineLimit(1)
            Text(detail ?? " ")
                .font(.system(size: 10))
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Color.primary.opacity(0.06)))
    }
}

struct ServiceInfoView: View {
    let service: BrewService
    let metrics: ServiceMetrics?

    var body: some View {
        ScrollView {
            Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 16, verticalSpacing: 10) {
                row("Formula", service.name)
                row("Status", service.statusDescription)
                row("Runs as", service.user ?? "—")
                row("launchd label", service.launchdLabel)
                row("PID", service.pid.map(String.init))
                if let start = metrics?.startDate {
                    row("Started", start.formatted(date: .abbreviated, time: .standard))
                }
                row("Listening", service.ports.isEmpty ? nil : service.ports.map(String.init).joined(separator: ", "))
                if let port = service.port, let url = ServiceCatalog.connectionURL(for: service, port: port) {
                    row("Connection URL", url)
                }
                row("Command", service.command, monospaced: true)
                row("Working directory", service.workingDirectory, path: true)
                row("Plist", service.file, path: true)
                row("Log", service.stdoutLogPath, path: true)
                if service.hasSeparateErrorLog {
                    row("Error log", service.stderrLogPath, path: true)
                }
            }
            .padding(20)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    @ViewBuilder
    private func row(_ title: String, _ value: String?, monospaced: Bool = false, path: Bool = false) -> some View {
        GridRow {
            Text(title)
                .foregroundStyle(.secondary)
                .gridColumnAlignment(.trailing)
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(value ?? "—")
                    .font(monospaced || path ? .system(.body, design: .monospaced) : .body)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                if let value {
                    Button {
                        Desktop.copy(value)
                    } label: {
                        Image(systemName: "doc.on.doc")
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(.secondary)
                    .help("Copy")
                    if path {
                        Button {
                            Desktop.reveal(value)
                        } label: {
                            Image(systemName: "folder")
                        }
                        .buttonStyle(.plain)
                        .foregroundStyle(.secondary)
                        .help("Reveal in Finder")
                    }
                }
            }
        }
    }
}
