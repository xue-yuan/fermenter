import SwiftUI

public struct DashboardView: View {
    @ObservedObject var manager: BrewServiceManager
    @State private var selectedServiceID: String?
    @State private var logLines: [LogLine] = []
    @State private var pausedBuffer: [LogLine] = []
    @State private var logSource: LogSource = .stdout
    @State private var logSearchText = ""
    @State private var isLogStreamingPaused = false
    @State private var autoScroll = true
    @State private var isWordWrap = false
    enum DetailTab {
        case logs
        case config
    }

    @State private var activeTab: DetailTab = .logs
    @State private var selectedConfigPath: String = ""
    @State private var configText: String = ""
    @State private var originalConfigText: String = ""
    @State private var isConfigSaving = false
    @State private var configSaveError: String? = nil
    @State private var configSaveSuccess = false

    struct LogLine: Identifiable, Equatable {
        let id = UUID()
        let text: String
        let timestamp = Date()
    }

    enum LogSource: String, CaseIterable, Identifiable {
        case stdout
        case stderr

        var id: String { rawValue }

        var title: String {
            switch self {
            case .stdout: return "Stdout"
            case .stderr: return "Stderr"
            }
        }
    }

    private static let maxLogLines = 1000

    private func logPath(for service: BrewService) -> String? {
        switch logSource {
        case .stdout: return service.stdoutLogPath
        case .stderr: return service.stderrLogPath
        }
    }

    private func appendLogLine(_ line: LogLine) {
        // While paused, keep buffering so nothing is lost on resume.
        if isLogStreamingPaused {
            pausedBuffer.append(line)
            if pausedBuffer.count > Self.maxLogLines {
                pausedBuffer.removeFirst(pausedBuffer.count - Self.maxLogLines)
            }
        } else {
            logLines.append(line)
            trimLogLines()
        }
    }

    private func flushPausedBuffer() {
        guard !pausedBuffer.isEmpty else { return }
        logLines.append(contentsOf: pausedBuffer)
        pausedBuffer.removeAll()
        trimLogLines()
    }

    private func trimLogLines() {
        if logLines.count > Self.maxLogLines {
            logLines.removeFirst(logLines.count - Self.maxLogLines)
        }
    }

    public init(manager: BrewServiceManager) {
        self.manager = manager
    }

    private var selectedService: BrewService? {
        manager.services.first(where: { $0.id == selectedServiceID })
    }

    private var filteredLogLines: [LogLine] {
        if logSearchText.isEmpty {
            return logLines
        } else {
            return logLines.filter { $0.text.localizedCaseInsensitiveContains(logSearchText) }
        }
    }

