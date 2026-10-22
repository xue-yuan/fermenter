import AppKit
import Foundation
import Observation

enum SettingsKey {
    static let refreshInterval = "refreshInterval"
    static let notificationsEnabled = "notificationsEnabled"
    static let showDashboardOnLaunch = "showDashboardOnLaunch"
    static let hiddenServices = "hiddenServices"
    static let notifyOnCrash = "notifyOnCrash"
    static let notifyOnUnexpectedStop = "notifyOnUnexpectedStop"
    static let notifyOnRestart = "notifyOnRestart"
    static let showRunningCount = "showRunningCountInMenuBar"

    static let defaultRefreshInterval: Double = 3
}

struct RestartTracker {
    enum Decision: Equatable {
        case notifyRestart
        case notifyCrashLoop(restarts: Int)
        case suppress
    }

    static let historyWindow: TimeInterval = 600
    static let loopWindow: TimeInterval = 300
    static let loopThreshold = 3

    private var history: [String: [Date]] = [:]
    private var lastLoopAlert: [String: Date] = [:]

    mutating func recordRestart(of name: String, at now: Date = Date()) -> Decision {
        var events = (history[name] ?? []).filter { now.timeIntervalSince($0) < Self.historyWindow }
        events.append(now)
        history[name] = events

        let recent = events.filter { now.timeIntervalSince($0) < Self.loopWindow }.count
        if recent >= Self.loopThreshold {
            if let last = lastLoopAlert[name], now.timeIntervalSince(last) < Self.historyWindow {
                return .suppress
            }
            lastLoopAlert[name] = now
            return .notifyCrashLoop(restarts: recent)
        }
        return events.count == 1 ? .notifyRestart : .suppress
    }
}

struct ActionFailure: Identifiable, Equatable {
    let id = UUID()
    let serviceName: String?
    let message: String
}

enum UISurface: Hashable {
    case menu
    case dashboard
}

@MainActor
@Observable
public final class BrewServiceManager {
    public private(set) var services: [BrewService] = []
    public private(set) var metrics: [String: ServiceMetrics] = [:]
    public private(set) var isRefreshing = false
    public private(set) var hasLoadedOnce = false
    public private(set) var pendingServices: Set<String> = []
    public private(set) var isBulkOperationRunning = false
    public private(set) var hiddenServiceNames: Set<String>
    public var syncError: String?
    var actionFailure: ActionFailure?

    public let isBrewInstalled = BrewCLI.isInstalled

    public var hasErrorService: Bool {
        services.contains { $0.status == .error && !hiddenServiceNames.contains($0.name) }
    }

    public var isBusy: Bool { isBulkOperationRunning || !pendingServices.isEmpty }

    public var runningCount: Int { services.filter { $0.status == .started }.count }

    public var menuBarServices: [BrewService] {
        services.filter { !hiddenServiceNames.contains($0.name) }
    }

    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private var monitorTask: Task<Void, Never>?
    @ObservationIgnored private var refreshTask: Task<Void, Never>?
    @ObservationIgnored private var refreshRequested = false
    @ObservationIgnored private var lastFullRefresh = Date.distantPast
    @ObservationIgnored private var launchdSnapshot: [String: LaunchdJob] = [:]
    @ObservationIgnored private var cpuBaselines: [String: CPUBaseline] = [:]
    @ObservationIgnored private var lastUserAction: [String: Date] = [:]
    @ObservationIgnored private var visibleSurfaces: Set<UISurface> = []
    @ObservationIgnored private var wakeObserver: NSObjectProtocol?
    @ObservationIgnored private var restartTracker = RestartTracker()
    @ObservationIgnored private var deduplicatedMemory: [String: DeduplicatedMemory] = [:]
    @ObservationIgnored private var deduplicationInFlight: Set<String> = []
    @ObservationIgnored private var deduplicationFailedAt: [String: Date] = [:]
    @ObservationIgnored var notifier: ServiceNotifier?

