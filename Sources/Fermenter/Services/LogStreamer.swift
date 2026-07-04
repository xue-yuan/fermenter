import Foundation

public final class LogStreamer: Sendable {

    public static func streamLogs(from path: String) -> AsyncStream<String> {
        return AsyncStream { continuation in
            if !FileManager.default.fileExists(atPath: path) {
                continuation.yield(
                    "[Fermenter] Log file does not exist yet: \(path)\nWaiting for service to write logs..."
                )
            }

            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/tail")
            process.arguments = ["-n", "150", "-f", path]

            let pipe = Pipe()
            process.standardOutput = pipe
            process.standardError = pipe

            continuation.onTermination = { @Sendable _ in
                if process.isRunning {
                    process.terminate()
                }
            }

            do {
                try process.run()
                let fileHandle = pipe.fileHandleForReading

                Task {
                    do {
                        for try await line in fileHandle.bytes.lines {
                            continuation.yield(line)
                        }
                    } catch {
                        // TODO: report the error to UI
                    }
                    continuation.finish()
                }
            } catch {
                continuation.yield(
                    "[Fermenter] Failed to open log stream: \(error.localizedDescription)")
                continuation.finish()
            }
        }
    }
}
