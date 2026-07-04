import Foundation
import Network

@MainActor
public class BrewServiceManager: ObservableObject {
    @Published public var services: [BrewService] = []
    @Published public var isRefreshing: Bool = false
    @Published public var errorMessage: String? = nil
    @Published public var hasLoadedOnce: Bool = false

    public var hasErrorService: Bool {
        services.contains { $0.status == .error }
    }

    private let brewPath: String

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

    public init() {
        self.brewPath = Self.findBrewPath()
    }

    private static func findBrewPath() -> String {
        return "/opt/homebrew/bin/brew"
    }

    public func refreshServices() async {
        guard !isRefreshing else { return }
        isRefreshing = true
        errorMessage = nil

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
                    service.stdoutLogPath = "/opt/homebrew/var/log/\(service.name).log"
                }
                if service.stderrLogPath == nil {
                    service.stderrLogPath = "/opt/homebrew/var/log/\(service.name).err"
                }

                if let mainConfig = Self.resolveConfigPath(for: service, plist: parsedPlist) {
                    service.configFiles = Self.findIncludedConfigFiles(mainConfigPath: mainConfig)
                }

                decodedServices[i] = service
            }

            self.services = decodedServices.sorted { $0.name < $1.name }
        } catch {
            self.errorMessage = error.localizedDescription
        }

        hasLoadedOnce = true
        isRefreshing = false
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

        isRefreshing = true
        errorMessage = nil

        for service in stopped {
            if let idx = services.firstIndex(where: { $0.id == service.id }) {
                services[idx].status = .started
            }
        }

        await withTaskGroup(of: Void.self) { group in
            for service in stopped {
                group.addTask {
                    _ = try? await self.runBrew(arguments: ["services", "start", service.name])
                }
            }
        }

        await refreshServices()
    }

    public func stopAll() async {
        let started = services.filter { $0.status == .started }
        guard !started.isEmpty else { return }

        isRefreshing = true
        errorMessage = nil

        for service in started {
            if let idx = services.firstIndex(where: { $0.id == service.id }) {
                services[idx].status = .stopped
            }
        }

        await withTaskGroup(of: Void.self) { group in
            for service in started {
                group.addTask {
                    _ = try? await self.runBrew(arguments: ["services", "stop", service.name])
                }
            }
        }

        await refreshServices()
    }

    private func runServiceCommand(command: String, for service: BrewService) async {
        isRefreshing = true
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
            await refreshServices()
        } catch {
            self.errorMessage = error.localizedDescription
            await refreshServices()
        }
    }

    private func runBrew(arguments: [String]) async throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: brewPath)
        process.arguments = arguments

        var env = ProcessInfo.processInfo.environment
        env["PATH"] =
            "/usr/bin:/bin:/usr/sbin:/sbin:/usr/local/bin:/opt/homebrew/bin:\(env["PATH"] ?? "")"
        process.environment = env

        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe

        try process.run()

        async let stdoutRead = Self.readData(from: stdoutPipe.fileHandleForReading)
        async let stderrRead = Self.readData(from: stderrPipe.fileHandleForReading)

        let (stdoutData, stderrData) = try await (stdoutRead, stderrRead)

        process.waitUntilExit()

        if process.terminationStatus != 0 {
            let errorString = String(data: stderrData, encoding: .utf8) ?? "Unknown error"
            throw NSError(
                domain: "BrewError", code: Int(process.terminationStatus),
                userInfo: [
                    NSLocalizedDescriptionKey: errorString.trimmingCharacters(
                        in: .whitespacesAndNewlines)
                ])
        }

        return String(data: stdoutData, encoding: .utf8) ?? ""
    }

    private static func readData(from fileHandle: FileHandle) async throws -> Data {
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

    private func fetchLaunchdPIDs() async -> [String: Int] {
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

    private static func fetchPortsForPID(pid: Int) async -> Set<UInt16> {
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

    private static func runProcess(executable: String, arguments: [String]) async throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments

        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe

        try process.run()

        async let stdoutRead = readData(from: stdoutPipe.fileHandleForReading)
        async let stderrRead = readData(from: stderrPipe.fileHandleForReading)

        let (stdoutData, stderrData) = try await (stdoutRead, stderrRead)

        return try await withCheckedThrowingContinuation { continuation in
            if !process.isRunning {
                if process.terminationStatus == 0 {
                    continuation.resume(returning: String(data: stdoutData, encoding: .utf8) ?? "")
                } else {
                    let errorString = String(data: stderrData, encoding: .utf8) ?? "Unknown error"
                    continuation.resume(
                        throwing: NSError(
                            domain: "ProcessError", code: Int(process.terminationStatus),
                            userInfo: [
                                NSLocalizedDescriptionKey: errorString.trimmingCharacters(
                                    in: .whitespacesAndNewlines)
                            ]))
                }
                return
            }

            process.terminationHandler = { proc in
                if proc.terminationStatus == 0 {
                    continuation.resume(returning: String(data: stdoutData, encoding: .utf8) ?? "")
                } else {
                    let errorString = String(data: stderrData, encoding: .utf8) ?? "Unknown error"
                    continuation.resume(
                        throwing: NSError(
                            domain: "ProcessError", code: Int(proc.terminationStatus),
                            userInfo: [
                                NSLocalizedDescriptionKey: errorString.trimmingCharacters(
                                    in: .whitespacesAndNewlines)
                            ]))
                }
            }
        }
    }

    private static func isPortOpen(port: UInt16) async -> Bool {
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

    public static func readConfigFile(at path: String) throws -> String {
        let expandedPath = (path as NSString).expandingTildeInPath
        return try String(contentsOfFile: expandedPath, encoding: .utf8)
    }

    public static func saveConfigFile(at path: String, content: String) throws {
        let expandedPath = (path as NSString).expandingTildeInPath
        let fileManager = FileManager.default

        if fileManager.fileExists(atPath: expandedPath) {
            let backupPath = expandedPath + ".bak"
            if fileManager.fileExists(atPath: backupPath) {
                try? fileManager.removeItem(atPath: backupPath)
            }
            try fileManager.copyItem(atPath: expandedPath, toPath: backupPath)
        }

        try content.write(toFile: expandedPath, atomically: true, encoding: .utf8)
    }

    private static func resolveConfigPath(for service: BrewService, plist: [String: Any]?)
        -> String?
    {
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
        let defaultPaths = [
            "/opt/homebrew/etc/\(name).conf",
            "/opt/homebrew/etc/\(cleanName).conf",
            "/opt/homebrew/etc/\(name)/\(name).conf",
            "/opt/homebrew/etc/\(cleanName)/\(cleanName).conf",
            "/opt/homebrew/etc/\(name)/nginx.conf",
            "/opt/homebrew/etc/\(cleanName)/nginx.conf",
            "/opt/homebrew/etc/my.cnf",
            "/opt/homebrew/etc/mongod.conf",
        ]

        for path in defaultPaths {
            if fm.fileExists(atPath: path) {
                return path
            }
        }

        return nil
    }

    private static func findIncludedConfigFiles(mainConfigPath: String) -> [String] {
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