    private struct DeduplicatedMemory {
        let rootPID: Int32
        let bytes: UInt64
        let measuredAt: Date
    }

    private struct CPUBaseline {
        let pid: Int32
        let cpuNanoseconds: UInt64
        let instant: ContinuousClock.Instant
    }

    private var isUIVisible: Bool { !visibleSurfaces.isEmpty }

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        defaults.register(defaults: [
            SettingsKey.refreshInterval: SettingsKey.defaultRefreshInterval,
            SettingsKey.notificationsEnabled: true,
            SettingsKey.notifyOnCrash: true,
            SettingsKey.notifyOnUnexpectedStop: true,
            SettingsKey.notifyOnRestart: true,
            SettingsKey.showDashboardOnLaunch: true,
            SettingsKey.showRunningCount: true,
        ])
        hiddenServiceNames = Set(defaults.stringArray(forKey: SettingsKey.hiddenServices) ?? [])
    }

    // MARK: - Monitoring

    public func startMonitoring() {
        guard monitorTask == nil else { return }

        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in await self?.refreshServices() }
        }

        monitorTask = Task { [weak self] in
            await self?.refreshServices()
            while !Task.isCancelled {
                let interval = self?.pollInterval ?? SettingsKey.defaultRefreshInterval
                try? await Task.sleep(for: .seconds(interval))
                guard let self, !Task.isCancelled else { return }
                await self.pollTick()
            }
        }
    }

    public func stopMonitoring() {
        monitorTask?.cancel()
        monitorTask = nil
        if let wakeObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(wakeObserver)
        }
        wakeObserver = nil
    }

    func setSurface(_ surface: UISurface, visible: Bool) {
        let wasVisible = isUIVisible
        if visible {
            visibleSurfaces.insert(surface)
        } else {
            visibleSurfaces.remove(surface)
        }
        guard visible, !wasVisible, hasLoadedOnce else { return }
        Task {
            if Date().timeIntervalSince(lastFullRefresh) > 15 {
                await refreshServices()
            } else {
                await updateLiveDetails(jobs: await currentJobs(for: services))
            }
        }
    }

    private var pollInterval: Double {
        let configured = max(1, defaults.double(forKey: SettingsKey.refreshInterval))
        return isUIVisible ? configured : max(configured * 3, 15)
    }

    private var fullRefreshInterval: TimeInterval { isUIVisible ? 60 : 180 }

    private func pollTick() async {
        guard isBrewInstalled else { return }
        if Date().timeIntervalSince(lastFullRefresh) >= fullRefreshInterval {
            await refreshServices()
            return
        }
        guard let jobs = await currentJobs(for: services) else { return }
        if homebrewJobs(in: jobs, services: services) != launchdSnapshot {
            await refreshServices()
        } else if isUIVisible {
            await updateLiveDetails(jobs: jobs)
        }
    }

    // MARK: - Refresh
    public func refreshServices() async {
        refreshRequested = true
        if let refreshTask {
            await refreshTask.value
            return
        }
        let task = Task { [weak self] in
            guard let self else { return }
            while self.refreshRequested {
                self.refreshRequested = false
                await self.performRefresh()
            }
            self.refreshTask = nil
        }
        refreshTask = task
        await task.value
    }

    private func performRefresh() async {
        defer {
            hasLoadedOnce = true
            lastFullRefresh = Date()
        }
        guard isBrewInstalled else {
            syncError = "Homebrew was not found at \(BrewCLI.brewPath)."
            return
        }

        isRefreshing = true
        defer { isRefreshing = false }

        do {
            var fetched = try await BrewCLI.fetchServices()
            let jobs = await currentJobs(for: fetched) ?? [:]

            for index in fetched.indices {
                if fetched[index].isRoot, let job = jobs[fetched[index].launchdLabel] {
                    Self.applySystemJob(job, to: &fetched[index])
                } else if fetched[index].pid == nil {
                    fetched[index].pid = jobs[fetched[index].launchdLabel]?.pid
                }
            }

            let samples = await Self.sample(fetched)
            fetched = await Self.resolveNetwork(for: fetched, samples: samples)
            fetched.sort { $0.name.localizedStandardCompare($1.name) == .orderedAscending }

            notifyTransitions(from: services, to: fetched)
            if fetched != services { services = fetched }
            updateMetrics(from: samples)
            launchdSnapshot = homebrewJobs(in: jobs, services: fetched)
            if syncError != nil { syncError = nil }
        } catch {
            syncError = error.localizedDescription
        }
    }

    private func updateLiveDetails(jobs: [String: LaunchdJob]?) async {
        var current = services
        if let jobs {
            for index in current.indices {
                guard let job = jobs[current[index].launchdLabel] else { continue }
                if current[index].isRoot {
                    Self.applySystemJob(job, to: &current[index])
                } else {
                    current[index].pid = job.pid
                }
            }
        }
        let samples = await Self.sample(current)
        current = await Self.resolveNetwork(for: current, samples: samples)
        guard current.map(\.name) == services.map(\.name) else { return }
        if current != services { services = current }
        updateMetrics(from: samples)
    }

    private func currentJobs(for services: [BrewService]) async -> [String: LaunchdJob]? {
        guard var jobs = try? await Launchctl.listJobs() else { return nil }
        for service in services where service.isRoot {
            if let job = await SystemTools.systemDaemonJob(label: service.launchdLabel) {
                jobs[service.launchdLabel] = job
            }
        }
        return jobs
    }

    private static func applySystemJob(_ job: LaunchdJob, to service: inout BrewService) {
        if let pid = job.pid {
            service.pid = pid
            service.status = .started
        } else if let exit = job.lastExitStatus, exit != 0 {
            service.pid = nil
            service.status = .error
            service.exitCode = Int(exit)
        }
    }

    private func homebrewJobs(in jobs: [String: LaunchdJob], services: [BrewService]) -> [String: LaunchdJob] {
        let known = Set(services.map(\.launchdLabel))
        return jobs.filter { known.contains($0.key) || Launchctl.isHomebrewLabel($0.key) }
    }

    private struct SampleTarget: Sendable {
        let name: String
        let pid: Int32
    }

    private static func sample(_ services: [BrewService]) async -> [String: ProcessSample] {
        let targets = services.compactMap { service -> SampleTarget? in
            guard let pid = service.pid, pid > 0 else { return nil }
            return SampleTarget(name: service.name, pid: pid)
        }
        guard !targets.isEmpty else { return [:] }
        var result = await Task.detached(priority: .utility) {
            var result: [String: ProcessSample] = [:]
            for target in targets {
                result[target.name] = ProcessInspector.sample(rootPID: target.pid)
            }
            return result
        }.value

        let foreign = targets.filter { result[$0.name] == nil }
        if !foreign.isEmpty {
            let samples = await ProcessInspector.sampleForeign(rootPIDs: foreign.map(\.pid))
            for target in foreign {
                result[target.name] = samples[target.pid]
            }
        }
        return result
    }

    private static func resolveNetwork(
        for services: [BrewService], samples: [String: ProcessSample]
    ) async -> [BrewService] {
        var resolved = services
        var probes: [(index: Int, port: UInt16)] = []

        for index in resolved.indices {
            let service = resolved[index]
            let defaultPort = ServiceCatalog.defaultPort(for: service)
            if let sample = samples[service.name] {
                let ports = sample.listeningPorts
                resolved[index].ports = ports
                resolved[index].port =
                    defaultPort.flatMap { ports.contains($0) ? $0 : nil } ?? ports.first ?? defaultPort
                resolved[index].isPortActive = resolved[index].port == nil ? nil : !ports.isEmpty
            } else {
                resolved[index].ports = []
                resolved[index].port = defaultPort
                resolved[index].isPortActive = defaultPort == nil ? nil : false
                if let defaultPort, service.status == .started {
                    probes.append((index, defaultPort))
                }
            }
        }

        guard !probes.isEmpty else { return resolved }
        let results = await withTaskGroup(of: (Int, Bool).self) { group in
            for probe in probes {
                group.addTask { (probe.index, await PortProbe.isOpen(port: probe.port)) }
            }
            var collected: [(Int, Bool)] = []
            for await result in group { collected.append(result) }
            return collected
        }
        for (index, open) in results {
            resolved[index].isPortActive = open
            if open, let port = resolved[index].port { resolved[index].ports = [port] }
        }
        return resolved
    }

    private func updateMetrics(from samples: [String: ProcessSample]) {
        let now = ContinuousClock.now
        var updated: [String: ServiceMetrics] = [:]
        for service in services {
            guard let sample = samples[service.name], let pid = service.pid else { continue }
            var cpu: Double?
            if let baseline = cpuBaselines[service.name], baseline.pid == pid {
                let elapsed = now - baseline.instant
                let seconds =
                    Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18
                if seconds > 0.25, sample.cpuTimeNanoseconds >= baseline.cpuNanoseconds {
                    cpu = Double(sample.cpuTimeNanoseconds - baseline.cpuNanoseconds) / 1e9 / seconds * 100
                }
            }
            cpuBaselines[service.name] = CPUBaseline(
                pid: pid, cpuNanoseconds: sample.cpuTimeNanoseconds, instant: now)

            var memory = sample.memoryBytes
            var accuracy = sample.memoryAccuracy
            if accuracy == .upperBound {
                if let cached = deduplicatedMemory[service.name], cached.rootPID == pid {
                    memory = cached.bytes
                    accuracy = .deduplicated
                    if Date().timeIntervalSince(cached.measuredAt) > 30 {
                        scheduleDeduplication(for: service.name, rootPID: pid, pids: sample.pids)
                    }
                } else {
                    scheduleDeduplication(for: service.name, rootPID: pid, pids: sample.pids)
                }
            }

            updated[service.name] = ServiceMetrics(
                cpuPercent: cpu ?? metrics[service.name]?.cpuPercent,
                memoryBytes: memory,
                memoryAccuracy: accuracy,
                processCount: sample.processCount,
                startDate: sample.startDate)
        }
        cpuBaselines = cpuBaselines.filter { updated[$0.key] != nil }
        deduplicatedMemory = deduplicatedMemory.filter { updated[$0.key] != nil }
        if updated != metrics { metrics = updated }
    }

    private func scheduleDeduplication(for name: String, rootPID: Int32, pids: [Int32]) {
        guard isUIVisible, SystemTools.isFootprintAvailable, !deduplicationInFlight.contains(name) else {
            return
        }
        if let failed = deduplicationFailedAt[name], Date().timeIntervalSince(failed) < 300 { return }
        deduplicationInFlight.insert(name)

        Task {
            let bytes = await SystemTools.deduplicatedFootprint(pids: pids)
            deduplicationInFlight.remove(name)
            guard let bytes else {
                deduplicationFailedAt[name] = Date()
                return
            }
            deduplicatedMemory[name] = DeduplicatedMemory(rootPID: rootPID, bytes: bytes, measuredAt: Date())
            guard var current = metrics[name], services.first(where: { $0.name == name })?.pid == rootPID
            else { return }
            current.memoryBytes = bytes
            current.memoryAccuracy = .deduplicated
            metrics[name] = current
        }
    }

    // MARK: - Notifications

    private func notifyTransitions(from old: [BrewService], to new: [BrewService]) {
        guard hasLoadedOnce, let notifier, defaults.bool(forKey: SettingsKey.notificationsEnabled)
        else { return }
        let previous = Dictionary(old.map { ($0.name, $0) }, uniquingKeysWith: { first, _ in first })
        let now = Date()

        for service in new where !hiddenServiceNames.contains(service.name) {
            guard let before = previous[service.name] else { continue }
            if let acted = lastUserAction[service.name], now.timeIntervalSince(acted) < 30 { continue }

            if service.status == .error, before.status != .error {
                guard defaults.bool(forKey: SettingsKey.notifyOnCrash) else { continue }
                let detail = service.exitCode.map { "It exited with status \($0)." } ?? "It exited unexpectedly."
                notifier.post(
                    title: "\(service.name) crashed", body: "\(detail) Click to view its logs.",
                    serviceName: service.name)
            } else if before.status == .started, service.status.isStopped {
                guard defaults.bool(forKey: SettingsKey.notifyOnUnexpectedStop) else { continue }
                notifier.post(
                    title: "\(service.name) stopped",
                    body: "The service stopped without Fermenter asking it to.",
                    serviceName: service.name)
            } else if before.status == .started, service.status == .started,
                let oldPID = before.pid, let newPID = service.pid, oldPID != newPID
            {
                let decision = restartTracker.recordRestart(of: service.name, at: now)
                guard defaults.bool(forKey: SettingsKey.notifyOnRestart) else { continue }
                switch decision {
                case .notifyRestart:
                    notifier.post(
                        title: "\(service.name) was restarted by launchd",
                        body: "The process exited and launchd started it again (PID \(newPID)).",
                        serviceName: service.name)
                case .notifyCrashLoop(let restarts):
                    notifier.post(
                        title: "\(service.name) keeps crashing",
                        body: "launchd has restarted it \(restarts) times in the last 5 minutes. Check its logs.",
                        serviceName: service.name)
                case .suppress:
                    break
                }
            }
        }
    }

    // MARK: - Actions

    public func start(service: BrewService) async {
        await perform(service.status == .error ? .restart : .start, on: service)
    }

    public func stop(service: BrewService) async {
        await perform(.stop, on: service)
    }

    public func restart(service: BrewService) async {
        await perform(.restart, on: service)
    }

    public func perform(_ action: ServiceAction, on service: BrewService) async {
        guard !pendingServices.contains(service.name) else { return }
        if actionFailure?.serviceName == service.name { actionFailure = nil }

        let failure = await execute(action, on: service)
        await refreshServices()
        if let failure {
            actionFailure = ActionFailure(serviceName: service.name, message: failure)
        }
    }

    public func startAll() async {
        await performBulk(.start, targets: services.filter { $0.status.isStopped })
    }

    public func stopAll() async {
        await performBulk(.stop, targets: services.filter { $0.status == .started || $0.status == .error })
    }

    private func performBulk(_ action: ServiceAction, targets: [BrewService]) async {
        let targets = targets.filter { !$0.isRoot && !hiddenServiceNames.contains($0.name) }
        guard !isBulkOperationRunning, !targets.isEmpty else { return }
        isBulkOperationRunning = true
        actionFailure = nil

        var failures: [String] = []
        for service in targets {
            if let failure = await execute(action, on: service) {
                failures.append("\(service.name): \(failure)")
            }
        }

        isBulkOperationRunning = false
        await refreshServices()
        if !failures.isEmpty {
            actionFailure = ActionFailure(serviceName: nil, message: failures.joined(separator: "\n"))
        }
    }

    private func execute(_ action: ServiceAction, on service: BrewService) async -> String? {
        guard !pendingServices.contains(service.name) else { return nil }
        pendingServices.insert(service.name)
        lastUserAction[service.name] = Date()
        defer {
            pendingServices.remove(service.name)
            lastUserAction[service.name] = Date()
        }
        do {
            try await BrewCLI.perform(action, service: service.name, asRoot: service.isRoot)
            return nil
        } catch CommandError.cancelledByUser {
            return nil
        } catch {
            return error.localizedDescription
        }
    }

    // MARK: - Hidden services

    func isHidden(_ service: BrewService) -> Bool { hiddenServiceNames.contains(service.name) }

    func setHidden(_ hidden: Bool, for name: String) {
        if hidden {
            hiddenServiceNames.insert(name)
        } else {
            hiddenServiceNames.remove(name)
        }
        defaults.set(hiddenServiceNames.sorted(), forKey: SettingsKey.hiddenServices)
    }
}
