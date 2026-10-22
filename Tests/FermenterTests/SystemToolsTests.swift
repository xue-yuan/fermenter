import AppKit
import Darwin
import Foundation
import Testing

@testable import Fermenter

@Suite("System tool parsers")
struct SystemToolsParserTests {
    @Test func parsesLaunchctlPrint() {
        let output = """
            system/homebrew.mxcl.nginx = {
            \tactive count = 1
            \tpath = /Library/LaunchDaemons/homebrew.mxcl.nginx.plist
            \tstate = running
            \tpid = 570
            \tlast exit code = 78: EX_CONFIG
            \tendpoints = {
            \t\tpid = 999
            \t}
            }
            """
        #expect(SystemTools.parseLaunchctlPrint(output) == LaunchdJob(pid: 570, lastExitStatus: 78))
        #expect(SystemTools.parseLaunchctlPrint("Could not find service") == nil)
        #expect(
            SystemTools.parseLaunchctlPrint("x = {\n\tstate = not running\n\tlast exit code = 1\n}")
                == LaunchdJob(pid: nil, lastExitStatus: 1))
    }

    static let durations: [(String, Double)] = [
        ("28:43.85", 1723.85),
        ("123:45.67", 7425.67),
        ("1:02:03.50", 3723.5),
        ("20-19:40:32", 1_798_832),
        ("05:07", 307),
    ]

    @Test(arguments: durations)
    func parsesPSDurations(_ text: String, _ seconds: Double) throws {
        let parsed = try #require(SystemTools.parseDuration(text))
        #expect(abs(parsed - seconds) < 0.001)
    }

    @Test func rejectsMalformedDurations() {
        #expect(SystemTools.parseDuration("abc") == nil)
        #expect(SystemTools.parseDuration("1:2:3:4") == nil)
    }

    @Test func parsesPSOutput() {
        let stats = SystemTools.parsePS("    1  25264  28:43.85 20-19:40:32\n  570   2016   2:14.83 20-19:39:26\n")
        #expect(stats[1]?.residentBytes == 25264 * 1024)
        #expect(stats[570]?.cpuNanoseconds == 134_830_000_000)
        #expect(stats[570]?.elapsedSeconds == 1_798_766)
    }

    @Test func parsesModernNetstat() {
        let output = """
            Active Internet connections (including servers)
            Proto Recv-Q Send-Q  Local Address          Foreign Address        (state)          rxbytes      txbytes  rhiwat  shiwat          process:pid    state  options           gencnt    flags   flags1 usecnt rtncnt fltrs
            tcp4       0      0  192.168.0.142.64265    172.217.114.4.443      ESTABLISHED        19630         3733  131072  131600 Google Chrome He:69614  00102 00000008 00000000006a7887 00000080 04000900      2      0 000000
            tcp6       0      0  ::1.9333               *.*                    LISTEN                 0            0  131072  131072    Google Chrome:69607  00100 00000006 00000000006a76b1 00000000 00000800      1      0 000000
            tcp4       0      0  127.0.0.1.8021         *.*                    LISTEN                 0            0  131072  131072          launchd:1      00180 00000006 0000000000000874 00000000 00000800      1      0 000000
            tcp6       0      0  ::1.8021               *.*                    LISTEN                 0            0  131072  131072          launchd:1      00180 00000006 0000000000000873 00000000 00000800      1      0 000000
            tcp46      0      0  *.80                   *.*                    LISTEN                 0            0  131072  131072            nginx:570    00100 00000006 0000000000000875 00000000 00000800      1      0 000000
            """
        let ports = SystemTools.parseNetstat(output)
        #expect(ports[1] == [8021])
        #expect(ports[570] == [80])
        #expect(ports[69607] == [9333])
        #expect(ports[69614] == nil)
    }

    @Test func parsesLegacyNetstatWithNumericPIDColumn() {
        let output = """
            Proto Recv-Q Send-Q  Local Address          Foreign Address        (state)     rhiwat shiwat    pid   epid  state    options
            tcp4       0      0  *.5432                 *.*                    LISTEN      131072 131072   1458      0 0x0080 0x00000006
            """
        #expect(SystemTools.parseNetstat(output)[1458] == [5432])
    }

    private func pcbList(_ sockets: [(pid: Int32, port: UInt16, state: Int32)]) -> [UInt8] {
        var data: [UInt8] = []
        func put32(_ value: UInt32, at offset: Int) {
            withUnsafeBytes(of: value.littleEndian) { data.replaceSubrange(offset..<offset + 4, with: $0) }
        }
        func record(kind: UInt32, length: Int, fill: (Int) -> Void = { _ in }) {
            let start = data.count
            data += [UInt8](repeating: 0, count: (length + 7) & ~7)
            put32(UInt32(length), at: start)
            put32(kind, at: start + 4)
            fill(start)
        }
        func generation() {
            let start = data.count
            data += [UInt8](repeating: 0, count: 24)
            put32(24, at: start)
            put32(UInt32(sockets.count), at: start + 4)
        }
        generation()
        for socket in sockets {
            record(kind: 0x010, length: 104) { start in
                withUnsafeBytes(of: socket.port.bigEndian) { data.replaceSubrange(start + 18..<start + 20, with: $0) }
            }
            record(kind: 0x001, length: 104) { put32(UInt32(bitPattern: socket.pid), at: $0 + 68) }
            record(kind: 0x002, length: 32)
            record(kind: 0x004, length: 32)
            record(kind: 0x008, length: 136)
            record(kind: 0x020, length: 204) { put32(UInt32(bitPattern: socket.state), at: $0 + 36) }
        }
        generation()
        return data
    }

    @Test func parsesTheKernelSocketTable() {
        let data = pcbList([(1458, 5432, 1), (1458, 5432, 1), (1, 8021, 1), (936, 58685, 4)])
        let ports = SystemTools.parsePCBList(data)
        #expect(ports?[1458] == [5432])
        #expect(ports?[1] == [8021])
        #expect(ports?[936] == nil)
    }

    @Test func treatsAWithheldOrCorruptTableAsUnavailable() {
        let withheld = Array(pcbList([]))
        #expect(SystemTools.parsePCBList(withheld) == nil)

        var corrupt = pcbList([(1458, 5432, 1)])
        withUnsafeBytes(of: UInt32(99).littleEndian) { corrupt.replaceSubrange((24 + 104 + 104 + 32 + 32 + 136 + 36)..<(24 + 104 + 104 + 32 + 32 + 136 + 40), with: $0) }
        #expect(SystemTools.parsePCBList(corrupt) == nil)
    }

    @Test func parsesFootprintOutput() {
        let many = """
            postgres [1543]: 64-bit    Footprint: 120947168 B (16384 bytes per page)
            postgres [1458]: 64-bit    Footprint: 17580632 B (16384 bytes per page)
            Summary Footprint: 173313888 B
            """
        #expect(SystemTools.parseFootprint(many) == 173_313_888)
        #expect(
            SystemTools.parseFootprint("redis-server [1450]: 64-bit    Footprint: 4571592 B (16384 bytes per page)")
                == 4_571_592)
        #expect(SystemTools.parseFootprint("footprint: Unable to find pid") == nil)
    }
}

