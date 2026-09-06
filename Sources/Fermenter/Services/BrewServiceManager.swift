import Foundation
import Network

@MainActor
public class BrewServiceManager: ObservableObject {
    @Published public var services: [BrewService] = []
    @Published public var isRefreshing: Bool = false
    @Published public var isBusy: Bool = false
    @Published public var errorMessage: String? = nil
    @Published public var hasLoadedOnce: Bool = false

    public var hasErrorService: Bool {
        services.contains { $0.status == .error }
    }

    public var isWorking: Bool { isRefreshing || isBusy }

    private var isRefreshInFlight = false
    private var monitorTask: Task<Void, Never>?

    private static let defaultPorts: [String: UInt16] = [
        "redis": 6379,
        "postgresql": 5432,
        "mysql": 3306,
        "mariadb": 3306,
        "mongodb-community": 27017,
        "nginx": 8080,
        "httpd": 8080,
        "rabbitmq": 5672,
        "memcached": 11211,
        "elasticsearch": 9200,
        "influxdb": 8086,
    ]

    nonisolated static let brewPath: String = findBrewPath()

    nonisolated static let brewPrefix: String = {
        let binDir = (brewPath as NSString).deletingLastPathComponent
        return (binDir as NSString).deletingLastPathComponent
    }()

    public init() {}

    nonisolated private static func findBrewPath() -> String {
        let fm = FileManager.default

        if let prefix = ProcessInfo.processInfo.environment["HOMEBREW_PREFIX"], !prefix.isEmpty {
            let candidate = (prefix as NSString).appendingPathComponent("bin/brew")
            if fm.isExecutableFile(atPath: candidate) { return candidate }
        }

        let candidates = [
            "/opt/homebrew/bin/brew",  // Apple silicon
            "/usr/local/bin/brew",  // Intel
            "/home/linuxbrew/.linuxbrew/bin/brew",
        ]
        for candidate in candidates where fm.isExecutableFile(atPath: candidate) {
            return candidate
        }

        return "/opt/homebrew/bin/brew"
    }

    public func startMonitoring(interval: TimeInterval = 10) {
        guard monitorTask == nil else { return }
        monitorTask = Task { [weak self] in
            while !Task.isCancelled {
                await self?.refreshServices()
                try? await Task.sleep(nanoseconds: UInt64(interval * 1_000_000_000))
            }
        }
    }

    public func stopMonitoring() {
        monitorTask?.cancel()
        monitorTask = nil
    }

    public func refreshServices() async {
        guard !isRefreshInFlight else { return }
        isRefreshInFlight = true
        isRefreshing = true

        do {
            let jsonString = try await runBrew(arguments: ["services", "list", "--json"])
            guard let jsonData = jsonString.data(using: .utf8) else {
                throw NSError(
                    domain: "Fermenter", code: 1,
                    userInfo: [NSLocalizedDescriptionKey: "Failed to decode brew services output."])
            }

            var decodedServices = try JSONDecoder().decode([BrewService].self, from: jsonData)

            let pids = await fetchLaunchdPIDs()

            await withTaskGroup(of: (Int, UInt16?, Bool).self) { group in
                for i in 0..<decodedServices.count {
                    let service = decodedServices[i]
                    let label = "homebrew.mxcl.\(service.name)"
                    let pid = pids[label]

                    let baseName = service.name.components(separatedBy: "@").first ?? service.name
                    let defaultPort = Self.defaultPorts[baseName]

                    let idx = i
                    group.addTask {
                        var resolvedPort: UInt16? = defaultPort
                        var active = false

                        if let pid = pid {
                            let openPorts = await Self.fetchPortsForPID(pid: pid)
                            if let firstPort = openPorts.first {
                                resolvedPort = firstPort
                                active = true
                            } else {
                                if let portToCheck = defaultPort {
                                    active = await Self.isPortOpen(port: portToCheck)
                                }
                            }
                        } else {
                            active = false
                        }

                        return (idx, resolvedPort, active)
                    }
                }

                for await (idx, resolvedPort, active) in group {
                    decodedServices[idx].port = resolvedPort
                    decodedServices[idx].isPortActive = active
                }
            }

            for i in 0..<decodedServices.count {
                var service = decodedServices[i]
                var parsedPlist: [String: Any]? = nil

                if let plistPath = service.file, !plistPath.isEmpty {
                    let expandedPath = (plistPath as NSString).expandingTildeInPath
                    let url = URL(fileURLWithPath: expandedPath)

                    if FileManager.default.fileExists(atPath: url.path) {
                        if let data = try? Data(contentsOf: url),
                            let plist = try? PropertyListSerialization.propertyList(
                                from: data, options: [], format: nil) as? [String: Any]
                        {
                            parsedPlist = plist

                            if let stdout = plist["StandardOutPath"] as? String {
                                service.stdoutLogPath = (stdout as NSString).expandingTildeInPath
                            }
                            if let stderr = plist["StandardErrorPath"] as? String {
                                service.stderrLogPath = (stderr as NSString).expandingTildeInPath
                            }
                        }
                    }
                }

                if service.stdoutLogPath == nil {
                    service.stdoutLogPath = "\(Self.brewPrefix)/var/log/\(service.name).log"
                }
                if service.stderrLogPath == nil {
                    service.stderrLogPath = "\(Self.brewPrefix)/var/log/\(service.name).err"
                }

                if let mainConfig = Self.resolveConfigPath(for: service, plist: parsedPlist) {
                    service.configFiles = Self.findIncludedConfigFiles(mainConfigPath: mainConfig)
                }

                decodedServices[i] = service
            }

            self.services = decodedServices.sorted { $0.name < $1.name }
            self.errorMessage = nil
        } catch {
            self.errorMessage = error.localizedDescription
        }

        hasLoadedOnce = true
        isRefreshing = false
        isRefreshInFlight = false
    }

