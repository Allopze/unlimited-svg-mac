import AppKit
import SwiftUI

private let sourceBackground = NSColor(name: nil) { appearance in
    var color = NSColor.textBackgroundColor
    appearance.performAsCurrentDrawingAppearance {
        color = color.blended(withFraction: 0.045, of: .labelColor) ?? color
    }
    return color
}

struct SVGSourceView: NSViewRepresentable {
    let source: String
    let streaming: Bool
    var editable: Bool = false
    let accessibilityTitle: String
    var onEdit: ((String) -> Void)? = nil

    func makeNSView(context: Context) -> SVGSourceScrollView { SVGSourceScrollView() }

    func updateNSView(_ view: SVGSourceScrollView, context: Context) {
        view.update(source: source, streaming: streaming, editable: editable, onEdit: onEdit)
        view.textView.setAccessibilityLabel(accessibilityTitle)
    }
}

final class SVGSourceScrollView: NSScrollView, NSTextViewDelegate {
    let textView = NSTextView(usingTextLayoutManager: false)
    private lazy var lineNumbers = SourceLineNumbers(scrollView: self, textView: textView)
    private var displayed: NSString = ""
    private var lastExternalSource: String = ""
    private var syntax = SVGSourceSyntax()
    private var wasStreaming = false
    private var pendingTail = false
    private var onEdit: ((String) -> Void)?
    private var debounceTask: Task<Void, Never>?
    private var applyingProgrammaticUpdate = false

    init() {
        super.init(frame: .zero)
        backgroundColor = sourceBackground
        hasVerticalScroller = true
        hasHorizontalScroller = true
        autohidesScrollers = true

        textView.isEditable = false
        textView.isSelectable = true
        textView.isRichText = false
        textView.allowsUndo = false
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.isAutomaticTextReplacementEnabled = false
        textView.usesFindBar = true
        textView.backgroundColor = sourceBackground
        textView.textContainerInset = NSSize(width: 10, height: 12)
        textView.textContainer?.lineFragmentPadding = 0
        textView.textContainer?.widthTracksTextView = false
        textView.textContainer?.containerSize = NSSize(width: CGFloat.greatestFiniteMagnitude,
                                                       height: CGFloat.greatestFiniteMagnitude)
        textView.font = SVGSourceSyntax.font
        textView.defaultParagraphStyle = SVGSourceSyntax.paragraphStyle
        textView.typingAttributes = [
            .font: SVGSourceSyntax.font,
            .paragraphStyle: SVGSourceSyntax.paragraphStyle,
            .foregroundColor: NSColor.labelColor
        ]
        textView.isHorizontallyResizable = true
        textView.isVerticallyResizable = true
        textView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        textView.layoutManager?.allowsNonContiguousLayout = true
        textView.delegate = self
        documentView = textView

        hasVerticalRuler = true
        verticalRulerView = lineNumbers
        rulersVisible = true
    }

    required init?(coder: NSCoder) { nil }

    deinit {
        debounceTask?.cancel()
    }

    func update(source: String, streaming: Bool, editable: Bool, onEdit: ((String) -> Void)?) {
        defer { wasStreaming = streaming }
        self.onEdit = onEdit
        let allowEditing = editable && !streaming
        if textView.isEditable != allowEditing {
            textView.isEditable = allowEditing
            textView.allowsUndo = allowEditing
        }

        let next = source as NSString
        if source == lastExternalSource && (displayed as String) != source && !streaming {
            return
        }
        lastExternalSource = source
        if (displayed as String) == source && (textView.string as NSString) == next {
            return
        }

        let previousLength = displayed.length
        let nextLength = next.length
        let isAppend = streaming && nextLength >= previousLength && next.compare(
            displayed as String, options: .literal, range: NSRange(location: 0, length: previousLength)
        ) == .orderedSame
        guard !isAppend || nextLength != previousLength, let storage = textView.textStorage else { return }

        let viewport = contentView.bounds
        let distanceFromBottom = textView.frame.maxY - viewport.maxY
        let followsTail = (streaming || wasStreaming) && (pendingTail || previousLength == 0 || distanceFromBottom <= 8)
        let selection = textView.selectedRange()
        let start = isAppend ? previousLength : 0
        let suffix = next.substring(from: start)
        let characters = Array(suffix.utf16)

        applyingProgrammaticUpdate = true
        defer { applyingProgrammaticUpdate = false }

        if !isAppend {
            syntax = SVGSourceSyntax()
            lineNumbers.reset()
        }
        lineNumbers.append(characters, at: start)
        let styled = syntax.highlight(suffix, characters: characters)
        storage.beginEditing()
        storage.replaceCharacters(in: NSRange(location: start, length: storage.length - start), with: styled)
        storage.endEditing()
        displayed = next
        lineNumbers.needsDisplay = true

        if !isAppend {
            let location = min(selection.location, nextLength)
            textView.setSelectedRange(NSRange(location: location, length: min(selection.length, nextLength - location)))
        }
        if followsTail {
            pendingTail = true
            needsLayout = true
        } else if !isAppend {
            scroll(to: viewport.origin)
        }
    }

