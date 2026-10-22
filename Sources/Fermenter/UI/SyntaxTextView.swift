import AppKit
import SwiftUI

public struct SyntaxTextView: NSViewRepresentable {
    @Binding var text: String
    var isEditable: Bool
    var documentID: String
    var language: ConfigLanguage

    public init(
        text: Binding<String>, isEditable: Bool = true, documentID: String = "",
        language: ConfigLanguage = .keyValue
    ) {
        self._text = text
        self.isEditable = isEditable
        self.documentID = documentID
        self.language = language
    }

    public func makeCoordinator() -> Coordinator {
        Coordinator(self)
    }

    public func makeNSView(context: Context) -> NSScrollView {
        let storage = NSTextStorage()
        let layoutManager = NSLayoutManager()
        layoutManager.allowsNonContiguousLayout = true
        storage.addLayoutManager(layoutManager)
        let container = NSTextContainer(
            size: NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude))
        container.widthTracksTextView = false
        layoutManager.addTextContainer(container)

        let textView = NSTextView(frame: .zero, textContainer: container)
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = true
        textView.minSize = .zero
        textView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        textView.autoresizingMask = [.width, .height]
        textView.textContainerInset = NSSize(width: 4, height: 8)

        textView.font = SyntaxHighlighter.font
        textView.isRichText = false
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.isAutomaticSpellingCorrectionEnabled = false
        textView.isAutomaticTextReplacementEnabled = false
        textView.isContinuousSpellCheckingEnabled = false
        textView.smartInsertDeleteEnabled = false
        textView.allowsUndo = true
        textView.usesFindBar = true
        textView.isIncrementalSearchingEnabled = true

        textView.delegate = context.coordinator
        storage.delegate = context.coordinator

        let scrollView = NSScrollView()
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.documentView = textView

        let ruler = LineNumberRulerView(textView: textView, scrollView: scrollView)
        scrollView.verticalRulerView = ruler
        scrollView.hasVerticalRuler = true
        scrollView.rulersVisible = true
        context.coordinator.ruler = ruler

        context.coordinator.language = language
        context.coordinator.load(text, into: textView)
        context.coordinator.documentID = documentID
        textView.isEditable = isEditable
        return scrollView
    }

    public func updateNSView(_ nsView: NSScrollView, context: Context) {
        guard let textView = nsView.documentView as? NSTextView else { return }
        let coordinator = context.coordinator
        coordinator.parent = self
        textView.isEditable = isEditable

        if coordinator.documentID != documentID {
            coordinator.documentID = documentID
            coordinator.language = language
            coordinator.load(text, into: textView)
            textView.undoManager?.removeAllActions()
            textView.scrollToBeginningOfDocument(nil)
        } else if text != coordinator.lastText {
            coordinator.load(text, into: textView)
        }
    }

    @MainActor
    public class Coordinator: NSObject, NSTextViewDelegate, NSTextStorageDelegate {
        var parent: SyntaxTextView
        var documentID = ""
        var lastText = ""
        weak var ruler: LineNumberRulerView?
        nonisolated(unsafe) var language: ConfigLanguage = .keyValue

        init(_ parent: SyntaxTextView) {
            self.parent = parent
        }

        func load(_ text: String, into textView: NSTextView) {
            lastText = text
            textView.string = text
            ruler?.textDidChange()
        }

        public func textDidChange(_ notification: Notification) {
            guard let textView = notification.object as? NSTextView else { return }
            let newText = textView.string
            lastText = newText
            ruler?.textDidChange()
            if parent.text != newText {
                parent.text = newText
            }
        }

        public nonisolated func textStorage(
            _ textStorage: NSTextStorage, didProcessEditing editedMask: NSTextStorageEditActions,
            range editedRange: NSRange, changeInLength delta: Int
        ) {
            guard editedMask.contains(.editedCharacters) else { return }
            let string = textStorage.string as NSString
            let language = self.language
            let range: NSRange
            if language.hasMultilineConstructs, string.length <= 300_000 {
                range = NSRange(location: 0, length: string.length)
            } else {
                let safeRange = NSIntersectionRange(editedRange, NSRange(location: 0, length: string.length))
                range = string.paragraphRange(for: safeRange)
            }
            SyntaxHighlighter.highlight(textStorage, in: range, language: language)
        }
    }
}

// MARK: - Line numbers

final class LineNumberRulerView: NSRulerView {
    private(set) var lineStarts: [Int] = [0]
    private let labelFont = NSFont.monospacedDigitSystemFont(ofSize: 10.5, weight: .regular)

