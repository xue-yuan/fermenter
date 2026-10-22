import Darwin
import Foundation
import Testing

@testable import Fermenter

@Suite("Process runner")
struct ProcessRunnerTests {
    @Test func capturesOutputAndStatus() async throws {
        let result = try await ProcessRunner.run("/bin/sh", arguments: ["-c", "echo out; echo err >&2; exit 3"])
        #expect(result.status == 3)
        #expect(result.stdoutString == "out\n")
        #expect(result.failureMessage == "err")
    }

    @Test func checkedRunThrowsWithStderr() async {
        await #expect(throws: CommandError.failed(status: 1, message: "nope")) {
            try await ProcessRunner.runChecked("/bin/sh", arguments: ["-c", "echo nope >&2; exit 1"])
        }
    }

    @Test func timesOutHungCommands() async {
        let start = ContinuousClock.now
        await #expect(throws: CommandError.timedOut(executable: "/bin/sleep", seconds: 0)) {
            try await ProcessRunner.run("/bin/sleep", arguments: ["30"], timeout: .milliseconds(300))
        }
        #expect(ContinuousClock.now - start < .seconds(5))
    }

    @Test func cancellationTerminatesTheChild() async {
        let task = Task {
            try await ProcessRunner.run("/bin/sleep", arguments: ["30"], timeout: .seconds(60))
        }
        try? await Task.sleep(for: .milliseconds(200))
        let start = ContinuousClock.now
        task.cancel()
        _ = await task.result
        #expect(ContinuousClock.now - start < .seconds(5))
    }

    @Test func reportsMissingExecutables() async {
        await #expect(throws: CommandError.self) {
            try await ProcessRunner.run("/nonexistent/tool", arguments: [])
        }
    }
}

@Suite("Process inspection")
struct ProcessInspectorTests {
    @Test func samplesTheCurrentProcess() throws {
        let sample = try #require(ProcessInspector.sample(rootPID: getpid()))
        #expect(sample.memoryBytes > 0)
        #expect(sample.processCount >= 1)
        #expect(sample.startDate.map { $0 < Date() } == true)
    }

    @Test func findsListeningSockets() throws {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        #expect(fd >= 0)
        defer { close(fd) }

        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        address.sin_port = 0
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        #expect(bound == 0)
        #expect(listen(fd, 1) == 0)

        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &length) }
        }
        let port = UInt16(bigEndian: address.sin_port)

        #expect(ProcessInspector.listeningPorts(of: getpid()).contains(port))
    }

    @Test func returnsNilForProcessesWeCannotRead() {
        #expect(ProcessInspector.sample(rootPID: 1) == nil)
        #expect(ProcessInspector.sample(rootPID: -1) == nil)
    }
}

@Suite("Log session")
@MainActor
struct LogSessionModelTests {
    @Test func filteringRebuildsAndAppendingIsIncremental() async throws {
        let dir = try TempDir()
        let path = try dir.write("svc.log", "info one\nERROR two\nwarning three\n")
        let model = LogSessionModel()

        let task = Task { await model.consume(path: path) }
        defer { task.cancel() }
        try await waitUntil { model.visibleLines.count == 3 }

        let generation = model.renderGeneration
        model.filter = .errors
        #expect(model.visibleLines.map(\.text) == ["ERROR two"])
        #expect(model.renderGeneration == generation + 1)

        model.filter = .all
        model.searchText = "three"
        #expect(model.visibleLines.map(\.text) == ["warning three"])

        model.searchText = ""
        model.isPaused = true
        try dir.append("svc.log", "four\n")
        try await waitUntil { model.pausedCount == 1 }
        #expect(model.visibleLines.count == 3)

        let beforeResume = model.renderGeneration
        model.isPaused = false
        #expect(model.visibleLines.last?.text == "four")
        #expect(model.renderGeneration == beforeResume)
        #expect(model.visibleLines.map(\.id) == model.visibleLines.map(\.id).sorted())
    }

    private func waitUntil(_ condition: () -> Bool) async throws {
        for _ in 0..<100 where !condition() {
            try await Task.sleep(for: .milliseconds(50))
        }
        #expect(condition())
    }
}