    public func start(service: BrewService) async {
        await runServiceCommand(command: "start", for: service)
    }

    public func stop(service: BrewService) async {
        await runServiceCommand(command: "stop", for: service)
    }

    public func restart(service: BrewService) async {
        await runServiceCommand(command: "restart", for: service)
    }
    public func startAll() async {
        let stopped = services.filter { $0.status == .stopped || $0.status == .none }
        guard !stopped.isEmpty else { return }

        isBusy = true
        errorMessage = nil

        for service in stopped {
            if let idx = services.firstIndex(where: { $0.id == service.id }) {
                services[idx].status = .started
            }
        }

        let failures = await runBrewForEach(services: stopped, command: "start")

        isBusy = false
        await refreshServices()
        reportFailures(failures)
    }

    public func stopAll() async {
        let started = services.filter { $0.status == .started }
        guard !started.isEmpty else { return }

        isBusy = true
        errorMessage = nil

        for service in started {
            if let idx = services.firstIndex(where: { $0.id == service.id }) {
                services[idx].status = .stopped
            }
        }

        let failures = await runBrewForEach(services: started, command: "stop")

        isBusy = false
        await refreshServices()
        reportFailures(failures)
    }

    private func runBrewForEach(services list: [BrewService], command: String) async -> [String] {
        await withTaskGroup(of: String?.self) { group in
            for service in list {
                group.addTask {
                    do {
                        _ = try await self.runBrew(
                            arguments: ["services", command, service.name])
                        return nil
                    } catch {
                        return "\(service.name): \(error.localizedDescription)"
                    }
                }
            }

            var failures: [String] = []
            for await failure in group {
                if let failure { failures.append(failure) }
            }
            return failures.sorted()
        }
    }

    private func reportFailures(_ failures: [String]) {
        guard !failures.isEmpty else { return }
        errorMessage = failures.joined(separator: "\n")
    }

    private func runServiceCommand(command: String, for service: BrewService) async {
        isBusy = true
        errorMessage = nil

        if let idx = services.firstIndex(where: { $0.id == service.id }) {
            if command == "start" {
                services[idx].status = .started
            } else if command == "stop" {
                services[idx].status = .stopped
            }
        }

        do {
            _ = try await runBrew(arguments: ["services", command, service.name])
            isBusy = false
            await refreshServices()
        } catch {
            let message = error.localizedDescription
            isBusy = false
            await refreshServices()
            reportFailures(["\(service.name): \(message)"])
        }
    }

