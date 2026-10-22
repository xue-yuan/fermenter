import Darwin
import Foundation
import Testing

@testable import Fermenter

final class TempDir {
    let url: URL
    var path: String { url.path }

    init() throws {
        url = FileManager.default.temporaryDirectory
            .appendingPathComponent("fermenter-tests-\(UUID().uuidString)", isDirectory: true)
            .resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    }

    deinit {
        try? FileManager.default.removeItem(at: url)
    }

    @discardableResult
    func write(_ relative: String, _ content: String) throws -> String {
        let file = url.appendingPathComponent(relative)
        try FileManager.default.createDirectory(
            at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try content.write(to: file, atomically: false, encoding: .utf8)
        return file.path
    }

    func append(_ relative: String, _ content: String) throws {
        let handle = try FileHandle(forWritingTo: url.appendingPathComponent(relative))
        try handle.seekToEnd()
        try handle.write(contentsOf: Data(content.utf8))
        try handle.close()
    }
}

@Suite("Config discovery")
struct ConfigLocatorTests {
    @Test func followsNginxIncludesAndIgnoresComments() throws {
        let dir = try TempDir()
        let main = try dir.write(
            "nginx/nginx.conf",
            """
            http {
                include       mime.types;
                #include      disabled.conf;
                fastcgi_include_not_a_directive x;
                include servers/*;
            }
            """)
        try dir.write("nginx/mime.types", "types {}")
        try dir.write("nginx/disabled.conf", "")
        let api = try dir.write("nginx/servers/api.conf", "server { listen 8081; }")
        let web = try dir.write("nginx/servers/web.conf", "server { listen 8082; }")

        let files = ConfigLocator.expandIncludes(roots: [main])
        #expect(files == [main, dir.path + "/nginx/mime.types", api, web])
    }

    @Test func followsRedisPostgresAndMySQLStyles() throws {
        let dir = try TempDir()
        let redis = try dir.write("redis.conf", "port 6379\ninclude \(dir.path)/redis-local.conf\n")
        let redisLocal = try dir.write("redis-local.conf", "maxmemory 100mb")
        #expect(ConfigLocator.expandIncludes(roots: [redis]) == [redis, redisLocal])

        let pg = try dir.write("pg/postgresql.conf", "include_dir 'conf.d'\ninclude_if_exists = 'extra.conf'\n")
        let pgExtra = try dir.write("pg/extra.conf", "")
        let pgD = try dir.write("pg/conf.d/01-tuning.conf", "")
        try dir.write("pg/conf.d/readme.txt", "")
        #expect(ConfigLocator.expandIncludes(roots: [pg]) == [pg, pgD, pgExtra])

        let my = try dir.write("my.cnf", "[mysqld]\n!includedir \(dir.path)/my.cnf.d\n")
        let myD = try dir.write("my.cnf.d/server.cnf", "")
        #expect(ConfigLocator.expandIncludes(roots: [my]) == [my, myD])
    }

    @Test func handlesDnsmasqConfDirFilters() throws {
        let dir = try TempDir()
        let main = try dir.write("dnsmasq.conf", "conf-dir=\(dir.path)/dnsmasq.d/,*.conf\n")
        let kept = try dir.write("dnsmasq.d/local.conf", "")
        try dir.write("dnsmasq.d/local.conf.bak", "")
        #expect(ConfigLocator.expandIncludes(roots: [main]) == [main, kept])
    }

    @Test func stopsOnIncludeCycles() throws {
        let dir = try TempDir()
        let a = try dir.write("a.conf", "include b.conf;")
        let b = try dir.write("b.conf", "include a.conf;")
        #expect(ConfigLocator.expandIncludes(roots: [a]) == [a, b])
    }

