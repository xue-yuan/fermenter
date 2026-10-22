import AppKit
import Observation
import SwiftUI

enum LogSource: String, CaseIterable, Identifiable {
    case stdout
    case stderr

    var id: String { rawValue }

    var title: String {
        switch self {
        case .stdout: return "Stdout"
        case .stderr: return "Stderr"
        }
    }
}

enum LogFilter: String, CaseIterable, Identifiable {
    case all
    case warnings
    case errors

    var id: String { rawValue }

    var title: String {
        switch self {
        case .all: return "All Levels"
        case .warnings: return "Warnings & Errors"
        case .errors: return "Errors Only"
        }
    }

    var minimumLevel: LogLevel {
        switch self {
        case .all: return .debug
        case .warnings: return .warning
        case .errors: return .error
        }
    }
}

@MainActor
@Observable
final class LogSessionModel {
    static let maxLines = 5000

    private(set) var visibleLines: [LogLine] = []
    private(set) var renderGeneration = 0
    private(set) var pausedCount = 0

    var source: LogSource = .stdout
    var wrapLines = false
    var searchText = "" {
        didSet { if searchText != oldValue { rebuildVisible() } }
    }
    var filter: LogFilter = .all {
        didSet { if filter != oldValue { rebuildVisible() } }
    }
    var isPaused = false {
        didSet { if !isPaused, oldValue { flushPaused() } }
    }

    @ObservationIgnored private var lines: [LogLine] = []
    @ObservationIgnored private var paused: [LogLine] = []
    @ObservationIgnored private var nextID = 0

    func consume(path: String?) async {
        clear()
        guard let path else {
            ingest([.meta("This service doesn't declare a log file.")])
            return
        }
        for await batch in LogTailer.stream(path: path, initialLineCount: 500) {
            ingest(batch)
        }
    }

    func clear() {
        lines.removeAll()
        paused.removeAll()
        pausedCount = 0
        visibleLines.removeAll()
        renderGeneration += 1
    }

    var allVisibleText: String {
        visibleLines.map(\.text).joined(separator: "\n")
    }

    private func ingest(_ records: [LogRecord]) {
        let newLines = records.map { record -> LogLine in
            defer { nextID += 1 }
            return LogLine(id: nextID, text: record.text, level: record.level, isMeta: record.isMeta)
        }
        if isPaused {
            paused.append(contentsOf: newLines)
            if paused.count > Self.maxLines { paused.removeFirst(paused.count - Self.maxLines) }
            pausedCount = paused.count
        } else {
            append(newLines)
        }
    }

    private func flushPaused() {
        let pending = paused
        paused.removeAll()
        pausedCount = 0
        append(pending)
    }

    private func append(_ newLines: [LogLine]) {
        guard !newLines.isEmpty else { return }
        lines.append(contentsOf: newLines)
        if lines.count > Self.maxLines { lines.removeFirst(lines.count - Self.maxLines) }

        var visible = visibleLines
        visible.append(contentsOf: newLines.filter(matches))
        if let oldest = lines.first?.id {
            visible.removeFirst(visible.firstIndex(where: { $0.id >= oldest }) ?? visible.count)
        }
        visibleLines = visible
    }

    private func rebuildVisible() {
        visibleLines = lines.filter(matches)
        renderGeneration += 1
    }

    private func matches(_ line: LogLine) -> Bool {
        guard line.isMeta || line.level >= filter.minimumLevel else { return false }
        guard !searchText.isEmpty else { return true }
        return line.text.range(of: searchText, options: [.caseInsensitive, .diacriticInsensitive]) != nil
    }
}

struct LogConsoleView: View {
    let service: BrewService
    @Bindable var model: LogSessionModel

    private var path: String? {
        if model.source == .stderr, service.hasSeparateErrorLog { return service.stderrLogPath }
        return service.stdoutLogPath ?? service.stderrLogPath
    }

    var body: some View {
        VStack(spacing: 0) {
            toolbar
            Divider()
            LogTextView(
                lines: model.visibleLines,
                generation: model.renderGeneration,
                wrapLines: model.wrapLines)
        }
        .task(id: path) {
            await model.consume(path: path)
        }
    }

