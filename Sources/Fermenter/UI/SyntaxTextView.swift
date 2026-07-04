import AppKit
import SwiftUI

public struct SyntaxTextView: NSViewRepresentable {
    @Binding var text: String

    public init(text: Binding<String>) {
        self._text = text
    }

    public func makeCoordinator() -> Coordinator {
        Coordinator(self)
    }

    public func makeNSView(context: Context) -> NSScrollView {
        let scrollView = NSScrollView()
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = true
        scrollView.autohidesScrollers = true

        let contentSize = scrollView.contentSize

        let textView = NSTextView(
            frame: NSRect(x: 0, y: 0, width: contentSize.width, height: contentSize.height))
        textView.autoresizingMask = [.width, .height]
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = true
        textView.maxSize = NSSize(
            width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        textView.minSize = NSSize(width: 0.0, height: contentSize.height)
        textView.textContainer?.containerSize = NSSize(
            width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        textView.textContainer?.widthTracksTextView = false

        textView.font = NSFont.monospacedSystemFont(ofSize: 12.0, weight: .regular)
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.isAutomaticSpellingCorrectionEnabled = false
        textView.isAutomaticTextReplacementEnabled = false
        textView.allowsUndo = true

        textView.delegate = context.coordinator
        scrollView.documentView = textView

        textView.string = text
        context.coordinator.highlight(textView: textView)

        return scrollView
    }

    public func updateNSView(_ nsView: NSScrollView, context: Context) {
        guard let textView = nsView.documentView as? NSTextView else { return }
        if textView.string != text {
            textView.string = text
            context.coordinator.highlight(textView: textView)
        }
    }

    @MainActor
    public class Coordinator: NSObject, NSTextViewDelegate {
        var parent: SyntaxTextView

        init(_ parent: SyntaxTextView) {
            self.parent = parent
        }

        public func textDidChange(_ notification: Notification) {
            guard let textView = notification.object as? NSTextView else { return }
            let newText = textView.string
            if parent.text != newText {
                parent.text = newText
            }
            highlight(textView: textView)
        }

        func highlight(textView: NSTextView) {
            guard let textStorage = textView.textStorage else { return }
            let string = textStorage.string
            let totalRange = NSRange(location: 0, length: string.utf16.count)

            textStorage.beginEditing()
            let baseFont = NSFont.monospacedSystemFont(ofSize: 12.0, weight: .regular)

            let isDarkMode = NSApp.effectiveAppearance.bestMatch_custom()
            let textColor = isDarkMode ? NSColor.textColor : NSColor.textColor

            textStorage.setAttributes(
                [
                    .font: baseFont,
                    .foregroundColor: textColor,
                ], range: totalRange)

            let commentColor = NSColor.systemGray
            let keywordColor = NSColor.systemPink
            let numberColor = NSColor.systemPurple
            let stringColor = NSColor.systemGreen

            func applyRegex(pattern: String, color: NSColor) {
                guard let regex = try? NSRegularExpression(pattern: pattern, options: []) else {
                    return
                }
                let matches = regex.matches(in: string, options: [], range: totalRange)
                for match in matches {
                    textStorage.addAttribute(.foregroundColor, value: color, range: match.range)
                }
            }

            applyRegex(pattern: #"("[^"\\]*(?:\\.[^"\\]*)*")"#, color: stringColor)
            applyRegex(pattern: #"('[^'\\]*(?:\\.[^'\\]*)*')"#, color: stringColor)

            applyRegex(pattern: #"\b\d+\b"#, color: numberColor)
            applyRegex(pattern: #"\b(127\.0\.0\.1|localhost)\b"#, color: numberColor)

            let keywords = [
                "server", "listen", "location", "include", "root", "index",
                "port", "bind", "daemon", "worker_processes", "http", "events",
                "upstream", "proxy_pass", "proxy_set_header", "error_log", "access_log",
                "save", "dir", "dbfilename", "requirepass", "maxmemory", "appendonly",
            ]
            let keywordPattern = "\\b(" + keywords.joined(separator: "|") + ")\\b"
            applyRegex(pattern: keywordPattern, color: keywordColor)

            applyRegex(pattern: #"(#.*|;.*|//.*)"#, color: commentColor)

            textStorage.endEditing()
        }
    }
}

extension NSAppearance {
    fileprivate func bestMatch_custom() -> Bool {
        if self.name == .darkAqua || self.name == .vibrantDark {
            return true
        }
        if #available(macOS 10.14, *) {
            return self.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
        }
        return false
    }
}