    nonisolated private func runBrew(arguments: [String]) async throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: Self.brewPath)
        process.arguments = arguments

        var env = ProcessInfo.processInfo.environment
        let brewBin = (Self.brewPath as NSString).deletingLastPathComponent
        env["PATH"] =
            "/usr/bin:/bin:/usr/sbin:/sbin:\(brewBin):\(env["PATH"] ?? "")"
        process.environment = env

        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe

        let exit = ProcessExitWaiter()
        process.terminationHandler = { proc in exit.complete(proc.terminationStatus) }

        try process.run()

        async let stdoutRead = Self.readData(from: stdoutPipe.fileHandleForReading)
        async let stderrRead = Self.readData(from: stderrPipe.fileHandleForReading)

        let (stdoutData, stderrData) = try await (stdoutRead, stderrRead)
        let terminationStatus = await exit.value()

        if terminationStatus != 0 {
            let errorString = String(data: stderrData, encoding: .utf8) ?? "Unknown error"
            throw NSError(
                domain: "BrewError", code: Int(terminationStatus),
                userInfo: [
                    NSLocalizedDescriptionKey: errorString.trimmingCharacters(
                        in: .whitespacesAndNewlines)
                ])
        }

        return String(data: stdoutData, encoding: .utf8) ?? ""
    }

    nonisolated private static func readData(from fileHandle: FileHandle) async throws -> Data {
        return try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                do {
                    if let data = try fileHandle.readToEnd() {
                        continuation.resume(returning: data)
                    } else {
                        continuation.resume(returning: Data())
                    }
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    nonisolated private func fetchLaunchdPIDs() async -> [String: Int] {
        var pids: [String: Int] = [:]
        do {
            let output = try await Self.runProcess(
                executable: "/bin/launchctl", arguments: ["list"])
            let lines = output.components(separatedBy: .newlines)
            for line in lines {
                let parts = line.components(separatedBy: .whitespaces).filter { !$0.isEmpty }
                if parts.count >= 3 {
                    let pidString = parts[0]
                    let label = parts[2]
                    if let pid = Int(pidString) {
                        pids[label] = pid
                    }
                }
            }
        } catch {
            // TODO: report the error to UI
        }
        return pids
    }

    nonisolated private static func fetchPortsForPID(pid: Int) async -> Set<UInt16> {
        var ports = Set<UInt16>()
        do {
            let output = try await runProcess(
                executable: "/usr/sbin/lsof",
                arguments: ["-a", "-n", "-P", "-p", String(pid), "-iTCP", "-sTCP:LISTEN"])
            let lines = output.components(separatedBy: .newlines)
            for line in lines {
                let parts = line.components(separatedBy: .whitespaces).filter { !$0.isEmpty }
                if parts.count >= 9 {
                    let nameField = parts[8]
                    if let lastColonIndex = nameField.lastIndex(of: ":") {
                        let portSubstring = nameField[nameField.index(after: lastColonIndex)...]
                        if let port = UInt16(portSubstring) {
                            ports.insert(port)
                        }
                    }
                }
            }
        } catch {
            // TODO: report the error to UI
        }
        return ports
    }

    nonisolated private static func runProcess(executable: String, arguments: [String]) async throws
        -> String
    {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments

        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe

        let exit = ProcessExitWaiter()
        process.terminationHandler = { proc in exit.complete(proc.terminationStatus) }

        try process.run()

        async let stdoutRead = readData(from: stdoutPipe.fileHandleForReading)
        async let stderrRead = readData(from: stderrPipe.fileHandleForReading)

        let (stdoutData, stderrData) = try await (stdoutRead, stderrRead)
        let terminationStatus = await exit.value()

        guard terminationStatus == 0 else {
            let errorString = String(data: stderrData, encoding: .utf8) ?? "Unknown error"
            throw NSError(
                domain: "ProcessError", code: Int(terminationStatus),
                userInfo: [
                    NSLocalizedDescriptionKey: errorString.trimmingCharacters(
                        in: .whitespacesAndNewlines)
                ])
        }

        return String(data: stdoutData, encoding: .utf8) ?? ""
    }

    nonisolated private static func isPortOpen(port: UInt16) async -> Bool {
        let host = NWEndpoint.Host("127.0.0.1")
        guard let endpointPort = NWEndpoint.Port(rawValue: port) else { return false }
        let connection = NWConnection(host: host, port: endpointPort, using: .tcp)

        return await withCheckedContinuation { continuation in
            let state = ConnectionState(continuation: continuation, connection: connection)

            connection.stateUpdateHandler = { newState in
                switch newState {
                case .ready:
                    state.resume(with: true)
                case .failed, .waiting:
                    state.resume(with: false)
                default:
                    break
                }
            }

            let timer = DispatchSource.makeTimerSource(
                queue: DispatchQueue.global(qos: .userInitiated))
            timer.schedule(deadline: .now() + 0.3)  // XXX: 300ms timeout timer
            timer.setEventHandler { [weak state] in
                state?.resume(with: false)
            }
            state.timer = timer
            timer.resume()

            connection.start(queue: DispatchQueue(label: "port-check-queue"))
        }
    }

    nonisolated public static func readConfigFile(at path: String) throws -> String {
        let expandedPath = (path as NSString).expandingTildeInPath
        return try String(contentsOfFile: expandedPath, encoding: .utf8)
    }

    nonisolated public static func saveConfigFile(at path: String, content: String) throws {
        let expandedPath = (path as NSString).expandingTildeInPath
        let fileManager = FileManager.default

        let targetPath = URL(fileURLWithPath: expandedPath).resolvingSymlinksInPath().path

        var originalAttributes: [FileAttributeKey: Any]?
        if fileManager.fileExists(atPath: targetPath) {
            originalAttributes = try? fileManager.attributesOfItem(atPath: targetPath)

            let backupPath = targetPath + ".bak"
            if fileManager.fileExists(atPath: backupPath) {
                try? fileManager.removeItem(atPath: backupPath)
            }
            try fileManager.copyItem(atPath: targetPath, toPath: backupPath)
        }

        try content.write(toFile: targetPath, atomically: true, encoding: .utf8)

        if let permissions = originalAttributes?[.posixPermissions] {
            try? fileManager.setAttributes(
                [.posixPermissions: permissions], ofItemAtPath: targetPath)
        }
    }

    nonisolated private static func resolveConfigPath(
        for service: BrewService, plist: [String: Any]?
    ) -> String? {
        let fm = FileManager.default

        if let plist = plist, let args = plist["ProgramArguments"] as? [String] {
            for arg in args {
                if arg.hasPrefix("/")
                    && (arg.hasSuffix(".conf") || arg.hasSuffix(".cfg") || arg.hasSuffix(".yml")
                        || arg.hasSuffix(".yaml") || arg.hasSuffix(".toml"))
                {
                    return arg
                }
            }

            if let dIndex = args.firstIndex(of: "-D"), dIndex + 1 < args.count {
                let dataDir = (args[dIndex + 1] as NSString).expandingTildeInPath
                let pgConfig = (dataDir as NSString).appendingPathComponent("postgresql.conf")
                if fm.fileExists(atPath: pgConfig) {
                    return pgConfig
                }
            }
        }

        let name = service.name
        let cleanName = name.components(separatedBy: "@").first ?? name
        let etc = "\(brewPrefix)/etc"
        let defaultPaths = [
            "\(etc)/\(name).conf",
            "\(etc)/\(cleanName).conf",
            "\(etc)/\(name)/\(name).conf",
            "\(etc)/\(cleanName)/\(cleanName).conf",
            "\(etc)/\(name)/nginx.conf",
            "\(etc)/\(cleanName)/nginx.conf",
            "\(etc)/my.cnf",
            "\(etc)/mongod.conf",
        ]

        for path in defaultPaths {
            if fm.fileExists(atPath: path) {
                return path
            }
        }

        return nil
    }

    nonisolated private static func findIncludedConfigFiles(mainConfigPath: String) -> [String] {
        var files = [mainConfigPath]
        let fm = FileManager.default
        guard let content = try? String(contentsOfFile: mainConfigPath, encoding: .utf8) else {
            return files
        }

        let parentDir = (mainConfigPath as NSString).deletingLastPathComponent

        if let regex = try? NSRegularExpression(pattern: #"include\s+([^;]+);"#, options: []) {
            let nsRange = NSRange(content.startIndex..<content.endIndex, in: content)
            let matches = regex.matches(in: content, options: [], range: nsRange)
            for match in matches {
                if let range = Range(match.range(at: 1), in: content) {
                    let includePath = String(content[range]).trimmingCharacters(
                        in: .whitespacesAndNewlines)

                    let absoluteIncludePath: String
                    if includePath.hasPrefix("/") {
                        absoluteIncludePath = includePath
                    } else {
                        absoluteIncludePath = (parentDir as NSString).appendingPathComponent(
                            includePath)
                    }

                    if absoluteIncludePath.contains("*") {
                        let baseDir = (absoluteIncludePath as NSString).deletingLastPathComponent
                        let globPattern = (absoluteIncludePath as NSString).lastPathComponent

                        var isDirectory: ObjCBool = false
                        if fm.fileExists(atPath: baseDir, isDirectory: &isDirectory),
                            isDirectory.boolValue
                        {
                            if let dirContents = try? fm.contentsOfDirectory(atPath: baseDir) {
                                for file in dirContents {
                                    guard !file.hasPrefix(".") else { continue }
                                    let ext = (globPattern as NSString).pathExtension
                                    if globPattern == "*" || file.hasSuffix(".\(ext)")
                                        || globPattern.contains("*")
                                    {
                                        let fullPath = (baseDir as NSString).appendingPathComponent(
                                            file)
                                        var isDir: ObjCBool = false
                                        if fm.fileExists(atPath: fullPath, isDirectory: &isDir),
                                            !isDir.boolValue
                                        {
                                            files.append(fullPath)
                                        }
                                    }
                                }
                            }
                        }
                    } else {
                        if fm.fileExists(atPath: absoluteIncludePath) {
                            files.append(absoluteIncludePath)
                        }
                    }
                }
            }
        }

        if let regex = try? NSRegularExpression(
            pattern: #"conf-dir\s*=\s*([^,\n]+)(?:,([^,\n]+))?"#, options: [])
        {
            let nsRange = NSRange(content.startIndex..<content.endIndex, in: content)
            let matches = regex.matches(in: content, options: [], range: nsRange)
            for match in matches {
                if let dirRange = Range(match.range(at: 1), in: content) {
                    let dirPath = String(content[dirRange]).trimmingCharacters(
                        in: .whitespacesAndNewlines)
                    let absoluteDirPath =
                        dirPath.hasPrefix("/")
                        ? dirPath : (parentDir as NSString).appendingPathComponent(dirPath)

                    var isDirectory: ObjCBool = false
                    if fm.fileExists(atPath: absoluteDirPath, isDirectory: &isDirectory),
                        isDirectory.boolValue
                    {
                        if let dirContents = try? fm.contentsOfDirectory(atPath: absoluteDirPath) {
                            for file in dirContents {
                                guard !file.hasPrefix(".") else { continue }
                                if file.hasSuffix(".conf") || file.hasSuffix(".cfg") {
                                    let fullPath = (absoluteDirPath as NSString)
                                        .appendingPathComponent(file)
                                    var isDir: ObjCBool = false
                                    if fm.fileExists(atPath: fullPath, isDirectory: &isDir),
                                        !isDir.boolValue
                                    {
                                        files.append(fullPath)
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }

        return Array(Set(files)).sorted()
    }
}

private final class ProcessExitWaiter: @unchecked Sendable {
    private let lock = NSLock()
    private var status: Int32?
    private var continuation: CheckedContinuation<Int32, Never>?

    func complete(_ terminationStatus: Int32) {
        lock.lock()
        guard status == nil else {
            lock.unlock()
            return
        }
        status = terminationStatus
        let waiting = continuation
        continuation = nil
        lock.unlock()
        waiting?.resume(returning: terminationStatus)
    }

    func value() async -> Int32 {
        await withCheckedContinuation { continuation in
            lock.lock()
            if let status {
                lock.unlock()
                continuation.resume(returning: status)
            } else {
                self.continuation = continuation
                lock.unlock()
            }
        }
    }
}

private final class ConnectionState: @unchecked Sendable {
    private let lock = NSLock()
    private var didResume = false
    private let continuation: CheckedContinuation<Bool, Never>
    private let connection: NWConnection
    fileprivate var timer: (any DispatchSourceTimer)?

    init(continuation: CheckedContinuation<Bool, Never>, connection: NWConnection) {
        self.continuation = continuation
        self.connection = connection
    }

    func resume(with result: Bool) {
        lock.lock()
        defer { lock.unlock() }
        guard !didResume else { return }
        didResume = true
        timer?.cancel()
        timer = nil
        connection.cancel()
        continuation.resume(returning: result)
    }
}