    private var toolbar: some View {
        HStack(spacing: 8) {
            if service.hasSeparateErrorLog {
                Picker("Source", selection: $model.source) {
                    ForEach(LogSource.allCases) { Text($0.title).tag($0) }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .fixedSize()
                .help("Choose which log file to follow")
            }

            if let path {
                Text(path)
                    .font(.system(.caption, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.head)
                    .textSelection(.enabled)
                    .help(path)
            }

            Spacer(minLength: 8)

            HStack(spacing: 4) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                TextField("Filter", text: $model.searchText)
                    .textFieldStyle(.plain)
                    .font(.system(size: 12))
                    .frame(width: 130)
                if !model.searchText.isEmpty {
                    Button {
                        model.searchText = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 6))

            Picker("Level", selection: $model.filter) {
                ForEach(LogFilter.allCases) { Text($0.title).tag($0) }
            }
            .labelsHidden()
            .fixedSize()

            Button {
                model.isPaused.toggle()
            } label: {
                Image(systemName: model.isPaused ? "play.fill" : "pause.fill")
                if model.isPaused, model.pausedCount > 0 {
                    Text("\(model.pausedCount)")
                        .monospacedDigit()
                }
            }
            .help(model.isPaused ? "Resume — buffered lines will be appended" : "Pause the log view")

            Toggle(isOn: $model.wrapLines) {
                Image(systemName: "text.alignleft")
            }
            .toggleStyle(.button)
            .help("Wrap long lines")

            Menu {
                Button("Copy Visible Lines") { Desktop.copy(model.allVisibleText) }
                    .disabled(model.visibleLines.isEmpty)
                if let path {
                    Button("Open in Console") { Desktop.openInConsole(path) }
                    Button("Reveal in Finder") { Desktop.reveal(path) }
                }
                Divider()
                Button("Clear") { model.clear() }
            } label: {
                Image(systemName: "ellipsis.circle")
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
        }
        .controlSize(.small)
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
    }
}

struct LogTextView: NSViewRepresentable {
    let lines: [LogLine]
    let generation: Int
    let wrapLines: Bool

    private static let font = NSFont.monospacedSystemFont(ofSize: 11.5, weight: .regular)
    private static let background = NSColor(calibratedWhite: 0.08, alpha: 1)

    @MainActor
    final class Coordinator {
        var generation = -1
        var renderedIDs: [Int] = []
        var renderedLengths: [Int] = []
        var wrapLines: Bool?
        var isFollowing = true
        private weak var scrollView: NSScrollView?
        private weak var textView: NSTextView?
        private var observers: [NSObjectProtocol] = []

        func attach(scrollView: NSScrollView, textView: NSTextView) {
            self.scrollView = scrollView
            self.textView = textView
            textView.postsFrameChangedNotifications = true
            let center = NotificationCenter.default
            observers.append(
                center.addObserver(forName: NSView.frameDidChangeNotification, object: textView, queue: .main) {
                    [weak self] _ in
                    MainActor.assumeIsolated { self?.followIfNeeded() }
                })
            observers.append(
                center.addObserver(forName: NSScrollView.didLiveScrollNotification, object: scrollView, queue: .main) {
                    [weak self] _ in
                    MainActor.assumeIsolated { self?.isFollowing = self?.isAtBottom ?? true }
                })
        }

        func detach() {
            observers.forEach(NotificationCenter.default.removeObserver)
            observers.removeAll()
        }

        func followIfNeeded() {
            guard isFollowing, let textView else { return }
            textView.scrollRangeToVisible(NSRange(location: textView.textStorage?.length ?? 0, length: 0))
        }

        private var isAtBottom: Bool {
            guard let scrollView, let documentView = scrollView.documentView else { return true }
            return scrollView.contentView.bounds.maxY >= documentView.frame.height - 24
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    static func dismantleNSView(_ nsView: NSScrollView, coordinator: Coordinator) {
        coordinator.detach()
    }

    func makeNSView(context: Context) -> NSScrollView {
        let storage = NSTextStorage()
        let layoutManager = NSLayoutManager()
        layoutManager.allowsNonContiguousLayout = true
        storage.addLayoutManager(layoutManager)
        let container = NSTextContainer(
            size: NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude))
        layoutManager.addTextContainer(container)

        let textView = NSTextView(frame: .zero, textContainer: container)
        textView.isEditable = false
        textView.isSelectable = true
        textView.isRichText = false
        textView.usesFindBar = true
        textView.isIncrementalSearchingEnabled = true
        textView.drawsBackground = true
        textView.backgroundColor = Self.background
        textView.textContainerInset = NSSize(width: 8, height: 8)
        textView.isVerticallyResizable = true
        textView.minSize = .zero
        textView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        textView.autoresizingMask = [.width]

        let scrollView = NSScrollView()
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.drawsBackground = true
        scrollView.backgroundColor = Self.background
        scrollView.documentView = textView
        context.coordinator.attach(scrollView: scrollView, textView: textView)
        return scrollView
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        guard let textView = scrollView.documentView as? NSTextView,
            let storage = textView.textStorage
        else { return }
        let coordinator = context.coordinator

        if coordinator.wrapLines != wrapLines {
            coordinator.wrapLines = wrapLines
            applyWrapping(wrapLines, textView: textView, scrollView: scrollView)
        }

        if coordinator.generation != generation {
            coordinator.generation = generation
            storage.setAttributedString(Self.render(lines[...]))
            coordinator.renderedIDs = lines.map(\.id)
            coordinator.renderedLengths = lines.map { ($0.text as NSString).length + 1 }
            coordinator.isFollowing = true
            coordinator.followIfNeeded()
            return
        }

        var removeCount = 0
        var removeLength = 0
        let oldest = lines.first?.id ?? Int.max
        while removeCount < coordinator.renderedIDs.count, coordinator.renderedIDs[removeCount] < oldest {
            removeLength += coordinator.renderedLengths[removeCount]
            removeCount += 1
        }
        let newest = coordinator.renderedIDs.last ?? Int.min
        let firstNew = lines.lastIndex(where: { $0.id <= newest }).map { $0 + 1 } ?? lines.startIndex
        let appended = lines[firstNew...]
        guard removeCount > 0 || !appended.isEmpty else { return }

        storage.beginEditing()
        if removeLength > 0 {
            storage.deleteCharacters(in: NSRange(location: 0, length: min(removeLength, storage.length)))
        }
        if !appended.isEmpty {
            storage.append(Self.render(appended))
        }
        storage.endEditing()

        coordinator.renderedIDs.removeFirst(removeCount)
        coordinator.renderedLengths.removeFirst(removeCount)
        coordinator.renderedIDs.append(contentsOf: appended.map(\.id))
        coordinator.renderedLengths.append(contentsOf: appended.map { ($0.text as NSString).length + 1 })

        coordinator.followIfNeeded()
    }

    private func applyWrapping(_ wrap: Bool, textView: NSTextView, scrollView: NSScrollView) {
        guard let container = textView.textContainer else { return }
        scrollView.hasHorizontalScroller = !wrap
        textView.isHorizontallyResizable = !wrap
        container.widthTracksTextView = wrap
        if wrap {
            let width = scrollView.contentSize.width
            textView.frame.size.width = width
            container.containerSize = NSSize(width: width, height: CGFloat.greatestFiniteMagnitude)
        } else {
            container.containerSize = NSSize(
                width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        }
    }

    private static func render(_ lines: ArraySlice<LogLine>) -> NSAttributedString {
        let result = NSMutableAttributedString()
        for line in lines {
            result.append(
                NSAttributedString(
                    string: line.text + "\n",
                    attributes: [.font: font, .foregroundColor: color(for: line)]))
        }
        return result
    }

    private static func color(for line: LogLine) -> NSColor {
        if line.isMeta { return .systemTeal }
        switch line.level {
        case .error: return .systemRed
        case .warning: return .systemYellow
        case .debug: return NSColor(calibratedWhite: 0.55, alpha: 1)
        case .info: return NSColor(calibratedWhite: 0.9, alpha: 1)
        }
    }
}
