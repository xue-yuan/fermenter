import Foundation

enum BrewCLI {
    static let brewPath: String = findBrewPath()

    static let brewPrefix: String = {
        let binDir = (brewPath as NSString).deletingLastPathComponent
        return (binDir as NSString).deletingLastPathComponent
    }()

    static var isInstalled: Bool { FileManager.default.isExecutableFile(atPath: brewPath) }

    private static func findBrewPath() -> String {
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

    static func isValidServiceName(_ name: String) -> Bool {
        guard !name.isEmpty, name.count <= 128, !name.hasPrefix("-") else { return false }
        return name.unicodeScalars.allSatisfy {
            $0.isASCII && (CharacterSet.alphanumerics.contains($0) || "@._+-".unicodeScalars.contains($0))
        }
    }

    static func environment() -> [String: String] {
        let inherited = ProcessInfo.processInfo.environment
        let passthrough: Set<String> = [
            "HOME", "USER", "LOGNAME", "TMPDIR", "SHELL", "LANG", "LC_ALL", "LC_CTYPE",
            "__CF_USER_TEXT_ENCODING",
        ]
        var env = inherited.filter { passthrough.contains($0.key) || $0.key.hasPrefix("HOMEBREW_") }
        let brewBin = (brewPath as NSString).deletingLastPathComponent
        env["PATH"] = "/usr/bin:/bin:/usr/sbin:/sbin:\(brewBin)"
        env["HOMEBREW_NO_AUTO_UPDATE"] = "1"
        env["HOMEBREW_NO_ENV_HINTS"] = "1"
        env["HOMEBREW_NO_COLOR"] = "1"
        env["NO_COLOR"] = "1"
        return env
    }

    static func run(_ arguments: [String], timeout: Duration = .seconds(60)) async throws -> String {
        guard isInstalled else {
            throw CommandError.launchFailed(executable: brewPath, reason: "Homebrew is not installed.")
        }
        let result = try await ProcessRunner.runChecked(
            brewPath, arguments: arguments, environment: environment(), timeout: timeout)
        return result.stdoutString
    }

    static func fetchServices() async throws -> [BrewService] {
        do {
            let output = try await run(["services", "info", "--all", "--json"])
            return try decodeServices(output)
        } catch CommandError.failed {
            let output = try await run(["services", "list", "--json"])
            return try decodeServices(output)
        }
    }

    static func decodeServices(_ output: String) throws -> [BrewService] {
        let trimmed = output.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }
        do {
            return try JSONDecoder().decode([BrewService].self, from: Data(trimmed.utf8))
        } catch {
            throw CommandError.failed(
                status: 0, message: "Could not read `brew services` output: \(error.localizedDescription)")
        }
    }

    static func perform(_ action: ServiceAction, service name: String, asRoot: Bool) async throws {
        guard isValidServiceName(name) else {
            throw CommandError.failed(status: 0, message: "Refusing to run brew for an invalid service name.")
        }
        let arguments = ["services", action.rawValue, name]
        if asRoot {
            try await runAsAdministrator(arguments)
        } else {
            _ = try await run(arguments, timeout: .seconds(90))
        }
    }

    private static func runAsAdministrator(_ arguments: [String]) async throws {
        let command =
            "HOMEBREW_NO_AUTO_UPDATE=1 HOMEBREW_NO_ENV_HINTS=1 "
            + ([brewPath] + arguments).map(shellQuoted).joined(separator: " ")
        let script = "do shell script \"\(appleScriptEscaped(command))\" with administrator privileges"
        let result = try await ProcessRunner.run(
            "/usr/bin/osascript", arguments: ["-e", script], environment: environment(),
            timeout: .seconds(180))
        guard result.status == 0 else {
            let message = result.failureMessage
            if message.contains("-128") { throw CommandError.cancelledByUser }
            throw CommandError.failed(status: result.status, message: message)
        }
    }

    static func shellQuoted(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: #"'\''"#) + "'"
    }

    static func appleScriptEscaped(_ value: String) -> String {
        value.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
    }
}