    init(textView: NSTextView, scrollView: NSScrollView) {
        super.init(scrollView: scrollView, orientation: .verticalRuler)
        clientView = textView
        ruleThickness = 34
        clipsToBounds = true
        scrollView.contentView.postsBoundsChangedNotifications = true
        NotificationCenter.default.addObserver(
            self, selector: #selector(contentDidScroll(_:)),
            name: NSView.boundsDidChangeNotification, object: scrollView.contentView)
    }

    required init(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    @objc private func contentDidScroll(_ notification: Notification) {
        needsDisplay = true
    }

    func textDidChange() {
        guard let textView = clientView as? NSTextView else { return }
        lineStarts = Self.lineStarts(in: textView.string as NSString)
        let digits = String(lineStarts.count).count
        let thickness = CGFloat(max(3, digits)) * 7 + 14
        if thickness != ruleThickness { ruleThickness = thickness }
        needsDisplay = true
    }

    static func lineStarts(in string: NSString) -> [Int] {
        let length = string.length
        var starts = [0]
        starts.reserveCapacity(length / 32 + 1)
        let chunk = 8192
        var buffer = [unichar](repeating: 0, count: chunk)
        var location = 0
        while location < length {
            let count = min(chunk, length - location)
            string.getCharacters(&buffer, range: NSRange(location: location, length: count))
            for index in 0..<count where buffer[index] == 0x0A {
                starts.append(location + index + 1)
            }
            location += count
        }
        return starts
    }

    static func lineIndex(containing location: Int, in starts: [Int]) -> Int {
        var low = 0
        var high = starts.count - 1
        while low < high {
            let mid = (low + high + 1) / 2
            if starts[mid] <= location { low = mid } else { high = mid - 1 }
        }
        return low
    }

    override func drawHashMarksAndLabels(in rect: NSRect) {
        let area = rect.intersection(visibleRect)
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        NSBezierPath(rect: visibleRect).setClip()
        NSColor.textBackgroundColor.setFill()
        area.fill()
        NSColor.separatorColor.setFill()
        NSRect(x: bounds.maxX - 1, y: area.minY, width: 1, height: area.height).fill()

        guard let textView = clientView as? NSTextView,
            let layoutManager = textView.layoutManager,
            let container = textView.textContainer,
            let length = textView.textStorage?.length
        else { return }

        let glyphRange = layoutManager.glyphRange(forBoundingRect: textView.visibleRect, in: container)
        let charRange = layoutManager.characterRange(forGlyphRange: glyphRange, actualGlyphRange: nil)
        let attributes: [NSAttributedString.Key: Any] = [
            .font: labelFont, .foregroundColor: NSColor.tertiaryLabelColor,
        ]
        let originY = textView.textContainerOrigin.y

        var line = Self.lineIndex(containing: charRange.location, in: lineStarts)
        while line < lineStarts.count, lineStarts[line] <= NSMaxRange(charRange) {
            let start = lineStarts[line]
            let fragment: NSRect
            if start < length {
                let glyph = layoutManager.glyphIndexForCharacter(at: start)
                fragment = layoutManager.lineFragmentRect(
                    forGlyphAt: glyph, effectiveRange: nil, withoutAdditionalLayout: true)
            } else {
                fragment = layoutManager.extraLineFragmentRect
                if fragment.isEmpty { break }
            }
            let y = convert(NSPoint(x: 0, y: fragment.minY + originY), from: textView).y
            let label = String(line + 1) as NSString
            let size = label.size(withAttributes: attributes)
            label.draw(
                at: NSPoint(x: ruleThickness - size.width - 7, y: y + (fragment.height - size.height) / 2),
                withAttributes: attributes)
            line += 1
        }
    }
}

// MARK: - Highlighting

public enum ConfigLanguage: String, Sendable, CaseIterable {
    case nginx
    case apache
    case ini
    case yaml
    case toml
    case caddyfile
    case keyValue

    var hasMultilineConstructs: Bool { self == .toml }

    static func detect(path: String, serviceBaseName: String) -> ConfigLanguage {
        let name = (path as NSString).lastPathComponent.lowercased()
        switch (name as NSString).pathExtension {
        case "yml", "yaml": return .yaml
        case "toml": return .toml
        case "ini", "cnf": return .ini
        default: break
        }
        if name == "caddyfile" || serviceBaseName == "caddy" { return .caddyfile }
        if serviceBaseName == "nginx" || path.contains("/nginx/") { return .nginx }
        if serviceBaseName == "httpd" || path.contains("/httpd/") { return .apache }
        if ["mysql", "mariadb", "percona-server", "php"].contains(serviceBaseName) { return .ini }
        return .keyValue
    }
}

enum SyntaxHighlighter {
    nonisolated(unsafe) static let font = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)

