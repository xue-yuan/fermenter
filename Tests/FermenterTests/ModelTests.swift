import Foundation
import Testing

@testable import Fermenter

@Suite("brew services JSON")
struct BrewServiceDecodingTests {
    @Test func decodesServicesInfoOutput() throws {
        let json = """
            [
              {
                "name": "postgresql@18", "service_name": "homebrew.mxcl.postgresql@18",
                "running": true, "loaded": true, "schedulable": false, "pid": 1458, "exit_code": null,
                "user": "ares", "status": "started",
                "file": "/Users/ares/Library/LaunchAgents/homebrew.mxcl.postgresql@18.plist",
                "command": "/opt/homebrew/opt/postgresql@18/bin/postgres -D /opt/homebrew/var/postgresql@18",
                "working_dir": "/opt/homebrew", "root_dir": null,
                "log_path": "/opt/homebrew/var/log/postgresql@18.log",
                "error_log_path": "/opt/homebrew/var/log/postgresql@18.log",
                "interval": null, "cron": null
              },
              {
                "name": "redis", "service_name": "sh.brew.redis", "pid": null, "exit_code": 1,
                "user": "ares", "status": "error",
                "file": "/Users/ares/Library/LaunchAgents/sh.brew.redis.plist",
                "log_path": "/opt/homebrew/var/log/redis.log",
                "error_log_path": "/opt/homebrew/var/log/redis-err.log"
              }
            ]
            """
        let services = try BrewCLI.decodeServices(json)
        #expect(services.count == 2)

        let postgres = services[0]
        #expect(postgres.status == .started)
        #expect(postgres.pid == 1458)
        #expect(postgres.baseName == "postgresql")
        #expect(postgres.launchdLabel == "homebrew.mxcl.postgresql@18")
        #expect(postgres.stdoutLogPath == "/opt/homebrew/var/log/postgresql@18.log")
        #expect(!postgres.hasSeparateErrorLog)

        let redis = services[1]
        #expect(redis.status == .error)
        #expect(redis.exitCode == 1)
        #expect(redis.launchdLabel == "sh.brew.redis")
        #expect(redis.hasSeparateErrorLog)
        #expect(redis.statusDescription == "Error (exit 1)")
    }

    @Test func decodesLegacyListOutput() throws {
        let json = """
            [{"name": "nginx", "status": "none", "user": null,
              "file": "/opt/homebrew/opt/nginx/homebrew.mxcl.nginx.plist", "exit_code": null}]
            """
        let services = try BrewCLI.decodeServices(json)
        #expect(services.first?.status == ServiceStatus.none)
        #expect(services.first?.pid == nil)
        #expect(services.first?.launchdLabel == "homebrew.mxcl.nginx")
    }

    @Test func emptyOutputMeansNoServices() throws {
        #expect(try BrewCLI.decodeServices("  \n").isEmpty)
    }

    @Test func unknownStatusesArePreserved() throws {
        let services = try BrewCLI.decodeServices(#"[{"name": "x", "status": "scheduled"}, {"name": "y", "status": "weird"}]"#)
        #expect(services[0].status == .scheduled)
        #expect(services[1].status == .other("weird"))
        #expect(services[1].launchdLabel == "homebrew.mxcl.y")
    }

    @Test func garbageOutputThrows() {
        #expect(throws: CommandError.self) { try BrewCLI.decodeServices("Error: something broke") }
    }
}

@Suite("Command-line safety")
struct BrewCLITests {
    @Test(arguments: ["redis", "postgresql@18", "php@8.3", "mongodb-community", "gtk+3", "a_b"])
    func acceptsFormulaNames(_ name: String) {
        #expect(BrewCLI.isValidServiceName(name))
    }

    @Test(arguments: ["", "--all", "-v", "redis; rm -rf ~", "a b", "a'b", "a\"b", "$(id)", "ré dis", "名前"])
    func rejectsSuspiciousNames(_ name: String) {
        #expect(!BrewCLI.isValidServiceName(name))
    }

    @Test func quotesForShellAndAppleScript() {
        #expect(BrewCLI.shellQuoted("it's") == #"'it'\''s'"#)
        #expect(BrewCLI.appleScriptEscaped(#"say "hi" \ bye"#) == #"say \"hi\" \\ bye"#)
    }

    @Test func environmentIsMinimalAndDisablesAutoUpdate() {
        let env = BrewCLI.environment()
        #expect(env["HOMEBREW_NO_AUTO_UPDATE"] == "1")
        #expect(env["PATH"]?.hasPrefix("/usr/bin:/bin:/usr/sbin:/sbin") == true)
        #expect(env["DYLD_INSERT_LIBRARIES"] == nil)
    }
}

@Suite("launchctl")
struct LaunchctlTests {
    @Test func parsesListOutput() {
        let output = """
            PID\tStatus\tLabel
            1450\t0\tsh.brew.redis
            -\t78\thomebrew.mxcl.nginx
            -\t-9\tcom.apple.something
            """
        let jobs = Launchctl.parse(output)
        #expect(jobs["sh.brew.redis"] == LaunchdJob(pid: 1450, lastExitStatus: 0))
        #expect(jobs["homebrew.mxcl.nginx"] == LaunchdJob(pid: nil, lastExitStatus: 78))
        #expect(jobs["com.apple.something"]?.lastExitStatus == -9)
        #expect(jobs["Label"] == nil)
        #expect(Launchctl.isHomebrewLabel("sh.brew.redis"))
        #expect(!Launchctl.isHomebrewLabel("com.apple.something"))
    }
}

@Suite("Log classification")
struct LogClassifierTests {
    @Test(arguments: [
        ("2026-10-21 10:00:00 UTC [123] FATAL:  could not bind", LogLevel.error),
        ("ERROR: relation does not exist", .error),
        ("nginx: [emerg] bind() to 0.0.0.0:8080 failed", .error),
        ("WARNING: you should change this", .warning),
        ("1450:M 21 Oct 2026 10:00:00.000 # Server initialized", .warning),
        ("1450:M 21 Oct 2026 10:00:00.000 * Ready to accept connections tcp", .info),
        ("DEBUG1: checkpoint starting", .debug),
        ("Replica failover completed", .info),
        ("stderr redirected", .info),
    ])
    func classifies(_ line: String, _ expected: LogLevel) {
        #expect(LogClassifier.level(for: line) == expected)
    }

    @Test func stripsANSIEscapes() {
        #expect(LogClassifier.stripANSI("\u{1B}[31mred\u{1B}[0m text") == "red text")
        #expect(LogClassifier.stripANSI("plain") == "plain")
    }
}

@Suite("Service catalog")
struct ServiceCatalogTests {
    @Test func resolvesVersionedFormulae() {
        let service = BrewService(name: "postgresql@18", status: .started)
        #expect(ServiceCatalog.defaultPort(for: service) == 5432)
        #expect(ServiceCatalog.connectionURL(for: service, port: 5433) == "postgresql://localhost:5433/")
    }

    @Test func mysqlConfigOnlyAppliesToMySQLFamily() {
        let redis = ServiceCatalog.conventionalConfigPaths(
            for: BrewService(name: "redis", status: .none), etc: "/x/etc")
        #expect(!redis.contains("/x/etc/my.cnf"))
        #expect(!redis.contains("/x/etc/mongod.conf"))
        let mariadb = ServiceCatalog.conventionalConfigPaths(
            for: BrewService(name: "mariadb@11", status: .none), etc: "/x/etc")
        #expect(mariadb.first == "/x/etc/my.cnf")
    }
}
