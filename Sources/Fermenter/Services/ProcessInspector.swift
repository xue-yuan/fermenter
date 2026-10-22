import Darwin
import Foundation
import Network

struct ProcessSample: Sendable, Equatable {
    var pids: [Int32]
    var listeningPorts: [UInt16]
    var memoryBytes: UInt64
    var memoryAccuracy: MemoryAccuracy
    var cpuTimeNanoseconds: UInt64
    var startDate: Date?

    var processCount: Int { pids.count }
}

enum ProcessInspector {
    private static let timebase: mach_timebase_info_data_t = {
        var info = mach_timebase_info_data_t()
        mach_timebase_info(&info)
        return info
    }()

    static func sample(rootPID: pid_t) -> ProcessSample? {
        guard rootPID > 0, let root = usage(of: rootPID) else { return nil }

        let tree = processTree(rootPID)
        var memory = root.memory
        var cpu = root.cpu
        var ports = Set(listeningPorts(of: rootPID))
        for pid in tree where pid != rootPID {
            if let child = usage(of: pid) {
                memory += child.memory
                cpu += child.cpu
            }
            ports.formUnion(listeningPorts(of: pid))
        }

        return ProcessSample(
            pids: tree,
            listeningPorts: ports.sorted(),
            memoryBytes: memory,
            memoryAccuracy: tree.count > 1 ? .upperBound : .exact,
            cpuTimeNanoseconds: cpu,
            startDate: startDate(of: rootPID))
    }

    static func sampleForeign(rootPIDs: [pid_t]) async -> [pid_t: ProcessSample] {
        let trees = Dictionary(uniqueKeysWithValues: rootPIDs.map { ($0, processTree($0)) })
        let allPIDs = trees.values.flatMap { $0 }
        guard !allPIDs.isEmpty else { return [:] }

        async let statsResult = SystemTools.processStats(pids: allPIDs)
        async let portsResult = SystemTools.listeningPorts()
        let (stats, ports) = await (statsResult, portsResult)

        var samples: [pid_t: ProcessSample] = [:]
        for (root, tree) in trees {
            guard let rootStats = stats[root] else { continue }
            let members = tree.compactMap { stats[$0] }
            samples[root] = ProcessSample(
                pids: tree,
                listeningPorts: Set(tree.flatMap { ports[$0] ?? [] }).sorted(),
                memoryBytes: members.reduce(0) { $0 + $1.residentBytes },
                memoryAccuracy: .residentEstimate,
                cpuTimeNanoseconds: members.reduce(0) { $0 + $1.cpuNanoseconds },
                startDate: rootStats.elapsedSeconds.map { Date(timeIntervalSinceNow: -$0) })
        }
        return samples
    }

    static func processTree(_ root: pid_t, limit: Int = 256) -> [pid_t] {
        var result = [root]
        var index = 0
        while index < result.count, result.count < limit {
            result.append(contentsOf: children(of: result[index]).prefix(limit - result.count))
            index += 1
        }
        return result
    }

    static func children(of pid: pid_t) -> [pid_t] {
        let count = proc_listchildpids(pid, nil, 0)
        guard count > 0 else { return [] }
        var buffer = [pid_t](repeating: 0, count: Int(count) + 16)
        let filled = buffer.withUnsafeMutableBytes {
            proc_listchildpids(pid, $0.baseAddress, Int32($0.count))
        }
        guard filled > 0 else { return [] }
        return Array(buffer.prefix(Int(filled))).filter { $0 > 0 }
    }

    static func listeningPorts(of pid: pid_t) -> [UInt16] {
        let bufferSize = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, nil, 0)
        guard bufferSize > 0 else { return [] }
        let stride = MemoryLayout<proc_fdinfo>.stride
        var fds = [proc_fdinfo](repeating: proc_fdinfo(), count: Int(bufferSize) / stride + 8)
        let used = fds.withUnsafeMutableBytes {
            proc_pidinfo(pid, PROC_PIDLISTFDS, 0, $0.baseAddress, Int32($0.count))
        }
        guard used > 0 else { return [] }

        var ports: [UInt16] = []
        let infoSize = Int32(MemoryLayout<socket_fdinfo>.size)
        for fd in fds.prefix(Int(used) / stride) where fd.proc_fdtype == UInt32(PROX_FDTYPE_SOCKET) {
            var info = socket_fdinfo()
            guard proc_pidfdinfo(pid, fd.proc_fd, PROC_PIDFDSOCKETINFO, &info, infoSize) == infoSize,
                info.psi.soi_kind == SOCKINFO_TCP
            else { continue }
            let tcp = info.psi.soi_proto.pri_tcp
            guard tcp.tcpsi_state == TSI_S_LISTEN else { continue }
            let port = UInt16(bigEndian: UInt16(truncatingIfNeeded: tcp.tcpsi_ini.insi_lport))
            if port != 0 { ports.append(port) }
        }
        return ports
    }

    private static func usage(of pid: pid_t) -> (memory: UInt64, cpu: UInt64)? {
        var info = rusage_info_v4()
        let result = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
                proc_pid_rusage(pid, RUSAGE_INFO_V4, $0)
            }
        }
        guard result == 0 else { return nil }
        let ticks = info.ri_user_time + info.ri_system_time
        let nanos = ticks.multipliedFullWidth(by: UInt64(timebase.numer))
        let cpu = UInt64(timebase.denom).dividingFullWidth(nanos).quotient
        return (info.ri_phys_footprint, cpu)
    }

    private static func startDate(of pid: pid_t) -> Date? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { return nil }
        return Date(
            timeIntervalSince1970: TimeInterval(info.pbi_start_tvsec)
                + TimeInterval(info.pbi_start_tvusec) / 1_000_000)
    }
}

enum PortProbe {
    static func isOpen(port: UInt16, timeout: TimeInterval = 0.3) async -> Bool {
        let host = NWEndpoint.Host("127.0.0.1")
        guard let endpointPort = NWEndpoint.Port(rawValue: port) else { return false }
        let connection = NWConnection(host: host, port: endpointPort, using: .tcp)

        return await withCheckedContinuation { continuation in
            let state = ConnectionState(continuation: continuation, connection: connection)

            connection.stateUpdateHandler = { newState in
                switch newState {
                case .ready:
                    state.resume(with: true)
                case .failed, .waiting, .cancelled:
                    state.resume(with: false)
                default:
                    break
                }
            }

            let timer = DispatchSource.makeTimerSource(queue: .global(qos: .utility))
            timer.schedule(deadline: .now() + timeout)
            timer.setEventHandler { [weak state] in
                state?.resume(with: false)
            }
            state.timer = timer
            timer.resume()

            connection.start(queue: DispatchQueue(label: "port-check-queue"))
        }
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