    private struct Rule {
        let regex: NSRegularExpression
        let color: NSColor
        let group: Int
    }

    private static func rule(
        _ pattern: String, _ color: NSColor, group: Int = 0, options: NSRegularExpression.Options = []
    ) -> Rule {
        Rule(
            regex: try! NSRegularExpression(pattern: pattern, options: options.union(.anchorsMatchLines)),
            color: color, group: group)
    }

    private static let directive = rule(#"^[ \t]*([A-Za-z_][\w.\-]*)"#, .systemPink, group: 1)
    private static let number = rule(#"\b\d+(?:\.\d+)?(?:[kKmMgGtT][bB]?|ms|s|min|h|d)?\b"#, .systemPurple)
    private static let constant = rule(
        #"\b(?:on|off|yes|no|true|false|null|localhost|127\.0\.0\.1)\b"#, .systemPurple,
        options: .caseInsensitive)
    private static let doubleQuoted = rule(#""(?:[^"\\\n]|\\.)*""#, .systemGreen)
    private static let singleQuoted = rule(#"'(?:[^'\\\n]|\\.)*'"#, .systemGreen)
    private static let variable = rule(#"\$\{[^}\n]+\}|%\{[^}\n]+\}|\{\$[^}\n]+\}|\$[A-Za-z_]\w*"#, .systemTeal)
    private static let hashComment = rule(#"^[ \t]*#.*$|(?<=\s)#.*$"#, .systemGray)
    private static let section = rule(#"^[ \t]*\[[^\]\n]+\]"#, .systemOrange)

    private static let rulesByLanguage: [ConfigLanguage: [Rule]] = [
        .keyValue: [directive, number, constant, variable, doubleQuoted, singleQuoted, hashComment],
        .nginx: [
            directive,
            rule(
                #"^[ \t]*(http|server|location|events|upstream|map|geo|types|if|stream|limit_except|mail|split_clients)\b"#,
                .systemOrange, group: 1),
            number, constant, variable, doubleQuoted, singleQuoted, hashComment,
        ],
        .apache: [
            directive,
            rule(#"</?[A-Za-z]+[^>\n]*>"#, .systemOrange),
            number, constant, variable, doubleQuoted, hashComment,
        ],
        .ini: [
            directive, section, number, constant, variable, doubleQuoted, singleQuoted,
            rule(#"^[ \t]*[#;].*$"#, .systemGray),
        ],
        .yaml: [
            rule(#"^[ \t]*(?:-[ \t]+)?([^\s#:\-][^:#\n]*?):(?=\s|$)"#, .systemPink, group: 1),
            rule(#"^[ \t]*-(?=\s)|^(?:---|\.\.\.)$"#, .systemOrange),
            rule(#"(?<=\s)[&*][\w\-]+|!![\w]+"#, .systemTeal),
            number, constant, variable, doubleQuoted, singleQuoted, hashComment,
        ],
        .toml: [
            rule(#"^[ \t]*([\w.\-"']+)[ \t]*="#, .systemPink, group: 1),
            rule(#"^[ \t]*\[\[?[^\]\n]+\]\]?"#, .systemOrange),
            number, constant, doubleQuoted, singleQuoted, hashComment,
            rule(#""""[\s\S]*?"""|'''[\s\S]*?'''"#, .systemGreen),
        ],
        .caddyfile: [
            directive,
            rule(#"^(\S[^{\n]*?)[ \t]*\{[ \t]*$"#, .systemOrange, group: 1),
            rule(#"@[\w\-]+"#, .systemTeal),
            rule(#"\{[\w.\-$]+\}"#, .systemTeal),
            number, constant, doubleQuoted, hashComment,
        ],
    ]

    static func highlight(_ storage: NSTextStorage, in range: NSRange, language: ConfigLanguage) {
        guard range.length > 0 else { return }
        let string = storage.string
        storage.setAttributes([.font: font, .foregroundColor: NSColor.textColor], range: range)
        for rule in rulesByLanguage[language] ?? [] {
            rule.regex.enumerateMatches(in: string, options: [], range: range) { match, _, _ in
                guard let match else { return }
                let target = match.range(at: rule.group)
                if target.location != NSNotFound {
                    storage.addAttribute(.foregroundColor, value: rule.color, range: target)
                }
            }
        }
    }

    static func color(at location: Int, in text: String, language: ConfigLanguage) -> NSColor? {
        let storage = NSTextStorage(string: text)
        highlight(storage, in: NSRange(location: 0, length: storage.length), language: language)
        return storage.attribute(.foregroundColor, at: location, effectiveRange: nil) as? NSColor
    }
}
