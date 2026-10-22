import Darwin
import Foundation
import os

struct CommandResult: Sendable {
    let status: Int32
    let stdout: Data
    let stderr: Data

    var stdoutString: String { String(decoding: stdout, as: UTF8.self) }
    var stderrString: String { String(decoding: stderr, as: UTF8.self) }

    var failureMessage: String {
        let err = stderrString.trimmingCharacters(in: .whitespacesAndNewlines)
        if !err.isEmpty { return err }
        let out = stdoutString.trimmingCharacters(in: .whitespacesAndNewlines)
        if !out.isEmpty { return out }
        return "Exited with status \(status)."
    }
}

enum CommandError: LocalizedError, Equatable {
    case launchFailed(executable: String, reason: String)
    case timedOut(executable: String, seconds: Int)
    case failed(status: Int32, message: String)
    case cancelledByUser

    var errorDescription: String? {
        switch self {
        case .launchFailed(let executable, let reason):
            return "Could not launch \(executable): \(reason)"
        case .timedOut(let executable, let seconds):
            return "\((executable as NSString).lastPathComponent) did not finish within \(seconds)s."
        case .failed(_, let message):
            return message
        case .cancelledByUser:
            return "Cancelled."
        }
    }
}

enum ProcessRunner {
    static func run(
        _ executable: String,
        arguments: [String],
        environment: [String: String]? = nil,
        timeout: Duration = .seconds(30)
    ) async throws -> CommandResult {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        if let environment { process.environment = environment }
        process.standardInput = FileHandle.nullDevice

        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe

        let exit = ProcessExitWaiter()
        process.terminationHandler = { proc in exit.complete(proc.terminationStatus) }

        do {
            try process.run()
        } catch {
            throw CommandError.launchFailed(
                executable: executable, reason: error.localizedDescription)
        }

        let didTimeOut = OSAllocatedUnfairLock(initialState: false)
        let watchdog = Task.detached {
            try? await Task.sleep(for: timeout)
            guard !Task.isCancelled, process.isRunning else { return }
            didTimeOut.withLock { $0 = true }
            terminate(process)
        }
        defer { watchdog.cancel() }

        return try await withTaskCancellationHandler {
            async let stdoutRead = readToEnd(stdoutPipe.fileHandleForReading)
            async let stderrRead = readToEnd(stderrPipe.fileHandleForReading)
            let (stdoutData, stderrData) = await (stdoutRead, stderrRead)
            let status = await exit.value()

            if didTimeOut.withLock({ $0 }) {
                throw CommandError.timedOut(
                    executable: executable, seconds: Int(timeout.components.seconds))
            }
            try Task.checkCancellation()
            return CommandResult(status: status, stdout: stdoutData, stderr: stderrData)
        } onCancel: {
            terminate(process)
        }
    }

    static func runChecked(
        _ executable: String,
        arguments: [String],
        environment: [String: String]? = nil,
        timeout: Duration = .seconds(30)
    ) async throws -> CommandResult {
        let result = try await run(
            executable, arguments: arguments, environment: environment, timeout: timeout)
        guard result.status == 0 else {
            throw CommandError.failed(status: result.status, message: result.failureMessage)
        }
        return result
    }

    private static func terminate(_ process: Process) {
        guard process.isRunning else { return }
        process.terminate()
        let pid = process.processIdentifier
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 2) {
            if process.isRunning { kill(pid, SIGKILL) }
        }
    }

    private static func readToEnd(_ fileHandle: FileHandle) async -> Data {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                let data = (try? fileHandle.readToEnd()) ?? Data()
                continuation.resume(returning: data)
            }
        }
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