    func textDidChange(_ notification: Notification) {
        guard !applyingProgrammaticUpdate, textView.isEditable, let storage = textView.textStorage else { return }
        let current = textView.string
        let next = current as NSString
        displayed = next

        let selectedRanges = textView.selectedRanges
        let characters = Array(current.utf16)
        syntax = SVGSourceSyntax()
        lineNumbers.reset()
        lineNumbers.append(characters, at: 0)
        let ranges = syntax.tokenRanges(characters: characters)

        storage.beginEditing()
        storage.setAttributes([
            .font: SVGSourceSyntax.font,
            .paragraphStyle: SVGSourceSyntax.paragraphStyle,
            .foregroundColor: NSColor.labelColor
        ], range: NSRange(location: 0, length: storage.length))
        for (range, color) in ranges {
            storage.addAttribute(.foregroundColor, value: color, range: range)
        }
        storage.endEditing()
        textView.selectedRanges = selectedRanges
        lineNumbers.needsDisplay = true

        debounceTask?.cancel()
        let callback = onEdit
        debounceTask = Task { @MainActor in
            do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
            callback?(current)
        }
    }

    override func layout() {
        super.layout()
        guard pendingTail, contentView.bounds.height > 0 else { return }
        pendingTail = false
        // The scroll view may receive its first snapshot before SwiftUI gives it a viewport.
        let x = contentView.bounds.minX
        textView.scrollRangeToVisible(NSRange(location: displayed.length, length: 0))
        let bottom = max(0, textView.frame.maxY - contentView.bounds.height)
        scroll(to: NSPoint(x: x, y: bottom))
    }

    private func scroll(to origin: NSPoint) {
        let bounds = NSRect(origin: origin, size: contentView.bounds.size)
        contentView.scroll(to: contentView.constrainBoundsRect(bounds).origin)
        reflectScrolledClipView(contentView)
    }
}

private final class SourceLineNumbers: NSRulerView {
    private weak var textView: NSTextView?
    private var starts = [0]
    private var previousWasCR = false

    init(scrollView: NSScrollView, textView: NSTextView) {
        self.textView = textView
        super.init(scrollView: scrollView, orientation: .verticalRuler)
        clientView = textView
        ruleThickness = 42
    }

    required init(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var isFlipped: Bool { true }

    func reset() {
        starts = [0]
        previousWasCR = false
    }

    func append(_ characters: [UInt16], at offset: Int) {
        for (index, character) in characters.enumerated() {
            let next = offset + index + 1
            switch character {
            case 10 where previousWasCR: starts[starts.count - 1] = next
            case 10, 13, 0x2028, 0x2029: starts.append(next)
            default: break
            }
            previousWasCR = character == 13
        }
    }

    override func drawHashMarksAndLabels(in rect: NSRect) {
        sourceBackground.setFill()
        bounds.fill()

        guard let textView, let manager = textView.layoutManager, let container = textView.textContainer else { return }
        let origin = textView.textContainerOrigin
        let visible = textView.visibleRect
        let lineArea = NSRect(x: 0, y: visible.minY - origin.y,
                              width: max(1, textView.bounds.width), height: visible.height)
        let visibleGlyphs = manager.glyphRange(forBoundingRect: lineArea, in: container)
        if visibleGlyphs.length > 0 {
            manager.enumerateLineFragments(forGlyphRange: visibleGlyphs) { line, _, _, glyphs, _ in
                let index = manager.characterIndexForGlyph(at: glyphs.location)
                self.drawNumber(self.lineNumber(at: index), line: line, in: textView)
            }
        }
        if starts.last == textView.textStorage?.length, manager.extraLineFragmentTextContainer === container {
            drawNumber(starts.count, line: manager.extraLineFragmentRect, in: textView)
        }
    }

    private func drawNumber(_ number: Int, line: NSRect, in textView: NSTextView) {
        let lineRect = convert(line.offsetBy(dx: 0, dy: textView.textContainerOrigin.y), from: textView)
        guard lineRect.maxY > bounds.minY, lineRect.minY < bounds.maxY else { return }
        let value = NSAttributedString(string: String(number), attributes: [
            .font: SVGSourceSyntax.font, .foregroundColor: NSColor.secondaryLabelColor
        ])
        let size = value.size()
        value.draw(at: NSPoint(x: bounds.maxX - size.width - 8, y: lineRect.minY))
    }

    private func lineNumber(at index: Int) -> Int {
        var lower = 0
        var upper = starts.count
        while lower < upper {
            let middle = (lower + upper) / 2
            if starts[middle] <= index { lower = middle + 1 }
            else { upper = middle }
        }
        return lower
    }
}

@MainActor
private struct SVGSourceSyntax {
    private enum Mode {
        case text, opening, declaration(Int), name, tag, value(UInt16), comment(Int)
    }

