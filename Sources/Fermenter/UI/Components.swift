import AppKit
import SwiftUI

extension Color {
    static let emerald = Color(red: 16 / 255, green: 185 / 255, blue: 129 / 255)
}

extension ServiceStatus {
    var color: Color {
        switch self {
        case .started: return .green
        case .stopped, .none: return .gray
        case .error: return .red
        case .scheduled: return .blue
        case .unknown, .other: return .orange
        }
    }
}

struct StatusDot: View {
    let status: ServiceStatus
    var size: CGFloat = 8

    var body: some View {
        Circle()
            .fill(status.color)
            .frame(width: size, height: size)
            .shadow(color: status == .started ? status.color.opacity(0.5) : .clear, radius: 2)
            .accessibilityLabel(status.displayName)
    }
}

struct Badge: View {
    let text: String
    var systemImage: String?
    var color: Color = .secondary

    var body: some View {
        HStack(spacing: 3) {
            if let systemImage {
                Image(systemName: systemImage)
            }
            Text(text)
        }
        .font(.system(size: 10, weight: .semibold))
        .padding(.horizontal, 6)
        .padding(.vertical, 2)
        .foregroundStyle(color)
        .background(color.opacity(0.15), in: RoundedRectangle(cornerRadius: 4))
    }
}

struct Banner: View {
    enum Style {
        case error
        case warning
        case success

        var color: Color {
            switch self {
            case .error: return .red
            case .warning: return .orange
            case .success: return .green
            }
        }

        var icon: String {
            switch self {
            case .error: return "exclamationmark.triangle.fill"
            case .warning: return "exclamationmark.circle.fill"
            case .success: return "checkmark.circle.fill"
            }
        }
    }

    let style: Style
    let title: String
    var message: String?
    var onDismiss: (() -> Void)?
    var actions: AnyView?

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: style.icon)
                .foregroundStyle(style.color)
            VStack(alignment: .leading, spacing: 4) {
                Text(title)
                    .font(.callout.weight(.semibold))
                if let message, !message.isEmpty {
                    ScrollView {
                        Text(message)
                            .font(.system(.caption, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .textSelection(.enabled)
                    }
                    .frame(maxHeight: 90)
                    .fixedSize(horizontal: false, vertical: true)
                }
                if let actions {
                    actions
                }
            }
            Spacer(minLength: 0)
            if let onDismiss {
                Button(action: onDismiss) {
                    Image(systemName: "xmark")
                        .font(.system(size: 10, weight: .bold))
                }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
                .help("Dismiss")
            }
        }
        .padding(10)
        .background(style.color.opacity(0.12), in: RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(style.color.opacity(0.3)))
    }
}

enum Format {
    static func memory(_ bytes: UInt64) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(clamping: bytes), countStyle: .memory)
    }

    static func memory(_ metrics: ServiceMetrics) -> String {
        (metrics.memoryAccuracy.isApproximate ? "≈ " : "") + memory(metrics.memoryBytes)
    }

    static func cpu(_ percent: Double?) -> String {
        guard let percent else { return "—" }
        return percent < 10 ? String(format: "%.1f%%", percent) : String(format: "%.0f%%", percent)
    }

    static func uptime(since date: Date, now: Date = Date()) -> String {
        let formatter = DateComponentsFormatter()
        formatter.unitsStyle = .abbreviated
        formatter.maximumUnitCount = 2
        formatter.allowedUnits = [.day, .hour, .minute, .second]
        let interval = max(0, now.timeIntervalSince(date))
        if interval >= 60 { formatter.allowedUnits.remove(.second) }
        return formatter.string(from: interval) ?? "—"
    }
}

@MainActor
enum Desktop {
    static func copy(_ string: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(string, forType: .string)
    }

    static func reveal(_ path: String) {
        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
    }

    static func open(_ path: String) {
        NSWorkspace.shared.open(URL(fileURLWithPath: path))
    }

    static func openURL(_ string: String) {
        guard let url = URL(string: string) else { return }
        NSWorkspace.shared.open(url)
    }

    static func openInTextEditor(_ path: String) {
        let url = URL(fileURLWithPath: path)
        if NSWorkspace.shared.urlForApplication(toOpen: url) != nil {
            NSWorkspace.shared.open(url)
        } else if let textEdit = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.TextEdit") {
            NSWorkspace.shared.open([url], withApplicationAt: textEdit, configuration: NSWorkspace.OpenConfiguration())
        }
    }

    static func openInConsole(_ path: String) {
        let url = URL(fileURLWithPath: path)
        guard let console = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.Console")
        else {
            open(path)
            return
        }
        NSWorkspace.shared.open([url], withApplicationAt: console, configuration: NSWorkspace.OpenConfiguration())
    }
}

struct ServiceActionsMenu: View {
    let service: BrewService
    let manager: BrewServiceManager
    var showDashboardItem = false

    private var isPending: Bool { manager.pendingServices.contains(service.name) }

    var body: some View {
        if showDashboardItem {
            Button("Show in Dashboard") {
                AppRouter.shared.showDashboard(selecting: service.name)
            }
            Divider()
        }

        Group {
            switch service.status {
            case .started, .scheduled:
                actionButton(.restart)
                actionButton(.stop)
                actionButton(.kill)
            case .error:
                actionButton(.restart)
                actionButton(.stop)
            default:
                actionButton(.start)
                actionButton(.run)
            }
        }
        .disabled(isPending)

        if let port = service.port, service.isPortActive == true {
            Divider()
            Button("Open http://localhost:\(String(port))") {
                Desktop.openURL("http://localhost:\(port)")
            }
            Button("Copy localhost:\(String(port))") {
                Desktop.copy("localhost:\(port)")
            }
            if let url = ServiceCatalog.connectionURL(for: service, port: port) {
                Button("Copy \(url)") { Desktop.copy(url) }
            }
        }

        Divider()
        if let log = service.stdoutLogPath {
            Button("Open Log in Console") { Desktop.openInConsole(log) }
        }
        if let file = service.file {
            Button("Reveal Plist in Finder") { Desktop.reveal(file) }
        }
        Button("Copy Name") { Desktop.copy(service.name) }

        Divider()
        Button(manager.isHidden(service) ? "Show in Menu Bar" : "Hide from Menu Bar") {
            manager.setHidden(!manager.isHidden(service), for: service.name)
        }
    }

    private func actionButton(_ action: ServiceAction) -> some View {
        Button(service.isRoot ? "\(action.title) (Administrator)…" : action.title) {
            Task { await manager.perform(action, on: service) }
        }
    }
}
