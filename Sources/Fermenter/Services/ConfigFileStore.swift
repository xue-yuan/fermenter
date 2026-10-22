import Darwin
import Foundation

struct ConfigDocument: Sendable, Equatable {
    let path: String
    let resolvedPath: String
    let content: String
    let modificationDate: Date?
    let size: UInt64
    let isWritable: Bool
}

enum ConfigFileError: LocalizedError, Equatable {
    case notRegularFile(String)
    case tooLarge(UInt64)
    case notText
    case modifiedExternally
    case writeFailed(String)

    var errorDescription: String? {
        switch self {
        case .notRegularFile(let path):
            return "\(path) is not a regular file."
        case .tooLarge(let size):
            return
                "File is too large to edit here (\(ByteCountFormatter.string(fromByteCount: Int64(size), countStyle: .file)))."
        case .notText:
            return "File is not UTF-8 text."
        case .modifiedExternally:
            return "The file was changed by another program since it was opened."
        case .writeFailed(let reason):
            return reason
        }
    }
}

enum ConfigFileStore {
    static let maxSize: UInt64 = 5 << 20
    static let backupsPerFile = 20

    static var defaultBackupRoot: URL {
        let support =
            FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support")
        return support.appendingPathComponent("Fermenter/Backups", isDirectory: true)
    }

    static func load(_ path: String) throws -> ConfigDocument {
        let expanded = (path as NSString).expandingTildeInPath
        let resolved = URL(fileURLWithPath: expanded).resolvingSymlinksInPath().path

        var st = stat()
        guard stat(resolved, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else {
            throw ConfigFileError.notRegularFile(path)
        }
        let size = UInt64(max(st.st_size, 0))
        guard size <= maxSize else { throw ConfigFileError.tooLarge(size) }

        let data = try Data(contentsOf: URL(fileURLWithPath: resolved))
        guard !data.contains(0), let content = String(data: data, encoding: .utf8) else {
            throw ConfigFileError.notText
        }
        return ConfigDocument(
            path: path,
            resolvedPath: resolved,
            content: content,
            modificationDate: modificationDate(st),
            size: size,
            isWritable: access(resolved, W_OK) == 0)
    }

    @discardableResult
    static func save(
        _ content: String,
        over document: ConfigDocument,
        force: Bool = false,
        backupRoot: URL = defaultBackupRoot
    ) throws -> (document: ConfigDocument, backup: URL?) {
        let target = URL(fileURLWithPath: document.resolvedPath).resolvingSymlinksInPath().path
        var st = stat()
        let exists = stat(target, &st) == 0
        var mode: mode_t = 0o644
        var backup: URL?

        if exists {
            guard (st.st_mode & S_IFMT) == S_IFREG else {
                throw ConfigFileError.notRegularFile(target)
            }
            if !force, modificationDate(st) != document.modificationDate
                || UInt64(max(st.st_size, 0)) != document.size
            {
                throw ConfigFileError.modifiedExternally
            }
            mode = st.st_mode & 0o7777
            backup = try makeBackup(of: target, root: backupRoot)
        }

        let data = Data(content.utf8)
        let directory = (target as NSString).deletingLastPathComponent
        if access(directory, W_OK) == 0 {
            try writeAtomically(data, to: target, mode: mode)
        } else {
            try writeInPlace(data, to: target)
        }

        return (try load(document.path), backup)
    }

    static func backupDirectory(for path: String, root: URL = defaultBackupRoot) -> URL {
        let name = path.replacingOccurrences(of: "/", with: "_")
        return root.appendingPathComponent(name, isDirectory: true)
    }

    private static func makeBackup(of path: String, root: URL) throws -> URL {
        let fm = FileManager.default
        let directory = backupDirectory(for: path, root: root)
        try fm.createDirectory(
            at: directory, withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700])

        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd-HHmmss-SSS"
        let name = (path as NSString).lastPathComponent
        let stamp = formatter.string(from: Date())
        var sequence = 0
        var destination: URL
        repeat {
            destination = directory.appendingPathComponent(String(format: "%@-%03d-%@", stamp, sequence, name))
            sequence += 1
        } while fm.fileExists(atPath: destination.path)

        let data = try Data(contentsOf: URL(fileURLWithPath: path))
        guard fm.createFile(atPath: destination.path, contents: data, attributes: [.posixPermissions: 0o600])
        else {
            throw ConfigFileError.writeFailed("Could not create a backup in \(directory.path).")
        }

        let existing = ((try? fm.contentsOfDirectory(atPath: directory.path)) ?? []).sorted()
        for old in existing.dropLast(backupsPerFile) {
            try? fm.removeItem(at: directory.appendingPathComponent(old))
        }
        return destination
    }

    private static func writeAtomically(_ data: Data, to target: String, mode: mode_t) throws {
        let directory = (target as NSString).deletingLastPathComponent
        let name = (target as NSString).lastPathComponent
        var template = Array("\(directory)/.\(name).fermenter-XXXXXX".utf8CString)
        let fd = mkstemp(&template)
        guard fd >= 0 else {
            throw ConfigFileError.writeFailed("Could not create a temporary file: \(String(cString: strerror(errno)))")
        }
        let tempPath = String(
            decoding: template.prefix(while: { $0 != 0 }).map { UInt8(bitPattern: $0) }, as: UTF8.self)
        var committed = false
        defer {
            if !committed { unlink(tempPath) }
        }

        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        do {
            try handle.write(contentsOf: data)
            try handle.synchronize()
        } catch {
            try? handle.close()
            throw ConfigFileError.writeFailed("Could not write file: \(error.localizedDescription)")
        }
        fchmod(fd, mode)
        try? handle.close()

        guard rename(tempPath, target) == 0 else {
            throw ConfigFileError.writeFailed("Could not replace file: \(String(cString: strerror(errno)))")
        }
        committed = true
    }

    private static func writeInPlace(_ data: Data, to target: String) throws {
        guard let handle = FileHandle(forWritingAtPath: target) else {
            throw ConfigFileError.writeFailed("You don't have permission to write \(target).")
        }
        defer { try? handle.close() }
        do {
            try handle.truncate(atOffset: 0)
            try handle.write(contentsOf: data)
            try handle.synchronize()
        } catch {
            throw ConfigFileError.writeFailed("Could not write file: \(error.localizedDescription)")
        }
    }

    private static func modificationDate(_ st: stat) -> Date {
        Date(
            timeIntervalSince1970: TimeInterval(st.st_mtimespec.tv_sec)
                + TimeInterval(st.st_mtimespec.tv_nsec) / 1_000_000_000)
    }
}
