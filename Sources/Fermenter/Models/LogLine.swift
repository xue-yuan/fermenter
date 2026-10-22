import Foundation

enum LogLevel: Int, Sendable, Comparable, CaseIterable {
    case debug
    case info
    case warning
    case error

    static func < (lhs: LogLevel, rhs: LogLevel) -> Bool { lhs.rawValue < rhs.rawValue }
}

struct LogRecord: Sendable, Equatable {
    let text: String
    let level: LogLevel
    let isMeta: Bool

    init(text: String, level: LogLevel, isMeta: Bool = false) {
        self.text = text
        self.level = level
        self.isMeta = isMeta
    }

    init(raw: String) {
        let text = LogClassifier.stripANSI(raw)
        self.init(text: text, level: LogClassifier.level(for: text))
    }

    static func meta(_ text: String) -> LogRecord {
        LogRecord(text: "[Fermenter] \(text)", level: .info, isMeta: true)
    }
}

struct LogLine: Identifiable, Sendable, Equatable {
    let id: Int
    let text: String
    let level: LogLevel
    let isMeta: Bool
}

enum LogClassifier {
    private static let errorPattern = try! NSRegularExpression(
        pattern:
            #"\b(errors?|err|fatal|panic|crit(ical)?|emerg(ency)?|alert|exception|fail(ed|ure)?)\b"#,
        options: [.caseInsensitive])
    private static let warningPattern = try! NSRegularExpression(
        pattern: #"\b(warn(ing)?s?)\b"#, options: [.caseInsensitive])
    private static let debugPattern = try! NSRegularExpression(
        pattern: #"\b(debug\d?|trace|verbose)\b"#, options: [.caseInsensitive])
    private static let redisWarningPattern = try! NSRegularExpression(
        pattern: #"^\d+:[XCSM] \d{1,2} \w{3} \d{4} [\d:.]+ # "#)
    private static let ansiPattern = try! NSRegularExpression(
        pattern: #"\u001B(?:\[[0-?]*[ -/]*[@-~]|\][^\u0007\u001B]*(?:\u0007|\u001B\\)|[@-Z\\-_])"#)

    static func level(for line: String) -> LogLevel {
        let range = NSRange(line.startIndex..., in: line)
        if errorPattern.firstMatch(in: line, range: range) != nil { return .error }
        if warningPattern.firstMatch(in: line, range: range) != nil
            || redisWarningPattern.firstMatch(in: line, range: range) != nil
        {
            return .warning
        }
        if debugPattern.firstMatch(in: line, range: range) != nil { return .debug }
        return .info
    }

    static func stripANSI(_ line: String) -> String {
        guard line.contains("\u{1B}") else { return line }
        let range = NSRange(line.startIndex..., in: line)
        return ansiPattern.stringByReplacingMatches(in: line, range: range, withTemplate: "")
    }
}