    @Test func extractsConfigPathsFromProgramArguments() throws {
        let dir = try TempDir()
        let redis = try dir.write("redis.conf", "")
        let caddy = try dir.write("Caddyfile", "")
        let pgData = dir.path + "/pgdata"
        let pgConf = try dir.write("pgdata/postgresql.conf", "")
        let hba = try dir.write("pgdata/pg_hba.conf", "")
        let my = try dir.write("custom-my-config", "")

        #expect(ConfigLocator.configPaths(fromArguments: ["/bin/redis-server", redis]) == [redis])
        #expect(ConfigLocator.configPaths(fromArguments: ["/bin/caddy", "run", "--config", caddy]) == [caddy])
        #expect(ConfigLocator.configPaths(fromArguments: ["/bin/postgres", "-D", pgData]) == [pgConf, hba])
        #expect(ConfigLocator.configPaths(fromArguments: ["/bin/mysqld", "--defaults-file=\(my)"]) == [my])
        #expect(ConfigLocator.configPaths(fromArguments: [redis, "/nope/x.conf"]).isEmpty)
    }
}

@Suite("Config saving")
struct ConfigFileStoreTests {
    @Test func savePreservesPermissionsAndBacksUpOutsideConfigDir() throws {
        let dir = try TempDir()
        let backups = try TempDir()
        let path = try dir.write("servers/api.conf", "listen 8080;\n")
        chmod(path, 0o600)

        let document = try ConfigFileStore.load(path)
        let (saved, backup) = try ConfigFileStore.save("listen 9090;\n", over: document, backupRoot: backups.url)

        #expect(try String(contentsOfFile: path, encoding: .utf8) == "listen 9090;\n")
        #expect(saved.content == "listen 9090;\n")

        var st = stat()
        stat(path, &st)
        #expect(st.st_mode & 0o777 == 0o600)

        #expect(try FileManager.default.contentsOfDirectory(atPath: dir.path + "/servers") == ["api.conf"])

        let backupURL = try #require(backup)
        #expect(backupURL.path.hasPrefix(backups.path))
        #expect(try String(contentsOf: backupURL, encoding: .utf8) == "listen 8080;\n")
        stat(backupURL.path, &st)
        #expect(st.st_mode & 0o777 == 0o600)
    }

    @Test func refusesToClobberExternalChanges() throws {
        let dir = try TempDir()
        let backups = try TempDir()
        let path = try dir.write("redis.conf", "port 6379\n")
        let document = try ConfigFileStore.load(path)

        try dir.write("redis.conf", "port 6380 # edited elsewhere\n")

        #expect(throws: ConfigFileError.modifiedExternally) {
            _ = try ConfigFileStore.save("port 7000\n", over: document, backupRoot: backups.url)
        }
        #expect(try String(contentsOfFile: path, encoding: .utf8) == "port 6380 # edited elsewhere\n")

        try ConfigFileStore.save("port 7000\n", over: document, force: true, backupRoot: backups.url)
        #expect(try String(contentsOfFile: path, encoding: .utf8) == "port 7000\n")
    }

    @Test func writesThroughSymlinks() throws {
        let dir = try TempDir()
        let backups = try TempDir()
        let real = try dir.write("real/nginx.conf", "a")
        let link = dir.path + "/link.conf"
        try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: real)

        let document = try ConfigFileStore.load(link)
        #expect(document.resolvedPath == real)
        try ConfigFileStore.save("b", over: document, backupRoot: backups.url)

        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: link) == real)
        #expect(try String(contentsOfFile: real, encoding: .utf8) == "b")
    }

    @Test func prunesOldBackups() throws {
        let dir = try TempDir()
        let backups = try TempDir()
        let path = try dir.write("x.conf", "0")
        var document = try ConfigFileStore.load(path)
        for i in 1...(ConfigFileStore.backupsPerFile + 5) {
            document = try ConfigFileStore.save("\(i)", over: document, backupRoot: backups.url).document
        }
        let directory = ConfigFileStore.backupDirectory(for: document.resolvedPath, root: backups.url)
        #expect(try FileManager.default.contentsOfDirectory(atPath: directory.path).count == ConfigFileStore.backupsPerFile)
    }

    @Test func rejectsBinaryFiles() throws {
        let dir = try TempDir()
        let path = dir.path + "/blob.conf"
        try Data([0x41, 0x00, 0x42]).write(to: URL(fileURLWithPath: path))
        #expect(throws: ConfigFileError.notText) { _ = try ConfigFileStore.load(path) }
    }
}

