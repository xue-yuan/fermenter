import Foundation

public enum ServiceStatus: Codable, Sendable, Equatable, Hashable {
    case started
    case stopped
    case none
    case error
    case scheduled
    case unknown
    case other(String)

    public var displayName: String {
        switch self {
        case .started: return "Running"
        case .stopped: return "Stopped"
        case .none: return "Not Started"
        case .error: return "Error"
        case .scheduled: return "Scheduled"
        case .unknown: return "Unknown"
        case .other(let val): return val.capitalized
        }
    }

    public var isStopped: Bool { self == .stopped || self == .none }

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        let statusStr = try container.decode(String.self)
        switch statusStr {
        case "started": self = .started
        case "stopped": self = .stopped
        case "none": self = .none
        case "error": self = .error
        case "scheduled": self = .scheduled
        case "unknown": self = .unknown
        default: self = .other(statusStr)
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .started: try container.encode("started")
        case .stopped: try container.encode("stopped")
        case .none: try container.encode("none")
        case .error: try container.encode("error")
        case .scheduled: try container.encode("scheduled")
        case .unknown: try container.encode("unknown")
        case .other(let val): try container.encode(val)
        }
    }
}

public struct BrewService: Codable, Identifiable, Sendable, Equatable {
    public var id: String { name }

    public let name: String
    public var status: ServiceStatus
    public let user: String?
    public let file: String?  // Plist path

    public var label: String?
    public var pid: Int32?
    public var exitCode: Int?
    public var command: String?
    public var workingDirectory: String?

    public var stdoutLogPath: String?
    public var stderrLogPath: String?

    public var ports: [UInt16] = []
    public var port: UInt16?
    public var isPortActive: Bool?

    enum CodingKeys: String, CodingKey {
        case name
        case status
        case user
        case file
        case label = "service_name"
        case pid
        case exitCode = "exit_code"
        case command
        case workingDirectory = "working_dir"
        case stdoutLogPath = "log_path"
        case stderrLogPath = "error_log_path"
    }

    public init(name: String, status: ServiceStatus, user: String? = nil, file: String? = nil) {
        self.name = name
        self.status = status
        self.user = user
        self.file = file
    }

    public var isRoot: Bool { user == "root" }

    public var baseName: String { name.components(separatedBy: "@").first ?? name }

    public var launchdLabel: String {
        if let label, !label.isEmpty { return label }
        if let file, !file.isEmpty {
            let base = ((file as NSString).lastPathComponent as NSString).deletingPathExtension
            if !base.isEmpty { return base }
        }
        return "homebrew.mxcl.\(name)"
    }

    public var hasSeparateErrorLog: Bool {
        guard let stderrLogPath else { return false }
        return stderrLogPath != stdoutLogPath
    }

    public var statusDescription: String {
        if status == .error, let exitCode {
            return "\(status.displayName) (exit \(exitCode))"
        }
        return status.displayName
    }
}

public enum MemoryAccuracy: Sendable, Equatable {
    case exact
    case deduplicated
    case upperBound
    case residentEstimate

    public var isApproximate: Bool { self == .upperBound || self == .residentEstimate }

    public var explanation: String {
        switch self {
        case .exact:
            return "Memory footprint, as shown in Activity Monitor."
        case .deduplicated:
            return "Total footprint of all processes, with shared memory counted once."
        case .upperBound:
            return "Sum of each process's footprint. Shared memory is counted more than once; calculating the exact total…"
        case .residentEstimate:
            return "Resident memory reported by ps. This service runs as root, so compressed memory isn't included."
        }
    }
}

public struct ServiceMetrics: Sendable, Equatable {
    public var cpuPercent: Double?
    public var memoryBytes: UInt64
    public var memoryAccuracy: MemoryAccuracy = .exact
    public var processCount: Int
    public var startDate: Date?
}

public enum ServiceAction: String, Sendable, CaseIterable {
    case start
    case stop
    case restart
    case run
    case kill

    public var title: String {
        switch self {
        case .start: return "Start"
        case .stop: return "Stop"
        case .restart: return "Restart"
        case .run: return "Run Without Login Item"
        case .kill: return "Stop, Keep Login Item"
        }
    }

    public var pastTense: String {
        switch self {
        case .start: return "started"
        case .stop: return "stopped"
        case .restart: return "restarted"
        case .run: return "started"
        case .kill: return "stopped"
        }
    }
}