    private enum Token {
        case text, tag, attribute, value, comment

        @MainActor var color: NSColor {
            switch self {
            case .text: .labelColor
            case .tag: SVGSourceSyntax.tagColor
            case .attribute: SVGSourceSyntax.attributeColor
            case .value: SVGSourceSyntax.valueColor
            case .comment: .secondaryLabelColor
            }
        }
    }

    static let font = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)
    static let paragraphStyle: NSParagraphStyle = {
        let style = NSMutableParagraphStyle()
        style.lineSpacing = 3
        return style
    }()
    private static let tagColor = ink(.systemBlue)
    private static let attributeColor = ink(.systemPurple)
    private static let valueColor = ink(.systemOrange)
    private var mode = Mode.text

    mutating func highlight(_ source: String, characters: [UInt16]) -> NSAttributedString {
        let result = NSMutableAttributedString(string: source, attributes: [
            .font: Self.font, .paragraphStyle: Self.paragraphStyle, .foregroundColor: NSColor.labelColor
        ])
        for (range, color) in tokenRanges(characters: characters) {
            result.addAttribute(.foregroundColor, value: color, range: range)
        }
        return result
    }

    mutating func tokenRanges(characters: [UInt16]) -> [(NSRange, NSColor)] {
        var ranges: [(NSRange, NSColor)] = []
        var previous = Token.text
        var start = 0
        for (index, character) in characters.enumerated() {
            let token = scan(character)
            if token != previous {
                if previous != .text && index > start {
                    ranges.append((NSRange(location: start, length: index - start), previous.color))
                }
                previous = token
                start = index
            }
        }
        if previous != .text && characters.count > start {
            ranges.append((NSRange(location: start, length: characters.count - start), previous.color))
        }
        return ranges
    }

    private mutating func scan(_ character: UInt16) -> Token {
        switch mode {
        case .text:
            guard character == 60 else { return .text } // <
            mode = .opening
            return .tag
        case .opening:
            switch character {
            case 33: mode = .declaration(0) // !
            case 47, 63: mode = .name       // / ?
            case 62: mode = .text          // >
            default: mode = .name
            }
            return .tag
        case .declaration(let dashes):
            if character == 45 {              // -
                mode = dashes == 1 ? .comment(0) : .declaration(dashes + 1)
                return .comment
            }
            mode = .tag
            return scan(character)
        case .name:
            if character == 62 { mode = .text }
            else if isSpace(character) || character == 47 { mode = .tag }
            return .tag
        case .tag:
            if character == 62 {
                mode = .text
                return .tag
            }
            if character == 34 || character == 39 { // " '
                mode = .value(character)
                return .value
            }
            return isSpace(character) || character == 61 || character == 47 || character == 63 ? .tag : .attribute
        case .value(let quote):
            if character == quote { mode = .tag }
            return .value
        case .comment(let dashes):
            if character == 62 && dashes >= 2 { mode = .text }
            else { mode = .comment(character == 45 ? min(2, dashes + 1) : 0) }
            return .comment
        }
    }

    private func isSpace(_ character: UInt16) -> Bool {
        character == 32 || character == 9 || character == 10 || character == 13
    }

    private static func ink(_ color: NSColor) -> NSColor {
        NSColor(name: nil) { appearance in
            var result = NSColor.labelColor
            appearance.performAsCurrentDrawingAppearance {
                result = color.blended(withFraction: 0.4, of: .labelColor) ?? .labelColor
            }
            return result
        }
    }
}