    public var body: some View {
        NavigationSplitView {
            VStack(spacing: 0) {
                if let error = manager.errorMessage {
                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .foregroundColor(.red)
                            Text("Sync Error")
                                .font(.system(size: 11, weight: .bold))
                        }
                        Text(error)
                            .font(.system(size: 10))
                            .foregroundColor(.secondary)
                            .lineLimit(3)
                    }
                    .padding(8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color.red.opacity(0.1))
                    .cornerRadius(6)
                    .padding(8)
                    Divider()
                }

                if !manager.hasLoadedOnce {
                    VStack(spacing: 12) {
                        ProgressView()
                            .controlSize(.small)
                        Text("Scanning services...")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if manager.services.isEmpty {
                    VStack(spacing: 8) {
                        Text("No services found")
                            .font(.callout)
                            .fontWeight(.medium)
                            .foregroundColor(.secondary)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    List(selection: $selectedServiceID) {
                        ForEach(manager.services) { service in
                            NavigationLink(value: service.id) {
                                VStack(alignment: .leading, spacing: 3) {
                                    HStack(spacing: 8) {
                                        Circle()
                                            .fill(statusColor(for: service.status))
                                            .frame(width: 8, height: 8)

                                        Text(service.name)
                                            .font(.system(size: 13, weight: .semibold))
                                    }

                                    let hasPort = service.port != nil
                                    let hasUser = service.user != nil && !service.user!.isEmpty
                                    if hasPort || hasUser {
                                        HStack(spacing: 4) {
                                            if let port = service.port {
                                                Text(String(port))
                                                    .font(
                                                        .system(
                                                            size: 10, weight: .medium,
                                                            design: .monospaced)
                                                    )
                                                    .foregroundColor(.secondary)
                                                if hasUser {
                                                    Text("•")
                                                        .font(.system(size: 10))
                                                        .foregroundColor(.secondary)
                                                }
                                            }
                                            if let user = service.user, !user.isEmpty {
                                                Text(user)
                                                    .font(.system(size: 10))
                                                    .foregroundColor(.secondary)
                                            }
                                        }
                                        .padding(.leading, 16)
                                    }
                                }
                                .padding(.vertical, 2)
                            }
                        }
                    }
                }

                Divider()
                HStack(spacing: 16) {
                    Button(action: {
                        Task { await manager.startAll() }
                    }) {
                        Image(systemName: "play.fill")
                    }
                    .buttonStyle(.plain)
                    .foregroundColor(.green)
                    .help("Start All Services")
                    .disabled(manager.isWorking)

                    Button(action: {
                        Task { await manager.stopAll() }
                    }) {
                        Image(systemName: "stop.fill")
                    }
                    .buttonStyle(.plain)
                    .foregroundColor(.red)
                    .help("Stop All Services")
                    .disabled(manager.isWorking)

                    Button(action: {
                        Task { await manager.refreshServices() }
                    }) {
                        Image(systemName: "arrow.clockwise")
                    }
                    .buttonStyle(.plain)
                    .help("Refresh Status")
                    .disabled(manager.isWorking)

                    Spacer()

                    if manager.isWorking {
                        ProgressView()
                            .controlSize(.small)
                    }
                }
                .padding(.horizontal, 15)
                .padding(.vertical, 10)
                .background(Color(NSColor.windowBackgroundColor).opacity(0.4))
            }
            .navigationTitle("Services")
            .frame(minWidth: 200)

        } detail: {
            if !manager.hasLoadedOnce {
                VStack(spacing: 16) {
                    ProgressView()
                        .controlSize(.large)
                    Text("Scanning Homebrew environment...")
                        .font(.headline)
                        .foregroundColor(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let service = selectedService {
                VStack(spacing: 0) {
                    HStack(alignment: .top) {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(service.name)
                                .font(.largeTitle)
                                .fontWeight(.bold)

                            HStack(spacing: 8) {
                                HStack(spacing: 5) {
                                    Circle()
                                        .fill(statusColor(for: service.status))
                                        .frame(width: 8, height: 8)
                                    Text(service.status.displayName)
                                        .fontWeight(.semibold)
                                        .foregroundColor(.secondary)
                                }

                                if let port = service.port {
                                    Text("•")
                                        .foregroundColor(.secondary)

                                    let active = service.isPortActive ?? false
                                    HStack(spacing: 4) {
                                        Image(systemName: active ? "bolt.fill" : "bolt.slash.fill")
                                            .font(.system(size: 10))
                                        Text(
                                            "Port \(String(port)) (\(active ? "Active" : "Offline"))"
                                        )
                                        .font(.caption)
                                        .fontWeight(.bold)
                                    }
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 2)
                                    .background(
                                        active ? Color.green.opacity(0.15) : Color.red.opacity(0.15)
                                    )
                                    .foregroundColor(active ? .green : .red)
                                    .cornerRadius(4)
                                }
                            }
                        }

                        Spacer()

                        HStack(spacing: 8) {
                            Button(action: {
                                Task { await manager.restart(service: service) }
                            }) {
                                Label("Restart", systemImage: "arrow.clockwise")
                            }
                            .buttonStyle(.bordered)

                            if service.status == .started {
                                Button(
                                    role: .destructive,
                                    action: {
                                        Task { await manager.stop(service: service) }
                                    }
                                ) {
                                    Label("Stop", systemImage: "stop.fill")
                                }
                                .buttonStyle(.borderedProminent)
                            } else {
                                Button(action: {
                                    Task { await manager.start(service: service) }
                                }) {
                                    Label("Start", systemImage: "play.fill")
                                }
                                .buttonStyle(.borderedProminent)
                                .tint(.green)
                            }
                        }
                        .padding(.top, 8)
                    }
                    .padding(20)

                    Divider()

                    Picker("", selection: $activeTab) {
                        Text("Logs 📋").tag(DetailTab.logs)
                        Text("Configuration ⚙️").tag(DetailTab.config)
                    }
                    .pickerStyle(.segmented)
                    .padding(.horizontal, 20)
                    .padding(.vertical, 8)
                    .background(Color(NSColor.windowBackgroundColor).opacity(0.2))

                    Divider()

                    if activeTab == .logs {
                        logsView(service: service)
                    } else {
                        configEditorView(service: service)
                    }
                }
                .navigationTitle(service.name)
                .task(id: "\(service.id)#\(logSource.rawValue)") {
                    logLines.removeAll()
                    pausedBuffer.removeAll()

                    configText = ""
                    originalConfigText = ""
                    configSaveError = nil
                    configSaveSuccess = false

                    if let firstConfig = service.configFiles.first {
                        selectedConfigPath = firstConfig
                        loadConfigContent(at: firstConfig)
                    } else {
                        selectedConfigPath = ""
                    }

                    guard let path = logPath(for: service) else {
                        logLines.append(
                            LogLine(
                                text:
                                    "[Fermenter] Logs are sent to standard launchd logs. Reveal plist to locate logs."
                            ))
                        return
                    }

                    for await line in LogStreamer.streamLogs(from: path) {
                        appendLogLine(LogLine(text: line))
                    }
                }
                .onChange(of: selectedConfigPath) { newPath in
                    if !newPath.isEmpty {
                        loadConfigContent(at: newPath)
                    }
                }
            } else {
                VStack(spacing: 16) {
                    Image(systemName: "leaf.fill")
                        .font(.system(size: 64))
                        .foregroundStyle(
                            .linearGradient(
                                colors: [.green, .emerald], startPoint: .topLeading,
                                endPoint: .bottomTrailing))

                    Text("Select a service to manage")
                        .font(.title2)
                        .fontWeight(.bold)

                    Text(
                        "Choose an active Homebrew service from the sidebar to view status, configuration and real-time logs."
                    )
                    .font(.body)
                    .foregroundColor(.secondary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 40)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .frame(minWidth: 700, minHeight: 480)
        .task {
            manager.startMonitoring()
        }
    }

    @ViewBuilder
    private func logsView(service: BrewService) -> some View {
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text("Config File:")
                        .fontWeight(.semibold)
                        .frame(width: 90, alignment: .leading)
                    if let plist = service.file {
                        Text(plist)
                            .font(.system(.caption, design: .monospaced))
                            .foregroundColor(.secondary)
                            .lineLimit(1)
                            .textSelection(.enabled)
                        Spacer()
                        Button(action: { openFileInFinder(path: plist) }) {
                            Image(systemName: "folder")
                        }
                        .buttonStyle(.plain)
                        .help("Reveal in Finder")
                    } else {
                        Text("None")
                            .foregroundColor(.secondary)
                    }
                }

                HStack {
                    Text("\(logSource.title) Log:")
                        .fontWeight(.semibold)
                        .frame(width: 90, alignment: .leading)
                    if let log = logPath(for: service) {
                        Text(log)
                            .font(.system(.caption, design: .monospaced))
                            .foregroundColor(.secondary)
                            .lineLimit(1)
                            .textSelection(.enabled)
                        Spacer()
                        Button(action: { openFileInFinder(path: log) }) {
                            Image(systemName: "folder")
                        }
                        .buttonStyle(.plain)
                        .help("Reveal in Finder")
                    } else {
                        Text("System log")
                            .foregroundColor(.secondary)
                    }
                }
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 12)
            .background(Color(NSColor.controlBackgroundColor).opacity(0.3))

            Divider()

            VStack(spacing: 0) {
                HStack {
                    Label("Service Output Logs", systemImage: "terminal.fill")
                        .fontWeight(.semibold)

                    Spacer()

                    HStack {
                        Image(systemName: "magnifyingglass")
                            .font(.system(size: 11))
                            .foregroundColor(.secondary)
                        TextField("Search logs...", text: $logSearchText)
                            .textFieldStyle(.plain)
                            .font(.system(size: 12))
                            .frame(width: 150)
                        if !logSearchText.isEmpty {
                            Button(action: { logSearchText = "" }) {
                                Image(systemName: "xmark.circle.fill")
                                    .font(.system(size: 11))
                                    .foregroundColor(.secondary)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(Color(NSColor.controlBackgroundColor))
                    .cornerRadius(6)

                    Picker("", selection: $logSource) {
                        ForEach(LogSource.allCases) { source in
                            Text(source.title).tag(source)
                        }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .frame(width: 140)
                    .help("Choose which log file to stream")

                    Button(action: {
                        isLogStreamingPaused.toggle()
                        if !isLogStreamingPaused { flushPausedBuffer() }
                    }) {
                        Label(
                            isLogStreamingPaused
                                ? (pausedBuffer.isEmpty
                                    ? "Resume" : "Resume (\(pausedBuffer.count))")
                                : "Pause",
                            systemImage: isLogStreamingPaused ? "play.fill" : "pause.fill")
                    }
                    .buttonStyle(.bordered)
                    .help(
                        isLogStreamingPaused
                            ? "Resume — buffered lines will be appended" : "Pause the log view")

                    Button(action: { isWordWrap.toggle() }) {
                        Label("Wrap", systemImage: "text.alignleft")
                            .foregroundColor(isWordWrap ? .accentColor : .secondary)
                    }
                    .buttonStyle(.bordered)
                    .help("Toggle Word Wrap")

                    Button(action: {
                        logLines.removeAll()
                        pausedBuffer.removeAll()
                    }) {
                        Label("Clear", systemImage: "trash")
                    }
                    .buttonStyle(.bordered)
                }
                .padding(.horizontal, 20)
                .padding(.vertical, 8)
                .background(Color(NSColor.windowBackgroundColor).opacity(0.2))

                Divider()

                ScrollViewReader { scrollProxy in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 4) {
                            ForEach(filteredLogLines) { line in
                                Text(line.text)
                                    .font(.system(.caption, design: .monospaced))
                                    .foregroundColor(logLineColor(text: line.text))
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .multilineTextAlignment(.leading)
                                    .lineLimit(isWordWrap ? nil : 1)
                                    .textSelection(.enabled)
                                    .id(line.id)
                            }

                            Spacer()
                                .frame(height: 1)
                                .id("bottom")
                        }
                        .padding(12)
                    }
                    .background(Color.black.opacity(0.92))
                    .cornerRadius(0)
                    .onChange(of: filteredLogLines) { _ in
                        if autoScroll {
                            scrollProxy.scrollTo("bottom", anchor: .bottom)
                        }
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func configEditorView(service: BrewService) -> some View {
        VStack(spacing: 0) {
            if service.configFiles.isEmpty {
                VStack(spacing: 12) {
                    Image(systemName: "doc.text.magnifyingglass")
                        .font(.system(size: 48))
                        .foregroundColor(.secondary)
                    Text("No Configuration Files Detected")
                        .font(.headline)
                    Text(
                        "We checked typical locations under /opt/homebrew/etc/ and plist arguments, but found no config file for this service."
                    )
                    .font(.subheadline)
                    .foregroundColor(.secondary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 40)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                HStack(spacing: 12) {
                    Text("Select File:")
                        .fontWeight(.semibold)

                    Picker("", selection: $selectedConfigPath) {
                        ForEach(service.configFiles, id: \.self) { path in
                            Text(getRelativeConfigName(fullPath: path, serviceName: service.name))
                                .tag(path)
                        }
                    }
                    .frame(width: 250)

                    Spacer()

                    Button(action: { openFileInFinder(path: selectedConfigPath) }) {
                        Image(systemName: "folder")
                        Text("Reveal")
                    }
                    .buttonStyle(.bordered)
                    .help("Reveal in Finder")
                }
                .padding(.horizontal, 20)
                .padding(.vertical, 10)
                .background(Color(NSColor.controlBackgroundColor).opacity(0.2))

                Divider()

                ZStack {
                    SyntaxTextView(text: $configText)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .cornerRadius(0)

                    if let error = configSaveError {
                        VStack {
                            HStack {
                                Image(systemName: "exclamationmark.triangle.fill")
                                Text(error)
                                    .font(.caption)
                                Spacer()
                                Button(action: { configSaveError = nil }) {
                                    Image(systemName: "xmark")
                                }
                                .buttonStyle(.plain)
                            }
                            .padding(10)
                            .background(Color.red.opacity(0.9))
                            .foregroundColor(.white)
                            .cornerRadius(6)
                            .padding(16)
                            Spacer()
                        }
                    } else if configSaveSuccess {
                        VStack {
                            HStack {
                                Image(systemName: "checkmark.circle.fill")
                                Text("Configuration saved successfully!")
                                    .font(.caption)
                                    .fontWeight(.semibold)
                                Spacer()
                                Button(action: { configSaveSuccess = false }) {
                                    Image(systemName: "xmark")
                                }
                                .buttonStyle(.plain)
                            }
                            .padding(10)
                            .background(Color.green.opacity(0.9))
                            .foregroundColor(.white)
                            .cornerRadius(6)
                            .padding(16)
                            Spacer()
                        }
                    }
                }

                Divider()

                HStack {
                    let hasChanges = configText != originalConfigText && !configText.isEmpty
                    if hasChanges {
                        Text("⚠️ Unsaved changes detected")
                            .font(.caption)
                            .foregroundColor(.orange)
                            .fontWeight(.medium)
                    } else {
                        Text("Saved")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }

                    Spacer()

                    if isConfigSaving {
                        ProgressView()
                            .controlSize(.small)
                            .padding(.trailing, 8)
                    }

                    Button("Save") {
                        Task { _ = await saveConfigContent() }
                    }
                    .buttonStyle(.bordered)
                    .disabled(!hasChanges || isConfigSaving)

                    Button("Save & Restart") {
                        Task {
                            if await saveConfigContent() {
                                await manager.restart(service: service)
                            }
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(!hasChanges || isConfigSaving)
                }
                .padding(.horizontal, 20)
                .padding(.vertical, 12)
                .background(Color(NSColor.windowBackgroundColor).opacity(0.3))
            }
        }
    }

    private func loadConfigContent(at path: String) {
        do {
            let content = try BrewServiceManager.readConfigFile(at: path)
            self.configText = content
            self.originalConfigText = content
            self.configSaveError = nil
            self.configSaveSuccess = false
        } catch {
            self.configText = ""
            self.originalConfigText = ""
            self.configSaveError = "Failed to read configuration: \(error.localizedDescription)"
        }
    }

    @discardableResult
    private func saveConfigContent() async -> Bool {
        guard !selectedConfigPath.isEmpty else { return false }
        isConfigSaving = true
        configSaveError = nil
        configSaveSuccess = false

        let path = selectedConfigPath
        let textToSave = configText

        defer { isConfigSaving = false }

        do {
            try await Task.detached {
                try BrewServiceManager.saveConfigFile(at: path, content: textToSave)
            }.value
            originalConfigText = textToSave
            configSaveSuccess = true
            return true
        } catch {
            configSaveError = "Failed to save: \(error.localizedDescription)"
            return false
        }
    }

    private func getRelativeConfigName(fullPath: String, serviceName: String) -> String {
        let filename = (fullPath as NSString).lastPathComponent
        if fullPath.contains("/nginx/servers/") || fullPath.contains("/servers/") {
            return "servers/\(filename)"
        }
        return filename
    }

    private func statusColor(for status: ServiceStatus) -> Color {
        switch status {
        case .started: return .green
        case .stopped, .none: return .gray
        case .error: return .red
        case .unknown, .other: return .orange
        }
    }

    private func logLineColor(text: String) -> Color {
        let lower = text.lowercased()
        if lower.contains("error") || lower.contains("fail") || lower.contains("fatal")
            || lower.contains("crit")
        {
            return .red
        } else if lower.contains("warn") || lower.contains("alert") {
            return .yellow
        } else if lower.contains("info") {
            return .cyan
        } else {
            return .white
        }
    }

    private func openFileInFinder(path: String) {
        let url = URL(fileURLWithPath: path)
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }
}
