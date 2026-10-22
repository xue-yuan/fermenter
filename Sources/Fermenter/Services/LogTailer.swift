import Darwin
import Foundation

final class FileTail {
    let path: String
    private let initialLineCount: Int
    private let initialReadBytes: UInt64
    private let maxReadPerPoll: Int
    private let maxBacklog: UInt64

    private var handle: FileHandle?
    private var inode: ino_t = 0
    private var device: dev_t = 0
    private var offset: UInt64 = 0
    private var partial = Data()
    private var idlePolls = 0
    private var hasOpenedOnce = false
    private var reportedProblem = false
    private var discardUntilNewline = false

    init(
        path: String,
        initialLineCount: Int = 500,
        initialReadBytes: UInt64 = 256 * 1024,
        maxReadPerPoll: Int = 4 << 20,
        maxBacklog: UInt64 = 16 << 20
    ) {
        self.path = path
        self.initialLineCount = initialLineCount
        self.initialReadBytes = initialReadBytes
        self.maxReadPerPoll = maxReadPerPoll
        self.maxBacklog = maxBacklog
    }

    deinit {
        try? handle?.close()
    }

    func poll() -> [LogRecord] {
        var out: [LogRecord] = []
        var st = stat()
        guard stat(path, &st) == 0 else {
            if handle != nil {
                closeHandle()
                out.append(.meta("Log file was removed. Waiting for it to reappear…"))
            } else if !reportedProblem {
                out.append(.meta("Log file does not exist yet: \(path)"))
                out.append(.meta("Waiting for the service to write logs…"))
            }
            reportedProblem = true
            return out
        }
        guard (st.st_mode & S_IFMT) == S_IFREG else {
            if !reportedProblem { out.append(.meta("Not a regular file: \(path)")) }
            reportedProblem = true
            return out
        }

        let size = UInt64(max(st.st_size, 0))

        if handle == nil || st.st_ino != inode || st.st_dev != device {
            let wasOpen = hasOpenedOnce
            closeHandle()
            guard let newHandle = FileHandle(forReadingAtPath: path) else {
                if !reportedProblem { out.append(.meta("Permission denied reading \(path)")) }
                reportedProblem = true
                return out
            }
            handle = newHandle
            inode = st.st_ino
            device = st.st_dev
            reportedProblem = false
            hasOpenedOnce = true
            if wasOpen {
                out.append(.meta("Log file was rotated or recreated."))
                offset = 0
            } else {
                out.append(contentsOf: readInitialTail(size: size))
                return out
            }
        }

        if size < offset {
            out.append(.meta("Log file was truncated."))
            offset = 0
            partial.removeAll()
            discardUntilNewline = false
        }

        if size - offset > maxBacklog {
            let keep = min(maxBacklog, 1 << 20)
            let skipped = size - offset - keep
            out.append(
                .meta(
                    "Skipped \(ByteCountFormatter.string(fromByteCount: Int64(skipped), countStyle: .file)) of fast log output."
                ))
            offset = size - keep
            partial.removeAll()
            discardUntilNewline = true
        }

        if size > offset {
            let chunk = readChunk(upTo: size)
            out.append(contentsOf: split(chunk))
            idlePolls = 0
        } else if !partial.isEmpty {
            idlePolls += 1
            if idlePolls >= 3 {
                out.append(LogRecord(raw: String(decoding: partial, as: UTF8.self)))
                partial.removeAll()
                idlePolls = 0
            }
        }
        return out
    }

    private func closeHandle() {
        try? handle?.close()
        handle = nil
        partial.removeAll()
        discardUntilNewline = false
    }

    private func readChunk(upTo size: UInt64) -> Data {
        guard let handle, size > offset else { return Data() }
        let length = Int(min(size - offset, UInt64(maxReadPerPoll)))
        do {
            try handle.seek(toOffset: offset)
            let data = try handle.read(upToCount: length) ?? Data()
            offset += UInt64(data.count)
            return data
        } catch {
            return Data()
        }
    }

    private func readInitialTail(size: UInt64) -> [LogRecord] {
        let start = size > initialReadBytes ? size - initialReadBytes : 0
        offset = start
        var data = Data()
        while offset < size {
            let chunk = readChunk(upTo: size)
            if chunk.isEmpty { break }
            data.append(chunk)
        }
        discardUntilNewline = start > 0
        let lines = split(data)
        return Array(lines.suffix(initialLineCount))
    }

    private func split(_ data: Data) -> [LogRecord] {
        guard !data.isEmpty else { return [] }
        partial.append(data)
        if discardUntilNewline {
            guard let newline = partial.firstIndex(of: 0x0A) else {
                partial.removeAll()
                return []
            }
            partial = Data(partial[partial.index(after: newline)...])
            discardUntilNewline = false
        }
        var records: [LogRecord] = []
        var lineStart = partial.startIndex
        while let newline = partial[lineStart...].firstIndex(of: 0x0A) {
            var line = partial[lineStart..<newline]
            if line.last == 0x0D { line = line.dropLast() }
            records.append(LogRecord(raw: String(decoding: line, as: UTF8.self)))
            lineStart = partial.index(after: newline)
        }
        partial = Data(partial[lineStart...])
        if partial.count > 64 * 1024 {
            records.append(LogRecord(raw: String(decoding: partial, as: UTF8.self)))
            partial.removeAll()
        }
        return records
    }
}

enum LogTailer {
    static func stream(
        path: String,
        initialLineCount: Int = 500,
        pollInterval: Duration = .milliseconds(250)
    ) -> AsyncStream<[LogRecord]> {
        AsyncStream(bufferingPolicy: .bufferingNewest(64)) { continuation in
            let task = Task.detached(priority: .utility) {
                let tail = FileTail(path: path, initialLineCount: initialLineCount)
                while !Task.isCancelled {
                    let records = tail.poll()
                    if !records.isEmpty { continuation.yield(records) }
                    try? await Task.sleep(for: pollInterval)
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}
