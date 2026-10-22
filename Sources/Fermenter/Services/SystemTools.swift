import Foundation

enum SystemTools {
    struct ProcessStats: Sendable, Equatable {
        let pid: Int32
        let residentBytes: UInt64
        let cpuNanoseconds: UInt64
        let elapsedSeconds: TimeInterval?
    }

    // MARK: launchctl

    static func systemDaemonJob(label: String) async -> LaunchdJob? {
        guard let result = try? await ProcessRunner.run(
            "/bin/launchctl", arguments: ["print", "system/\(label)"], timeout: .seconds(5)),
            result.status == 0
        else { return nil }
        return parseLaunchctlPrint(result.stdoutString)
    }

    static func parseLaunchctlPrint(_ output: String) -> LaunchdJob? {
        var pid: Int32?
        var exitStatus: Int32?
        for line in output.split(separator: "\n", omittingEmptySubsequences: false) {
            guard line.hasPrefix("\t"), !line.hasPrefix("\t\t") else { continue }
            let parts = line.dropFirst().split(separator: "=", maxSplits: 1).map {
                $0.trimmingCharacters(in: .whitespaces)
            }
            guard parts.count == 2 else { continue }
            if parts[0] == "pid", pid == nil {
                pid = Int32(parts[1])
            } else if parts[0] == "last exit code", exitStatus == nil {
                exitStatus = Int32(parts[1].split(separator: ":").first ?? "")
            }
        }
        guard pid != nil || exitStatus != nil else { return nil }
        return LaunchdJob(pid: pid, lastExitStatus: exitStatus)
    }

    // MARK: ps

    static func processStats(pids: [Int32]) async -> [Int32: ProcessStats] {
        guard !pids.isEmpty,
            let result = try? await ProcessRunner.run(
                "/bin/ps",
                arguments: ["-o", "pid=,rss=,time=,etime=", "-p", pids.map(String.init).joined(separator: ",")],
                environment: ["LC_ALL": "C"],
                timeout: .seconds(5))
        else { return [:] }
        return parsePS(result.stdoutString)
    }

    static func parsePS(_ output: String) -> [Int32: ProcessStats] {
        var stats: [Int32: ProcessStats] = [:]
        for line in output.split(separator: "\n") {
            let fields = line.split(separator: " ", omittingEmptySubsequences: true)
            guard fields.count >= 3, let pid = Int32(fields[0]), let rssKB = UInt64(fields[1]),
                let cpu = parseDuration(String(fields[2]))
            else { continue }
            stats[pid] = ProcessStats(
                pid: pid,
                residentBytes: rssKB * 1024,
                cpuNanoseconds: UInt64(cpu * 1_000_000_000),
                elapsedSeconds: fields.count >= 4 ? parseDuration(String(fields[3])) : nil)
        }
        return stats
    }

    static func parseDuration(_ value: String) -> TimeInterval? {
        var rest = Substring(value)
        var days = 0.0
        if let dash = rest.firstIndex(of: "-") {
            guard let parsed = Double(rest[..<dash]) else { return nil }
            days = parsed
            rest = rest[rest.index(after: dash)...]
        }
        let parts = rest.split(separator: ":", omittingEmptySubsequences: false)
        guard (1...3).contains(parts.count) else { return nil }
        var total = 0.0
        for part in parts {
            guard let number = Double(part) else { return nil }
            total = total * 60 + number
        }
        return days * 86_400 + total
    }

    // MARK: Listening sockets

    static func listeningPorts() async -> [Int32: [UInt16]] {
        if let ports = kernelListeningPorts() { return ports }
        guard let result = try? await ProcessRunner.runChecked(
            "/usr/sbin/netstat", arguments: ["-anv", "-p", "tcp"], timeout: .seconds(5))
        else { return [:] }
        return parseNetstat(result.stdoutString)
    }

    static func kernelListeningPorts() -> [Int32: [UInt16]]? {
        var size = 0
        guard sysctlbyname("net.inet.tcp.pcblist_n", nil, &size, nil, 0) == 0, size > 0 else { return nil }
        var buffer = [UInt8](repeating: 0, count: size + 16 * 1024)  // the table can grow in between
        var length = buffer.count
        guard sysctlbyname("net.inet.tcp.pcblist_n", &buffer, &length, nil, 0) == 0 else { return nil }
        return parsePCBList(Array(buffer.prefix(length)))
    }

