import Foundation

public enum ServiceStatus: Codable, Sendable, Equatable {
    case started
    case stopped
    case none
    case error
    case unknown
    case other(String)

    public var displayName: String {
        switch self {
        case .started: return "Running"
        case .stopped: return "Stopped"
        case .none: return "Not Started"
        case .error: return "Error"
        case .unknown: return "Unknown"
        case .other(let val): return val.capitalized
        }
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        let statusStr = try container.decode(String.self)
        switch statusStr {
        case "started": self = .started
        case "stopped": self = .stopped
        case "none": self = .none
        case "error": self = .error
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

    public var stdoutLogPath: String?
    public var stderrLogPath: String?

    public var port: UInt16?
    public var isPortActive: Bool?

    public var configFiles: [String] = []

    enum CodingKeys: String, CodingKey {
        case name
        case status
        case user
        case file
    }

    public init(name: String, status: ServiceStatus, user: String? = nil, file: String? = nil) {
        self.name = name
        self.status = status
        self.user = user
        self.file = file
        self.stdoutLogPath = nil
        self.stderrLogPath = nil
        self.port = nil
        self.isPortActive = nil
        self.configFiles = []
    }
}