@Suite("Log tailing")
struct FileTailTests {
    @Test func reportsMissingFileThenPicksItUp() throws {
        let dir = try TempDir()
        let tail = FileTail(path: dir.path + "/svc.log")
        let first = tail.poll()
        #expect(first.allSatisfy { $0.isMeta })
        #expect(first.contains { $0.text.contains("does not exist") })
        #expect(tail.poll().isEmpty)

        try dir.write("svc.log", "hello\nworld\n")
        #expect(tail.poll().map(\.text) == ["hello", "world"])
    }

    @Test func startsWithTheLastLinesAndFollowsAppends() throws {
        let dir = try TempDir()
        try dir.write("svc.log", (1...50).map { "line \($0)" }.joined(separator: "\n") + "\n")
        let tail = FileTail(path: dir.path + "/svc.log", initialLineCount: 3)
        #expect(tail.poll().map(\.text) == ["line 48", "line 49", "line 50"])

        try dir.append("svc.log", "line 51\nline 5")
        #expect(tail.poll().map(\.text) == ["line 51"])
        try dir.append("svc.log", "2\n")
        #expect(tail.poll().map(\.text) == ["line 52"])
    }

    @Test func initialTailDropsTheCutOffFirstLine() throws {
        let dir = try TempDir()
        try dir.write("svc.log", "aaaaaaaaaaaaaaaaaaaa\nbbbb\ncccc\n")
        let tail = FileTail(path: dir.path + "/svc.log", initialLineCount: 10, initialReadBytes: 12)
        #expect(tail.poll().map(\.text) == ["bbbb", "cccc"])
    }

    @Test func handlesTruncationAndRotation() throws {
        let dir = try TempDir()
        try dir.write("svc.log", "old 1\nold 2\n")
        let tail = FileTail(path: dir.path + "/svc.log")
        _ = tail.poll()

        try dir.write("svc.log", "new\n")
        let afterTruncate = tail.poll()
        #expect(afterTruncate.contains { $0.isMeta && $0.text.contains("truncated") })
        #expect(afterTruncate.last?.text == "new")

        try FileManager.default.moveItem(atPath: dir.path + "/svc.log", toPath: dir.path + "/svc.log.1")
        try dir.write("svc.log", "rotated\n")
        let afterRotate = tail.poll()
        #expect(afterRotate.contains { $0.isMeta && $0.text.contains("rotated") })
        #expect(afterRotate.last?.text == "rotated")
    }

    @Test func flushesAnUnterminatedLineOnceOutputGoesQuiet() throws {
        let dir = try TempDir()
        try dir.write("svc.log", "")
        let tail = FileTail(path: dir.path + "/svc.log")
        _ = tail.poll()
        try dir.append("svc.log", "Password: ")
        #expect(tail.poll().isEmpty)
        #expect(tail.poll().isEmpty)
        #expect(tail.poll().isEmpty)
        #expect(tail.poll().map(\.text) == ["Password: "])
    }

    @Test func classifiesAndStripsColor() throws {
        let dir = try TempDir()
        try dir.write("svc.log", "")
        let tail = FileTail(path: dir.path + "/svc.log")
        _ = tail.poll()
        try dir.append("svc.log", "\u{1B}[31mERROR\u{1B}[0m boom\r\n")
        let records = tail.poll()
        #expect(records == [LogRecord(text: "ERROR boom", level: .error)])
    }
}
