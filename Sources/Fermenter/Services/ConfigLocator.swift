import Darwin
import Foundation

enum ConfigLocator {
    static let maxFiles = 64
    static let maxDepth = 4
    private static let maxScanSize = 2 << 20

    private static let configExtensions: Set<String> = [
        "conf", "cnf", "cfg", "ini", "yml", "yaml", "toml", "hcl", "properties",
    ]
    private static let configFlags: Set<String> = [
        "-c", "-f", "--config", "--conf", "--config-file", "--conf-file", "-config",
        "--defaults-file", "--defaults-extra-file",
    ]

    private static let includePattern = try! NSRegularExpression(
        pattern:
            #"^[ \t]*(include_dir|!includedir|include_if_exists|includeoptional|include|!include)(?:[ \t]*=[ \t]*|[ \t]+)['"]?([^'";#\s]+)['"]?"#,
        options: [.caseInsensitive, .anchorsMatchLines])
    private static let confDirPattern = try! NSRegularExpression(
        pattern: #"^[ \t]*conf-dir[ \t]*=[ \t]*([^,\s]+)(?:,(\S+))?"#,
        options: [.anchorsMatchLines])
    private static let confFilePattern = try! NSRegularExpression(
        pattern: #"^[ \t]*conf-file[ \t]*=[ \t]*(\S+)"#, options: [.anchorsMatchLines])

    static func locate(for service: BrewService, prefix: String = BrewCLI.brewPrefix) -> [String] {
        var roots = configPaths(fromArguments: programArguments(plistPath: service.file))
        if roots.isEmpty,
            let conventional = ServiceCatalog.conventionalConfigPaths(for: service, etc: "\(prefix)/etc")
                .first(where: isRegularFile)
        {
            roots = [conventional]
        }
        return expandIncludes(roots: roots)
    }

    static func programArguments(plistPath: String?) -> [String] {
        guard let plistPath, !plistPath.isEmpty else { return [] }
        let url = URL(fileURLWithPath: (plistPath as NSString).expandingTildeInPath)
        guard let data = try? Data(contentsOf: url),
            let plist = try? PropertyListSerialization.propertyList(from: data, format: nil)
                as? [String: Any]
        else { return [] }
        return plist["ProgramArguments"] as? [String] ?? []
    }

    static func configPaths(fromArguments args: [String]) -> [String] {
        var found: [String] = []
        func add(_ raw: String, requireExtension: Bool) {
            let path = (raw as NSString).expandingTildeInPath
            guard path.hasPrefix("/"), !found.contains(path), isRegularFile(path) else { return }
            if requireExtension && !looksLikeConfig(path) { return }
            found.append(path)
        }

        for (index, arg) in args.enumerated() where index > 0 {
            add(arg, requireExtension: true)
            if let eq = arg.firstIndex(of: "=") {
                let flag = String(arg[..<eq])
                let value = String(arg[arg.index(after: eq)...])
                add(value, requireExtension: !configFlags.contains(flag))
            }
            if configFlags.contains(arg), index + 1 < args.count {
                add(args[index + 1], requireExtension: false)
            }
            if arg == "-D", index + 1 < args.count {
                let dataDir = (args[index + 1] as NSString).expandingTildeInPath
                for name in ["postgresql.conf", "pg_hba.conf", "pg_ident.conf"] {
                    add((dataDir as NSString).appendingPathComponent(name), requireExtension: false)
                }
            }
        }
        return found
    }

    static func expandIncludes(roots: [String]) -> [String] {
        var result: [String] = []
        var queue: [(path: String, depth: Int, rootDir: String)] = roots.map {
            ($0, 0, ($0 as NSString).deletingLastPathComponent)
        }
        while !queue.isEmpty, result.count < maxFiles {
            let item = queue.removeFirst()
            guard !result.contains(item.path) else { continue }
            result.append(item.path)
            guard item.depth < maxDepth, let content = readText(item.path) else { continue }
            for include in includedFiles(in: item.path, content: content, rootDir: item.rootDir)
            where !result.contains(include) {
                queue.append((include, item.depth + 1, item.rootDir))
            }
        }
        return result
    }

    static func includedFiles(in path: String, content: String, rootDir: String) -> [String] {
        let fileDir = (path as NSString).deletingLastPathComponent
        let range = NSRange(content.startIndex..., in: content)
        var files: [String] = []

        func resolve(_ raw: String) -> [String] {
            let expanded = (raw as NSString).expandingTildeInPath
            if expanded.hasPrefix("/") { return [expanded] }
            return [fileDir, rootDir].map { ($0 as NSString).appendingPathComponent(expanded) }
        }

        func addFiles(matching pattern: String) {
            for candidate in resolve(pattern) {
                let matches = glob(candidate).filter(isRegularFile)
                if !matches.isEmpty {
                    files.append(contentsOf: matches)
                    return
                }
            }
        }

        func addDirectory(_ raw: String, filter: (String) -> Bool) {
            for dir in resolve(raw) where isDirectory(dir) {
                let entries = (try? FileManager.default.contentsOfDirectory(atPath: dir)) ?? []
                files.append(
                    contentsOf: entries.sorted()
                        .filter { !$0.hasPrefix(".") && filter($0) }
                        .map { (dir as NSString).appendingPathComponent($0) }
                        .filter(isRegularFile))
                return
            }
        }

        for match in includePattern.matches(in: content, range: range) {
            guard let keywordRange = Range(match.range(at: 1), in: content),
                let valueRange = Range(match.range(at: 2), in: content)
            else { continue }
            let keyword = content[keywordRange].lowercased()
            let value = String(content[valueRange])
            if keyword == "include_dir" || keyword == "!includedir" {
                addDirectory(value) { name in
                    let ext = (name as NSString).pathExtension
                    return ext == "conf" || ext == "cnf"
                }
            } else {
                addFiles(matching: value)
            }
        }

        for match in confDirPattern.matches(in: content, range: range) {
            guard let dirRange = Range(match.range(at: 1), in: content) else { continue }
            let filter = Range(match.range(at: 2), in: content).map { String(content[$0]) }
            addDirectory(String(content[dirRange])) { name in
                guard let filter else { return true }
                let parts = filter.split(separator: ",").map(String.init)
                if parts.contains(where: { $0.hasPrefix("*") }) {
                    return parts.contains { fnmatch($0, name, 0) == 0 }
                }
                return !parts.contains { name.hasSuffix($0) }
            }
        }

        for match in confFilePattern.matches(in: content, range: range) {
            guard let fileRange = Range(match.range(at: 1), in: content) else { continue }
            addFiles(matching: String(content[fileRange]))
        }

        return files
    }

    // MARK: - File helpers

    static func looksLikeConfig(_ path: String) -> Bool {
        let name = (path as NSString).lastPathComponent
        return configExtensions.contains((name as NSString).pathExtension.lowercased())
            || name == "Caddyfile"
    }

    static func isRegularFile(_ path: String) -> Bool {
        var st = stat()
        return stat(path, &st) == 0 && (st.st_mode & S_IFMT) == S_IFREG
    }

    static func isDirectory(_ path: String) -> Bool {
        var st = stat()
        return stat(path, &st) == 0 && (st.st_mode & S_IFMT) == S_IFDIR
    }

    private static func readText(_ path: String) -> String? {
        guard let handle = FileHandle(forReadingAtPath: path) else { return nil }
        defer { try? handle.close() }
        guard let data = try? handle.read(upToCount: maxScanSize), !data.contains(0) else {
            return nil
        }
        return String(data: data, encoding: .utf8)
    }

    static func glob(_ pattern: String) -> [String] {
        guard pattern.contains(where: { "*?[".contains($0) }) else { return [pattern] }
        var result = glob_t()
        defer { globfree(&result) }
        guard Darwin.glob(pattern, 0, nil, &result) == 0 else { return [] }
        return (0..<Int(result.gl_pathc)).compactMap { index in
            result.gl_pathv[index].map { String(cString: $0) }
        }.sorted()
    }
}
