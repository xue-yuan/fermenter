import SwiftUI

public struct DashboardView: View {
    let manager: BrewServiceManager
    let editor: ConfigEditorModel
    @State private var selectedServiceID: String?
    @State private var searchText = ""
    @State private var pendingSelection: PendingSelection?
    @AppStorage(SettingsKey.showDashboardOnLaunch) private var showOnLaunch = true
    @Environment(\.openWindow) private var openWindow
    @Environment(\.dismissWindow) private var dismissWindow

    private struct PendingSelection: Equatable {
        let id: String?
    }

    init(manager: BrewServiceManager, editor: ConfigEditorModel) {
        self.manager = manager
        self.editor = editor
    }

    private var selectedService: BrewService? {
        manager.services.first(where: { $0.id == selectedServiceID })
    }

    private var filteredServices: [BrewService] {
        guard !searchText.isEmpty else { return manager.services }
        return manager.services.filter { $0.name.localizedCaseInsensitiveContains(searchText) }
    }

    private var guardedSelection: Binding<String?> {
        Binding(
            get: { selectedServiceID },
            set: { newValue in
                guard newValue != selectedServiceID else { return }
                if editor.isDirty {
                    pendingSelection = PendingSelection(id: newValue)
                } else {
                    selectedServiceID = newValue
                }
            })
    }

    public var body: some View {
        NavigationSplitView {
            sidebar
                .navigationSplitViewColumnWidth(min: 220, ideal: 250, max: 360)
        } detail: {
            detail
        }
        .searchable(text: $searchText, placement: .sidebar, prompt: "Filter services")
        .frame(minWidth: 760, minHeight: 500)
        .background(WindowEditedMarker(isEdited: editor.isDirty))
        .alert(
            "Discard unsaved changes?",
            isPresented: Binding(
                get: { pendingSelection != nil }, set: { if !$0 { pendingSelection = nil } })
        ) {
            Button("Discard", role: .destructive) {
                editor.discardChanges()
                selectedServiceID = pendingSelection?.id
                pendingSelection = nil
            }
            Button("Cancel", role: .cancel) { pendingSelection = nil }
        } message: {
            Text("You have unsaved configuration changes for \(editor.serviceName ?? "this service").")
        }
        .onAppear {
            let router = AppRouter.shared
            router.register(openWindow: openWindow)
            if !router.didHandleLaunch {
                router.didHandleLaunch = true
                if !showOnLaunch, router.requestedServiceName == nil {
                    Task { dismissWindow(id: "dashboard") }
                    return
                }
            }
            router.windowDidAppear("dashboard")
            manager.setSurface(.dashboard, visible: true)
            if editor.isDirty, selectedServiceID == nil {
                selectedServiceID = editor.serviceName
            }
            consumeRequestedSelection()
        }
        .onDisappear {
            manager.setSurface(.dashboard, visible: false)
            AppRouter.shared.windowDidDisappear("dashboard")
        }
        .onChange(of: AppRouter.shared.requestedServiceName) {
            consumeRequestedSelection()
        }
    }

    private func consumeRequestedSelection() {
        guard let name = AppRouter.shared.requestedServiceName else { return }
        AppRouter.shared.requestedServiceName = nil
        guardedSelection.wrappedValue = name
    }

    // MARK: - Sidebar

