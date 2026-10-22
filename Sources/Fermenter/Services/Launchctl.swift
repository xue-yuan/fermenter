import Foundation

struct LaunchdJob: Sendable, Equatable {
    let pid: Int32?
    let lastExitStatus: Int32?
}

enum Launchctl {
    static func listJobs() async throws -> [String: LaunchdJob] {
        let result = try await ProcessRunner.runChecked(
            "/bin/launchctl", arguments: ["list"], timeout: .seconds(10))
        return parse(result.stdoutString)
    }

    static func parse(_ output: String) -> [String: LaunchdJob] {
        var jobs: [String: LaunchdJob] = [:]
        for line in output.split(separator: "\n") {
            let parts = line.split(separator: "\t", omittingEmptySubsequences: false)
            guard parts.count >= 3 else { continue }
            let label = parts[2...].joined(separator: "\t").trimmingCharacters(in: .whitespaces)
            guard !label.isEmpty, label != "Label" else { continue }
            jobs[label] = LaunchdJob(
                pid: Int32(parts[0].trimmingCharacters(in: .whitespaces)),
                lastExitStatus: Int32(parts[1].trimmingCharacters(in: .whitespaces)))
        }
        return jobs
    }

    static func isHomebrewLabel(_ label: String) -> Bool {
        label.hasPrefix("homebrew.mxcl.") || label.hasPrefix("sh.brew.")
    }
}