@Suite("System tools on this Mac")
struct SystemToolsLiveTests {
    @Test func psReadsRootOwnedProcesses() async throws {
        let stats = await SystemTools.processStats(pids: [1])
        let launchd = try #require(stats[1])
        #expect(launchd.residentBytes > 0)
        #expect(launchd.cpuNanoseconds > 0)
        #expect((launchd.elapsedSeconds ?? 0) > 0)
    }

    @Test func foreignSamplingCoversTheProcessTree() async throws {
        #expect(ProcessInspector.sample(rootPID: 1) == nil)
        let sample = try #require(await ProcessInspector.sampleForeign(rootPIDs: [1])[1])
        #expect(sample.processCount > 1)
        #expect(sample.memoryAccuracy == .residentEstimate)
        #expect(sample.startDate.map { $0 < Date() } == true)
    }

    @Test func kernelSocketTableIncludesOurListener() async throws {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        defer { close(fd) }
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        _ = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        #expect(listen(fd, 1) == 0)
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &length) }
        }
        let port = UInt16(bigEndian: address.sin_port)

        guard let ports = SystemTools.kernelListeningPorts() else { return }
        #expect(ports[getpid()]?.contains(port) == true)
    }

    @Test func footprintMeasuresAProcessSet() async throws {
        try #require(SystemTools.isFootprintAvailable)
        let bytes = try #require(await SystemTools.deduplicatedFootprint(pids: [getpid()]))
        #expect(bytes > 1_000_000)
    }
}