    private var sidebar: some View {
        VStack(spacing: 0) {
            if let error = manager.syncError {
                Banner(style: .error, title: "Couldn't read services", message: error)
                    .padding(8)
            }

            if !manager.hasLoadedOnce {
                VStack(spacing: 12) {
                    ProgressView().controlSize(.small)
                    Text("Scanning services…")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if manager.services.isEmpty {
                VStack(spacing: 8) {
                    Text(manager.isBrewInstalled ? "No services found" : "Homebrew not found")
                        .font(.callout)
                        .fontWeight(.medium)
                    Text(
                        manager.isBrewInstalled
                            ? "Formulae that ship a service (redis, postgresql, nginx…) appear here once installed."
                            : "Install Homebrew from brew.sh, then relaunch Fermenter."
                    )
                    .font(.caption)
                    .multilineTextAlignment(.center)
                }
                .foregroundStyle(.secondary)
                .padding()
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List(selection: guardedSelection) {
                    ForEach(filteredServices) { service in
                        SidebarRow(
                            service: service,
                            metrics: manager.metrics[service.name],
                            isPending: manager.pendingServices.contains(service.name),
                            isHidden: manager.isHidden(service)
                        )
                        .tag(service.id)
                        .contextMenu {
                            ServiceActionsMenu(service: service, manager: manager)
                        }
                    }
                }
            }

            Divider()
            HStack(spacing: 16) {
                Button {
                    Task { await manager.startAll() }
                } label: {
                    Image(systemName: "play.fill")
                }
                .foregroundStyle(.green)
                .help("Start all stopped services (skips hidden and root services)")
                .disabled(manager.isBulkOperationRunning)

                Button {
                    Task { await manager.stopAll() }
                } label: {
                    Image(systemName: "stop.fill")
                }
                .foregroundStyle(.red)
                .help("Stop all running services (skips hidden and root services)")
                .disabled(manager.isBulkOperationRunning)

                Button {
                    Task { await manager.refreshServices() }
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .help("Refresh (⌘R)")
                .disabled(manager.isRefreshing)

                Spacer()

                if manager.isRefreshing || manager.isBusy {
                    ProgressView()
                        .controlSize(.small)
                }
            }
            .buttonStyle(.plain)
            .padding(.horizontal, 15)
            .padding(.vertical, 10)
        }
        .navigationTitle("Services")
    }

    // MARK: - Detail

    @ViewBuilder
    private var detail: some View {
        if !manager.hasLoadedOnce {
            VStack(spacing: 16) {
                ProgressView()
                    .controlSize(.large)
                Text("Scanning Homebrew environment…")
                    .font(.headline)
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if let service = selectedService {
            ServiceDetailView(
                service: service,
                metrics: manager.metrics[service.name],
                manager: manager,
                editor: editor)
        } else {
            VStack(spacing: 16) {
                Image(systemName: "leaf.fill")
                    .font(.system(size: 64))
                    .foregroundStyle(
                        .linearGradient(
                            colors: [.green, .emerald], startPoint: .topLeading,
                            endPoint: .bottomTrailing))

                Text("Select a service")
                    .font(.title2)
                    .fontWeight(.bold)

                Text(
                    "Choose a Homebrew service from the sidebar to see its status, resource usage, logs and configuration."
                )
                .font(.body)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 40)

                if manager.services.count > 0 {
                    Text("\(manager.runningCount) of \(manager.services.count) services running")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }
}

private struct SidebarRow: View {
    let service: BrewService
    let metrics: ServiceMetrics?
    let isPending: Bool
    let isHidden: Bool

    var body: some View {
        HStack(spacing: 8) {
            StatusDot(status: service.status)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 4) {
                    Text(service.name)
                        .font(.system(size: 13, weight: .semibold))
                        .lineLimit(1)
                    if service.isRoot {
                        Image(systemName: "lock.fill")
                            .font(.system(size: 9))
                            .foregroundStyle(.secondary)
                    }
                    if isHidden {
                        Image(systemName: "eye.slash")
                            .font(.system(size: 9))
                            .foregroundStyle(.secondary)
                            .help("Hidden from the menu bar and bulk actions")
                    }
                }
                Text(subtitle)
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 0)
            if isPending {
                ProgressView().controlSize(.mini)
            }
        }
        .padding(.vertical, 2)
    }

    private var subtitle: String {
        var parts: [String] = []
        if let port = service.port, service.isPortActive == true { parts.append(":\(port)") }
        if service.status == .started, let metrics {
            parts.append(Format.memory(metrics))
        } else {
            parts.append(service.statusDescription)
        }
        return parts.joined(separator: " · ")
    }
}