    static func parsePCBList(_ data: [UInt8]) -> [Int32: [UInt16]]? {
        let headerSize = 24
        let socketKind: UInt32 = 0x001, inpcbKind: UInt32 = 0x010, tcpcbKind: UInt32 = 0x020
        let listenState: Int32 = 1  // TCPS_LISTEN

        func u32(_ offset: Int) -> UInt32 {
            data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: offset, as: UInt32.self) }
        }
        func u16(_ offset: Int) -> UInt16 {
            data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: offset, as: UInt16.self) }
        }

        guard data.count >= headerSize, u32(0) == UInt32(headerSize) else { return nil }
        guard data.count > headerSize * 2 else { return nil }  // header + trailer only: filtered

        var result: [Int32: Set<UInt16>] = [:]
        var seen: UInt32 = 0
        var pid: Int32?
        var port: UInt16?
        var state: Int32?

        func flush() {
            if state == listenState, let pid, let port, port != 0 { result[pid, default: []].insert(port) }
            seen = 0
            pid = nil
            port = nil
            state = nil
        }

        var offset = headerSize
        while offset + 8 <= data.count - headerSize {
            let recordLength = Int(u32(offset))
            let kind = u32(offset + 4)
            guard recordLength >= 8, offset + recordLength <= data.count else { return nil }
            if seen & kind != 0 { flush() }
            seen |= kind
            switch kind {
            case socketKind:
                guard recordLength >= 76 else { return nil }
                pid = Int32(bitPattern: u32(offset + 68))  // so_last_pid
            case inpcbKind:
                guard recordLength >= 20 else { return nil }
                port = UInt16(bigEndian: u16(offset + 18))  // inp_lport, network order
            case tcpcbKind:
                guard recordLength >= 40 else { return nil }
                let value = Int32(bitPattern: u32(offset + 36))  // t_state
                guard (0...10).contains(value) else { return nil }
                state = value
            default:
                break
            }
            offset += (recordLength + 7) & ~7
        }
        flush()
        return result.mapValues { $0.sorted() }
    }

    static func parseNetstat(_ output: String) -> [Int32: [UInt16]] {
        var result: [Int32: Set<UInt16>] = [:]
        var numericPIDIndex: Int?
        var hasProcessColumn = false

        for line in output.split(separator: "\n") {
            let tokens = line.split(separator: " ", omittingEmptySubsequences: true)
            if tokens.first == "Proto" {
                hasProcessColumn = tokens.contains("process:pid")
                numericPIDIndex = tokens.firstIndex(of: "pid").map { $0 - 2 }
                continue
            }
            guard tokens.count > 6, tokens[0].hasPrefix("tcp"), tokens[5] == "LISTEN",
                let dot = tokens[3].lastIndex(of: "."),
                let port = UInt16(tokens[3][tokens[3].index(after: dot)...])
            else { continue }

            var pid: Int32?
            if hasProcessColumn {
                for token in tokens.dropFirst(10) {
                    if let colon = token.lastIndex(of: ":"), let value = Int32(token[token.index(after: colon)...]) {
                        pid = value
                        break
                    }
                }
            } else if let index = numericPIDIndex, index < tokens.count {
                pid = Int32(tokens[index])
            }
            if let pid { result[pid, default: []].insert(port) }
        }
        return result.mapValues { $0.sorted() }
    }

    // MARK: footprint

    static var isFootprintAvailable: Bool { FileManager.default.isExecutableFile(atPath: "/usr/bin/footprint") }

    static func deduplicatedFootprint(pids: [Int32]) async -> UInt64? {
        guard !pids.isEmpty, isFootprintAvailable else { return nil }
        let arguments = pids.flatMap { ["-p", String($0)] } + ["--noCategories", "-f", "bytes"]
        guard let result = try? await ProcessRunner.run(
            "/usr/bin/footprint", arguments: arguments, timeout: .seconds(10)),
            result.status == 0
        else { return nil }
        return parseFootprint(result.stdoutString)
    }

    static func parseFootprint(_ output: String) -> UInt64? {
        var single: UInt64?
        for line in output.split(separator: "\n") {
            if let range = line.range(of: "Summary Footprint:") {
                return leadingNumber(line[range.upperBound...])
            }
            if single == nil, let range = line.range(of: "Footprint:") {
                single = leadingNumber(line[range.upperBound...])
            }
        }
        return single
    }

    private static func leadingNumber(_ text: Substring) -> UInt64? {
        UInt64(text.drop(while: { $0 == " " }).prefix(while: \.isNumber))
    }
}