@Suite("Restart notifications")
struct RestartTrackerTests {
    @Test func notifiesOnceThenReportsACrashLoop() {
        var tracker = RestartTracker()
        let start = Date()
        #expect(tracker.recordRestart(of: "redis", at: start) == .notifyRestart)
        #expect(tracker.recordRestart(of: "redis", at: start + 30) == .suppress)
        #expect(tracker.recordRestart(of: "redis", at: start + 60) == .notifyCrashLoop(restarts: 3))
        #expect(tracker.recordRestart(of: "redis", at: start + 90) == .suppress)
        #expect(tracker.recordRestart(of: "nginx", at: start + 90) == .notifyRestart)
    }

    @Test func forgetsOldRestarts() {
        var tracker = RestartTracker()
        let start = Date()
        #expect(tracker.recordRestart(of: "redis", at: start) == .notifyRestart)
        #expect(tracker.recordRestart(of: "redis", at: start + 3600) == .notifyRestart)
    }
}

@Suite("Editor")
@MainActor
struct EditorTests {
    @Test func computesLineStarts() {
        #expect(LineNumberRulerView.lineStarts(in: "") == [0])
        #expect(LineNumberRulerView.lineStarts(in: "a\nbc\n\nd") == [0, 2, 5, 6])
        let big = String(repeating: "x\n", count: 20_000) as NSString
        #expect(LineNumberRulerView.lineStarts(in: big).count == 20_001)
    }

    @Test func findsTheLineForAnOffset() {
        let starts = [0, 2, 5, 6]
        #expect(LineNumberRulerView.lineIndex(containing: 0, in: starts) == 0)
        #expect(LineNumberRulerView.lineIndex(containing: 3, in: starts) == 1)
        #expect(LineNumberRulerView.lineIndex(containing: 5, in: starts) == 2)
        #expect(LineNumberRulerView.lineIndex(containing: 99, in: starts) == 3)
    }

    @Test func detectsLanguages() {
        #expect(ConfigLanguage.detect(path: "/x/etc/nginx/servers/api.conf", serviceBaseName: "nginx") == .nginx)
        #expect(ConfigLanguage.detect(path: "/x/etc/my.cnf", serviceBaseName: "mysql") == .ini)
        #expect(ConfigLanguage.detect(path: "/x/etc/grafana/grafana.ini", serviceBaseName: "grafana") == .ini)
        #expect(ConfigLanguage.detect(path: "/x/etc/prometheus.yml", serviceBaseName: "prometheus") == .yaml)
        #expect(ConfigLanguage.detect(path: "/x/etc/Caddyfile", serviceBaseName: "caddy") == .caddyfile)
        #expect(ConfigLanguage.detect(path: "/x/etc/redis.conf", serviceBaseName: "redis") == .keyValue)
        #expect(ConfigLanguage.detect(path: "/x/etc/httpd/httpd.conf", serviceBaseName: "httpd") == .apache)
    }

    @Test func highlightsPerLanguage() {
        func color(_ text: String, at needle: String, _ language: ConfigLanguage) -> NSColor? {
            let location = (text as NSString).range(of: needle).location
            return SyntaxHighlighter.color(at: location, in: text, language: language)
        }
        let nginx = "proxy_set_header Host $host;"
        #expect(color(nginx, at: "proxy_set_header", .nginx) == .systemPink)
        #expect(color(nginx, at: "$host", .nginx) == .systemTeal)

        let url = "proxy_pass http://localhost:8080; # upstream"
        #expect(color(url, at: "//localhost", .nginx) != .systemGray)
        #expect(color(url, at: "# upstream", .nginx) == .systemGray)

        let toml = "motd = \"\"\"\nline one # not a comment\n\"\"\"\nport = 1"
        #expect(color(toml, at: "# not", .toml) == .systemGreen)
        #expect(color(toml, at: "port", .toml) == .systemPink)

        #expect(color("[mysqld]\n; comment", at: "[mysqld]", .ini) == .systemOrange)
        #expect(color("[mysqld]\n; comment", at: "; comment", .ini) == .systemGray)
    }
}
