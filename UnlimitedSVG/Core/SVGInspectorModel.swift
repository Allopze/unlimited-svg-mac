import CoreGraphics
import Foundation

/// A normalized palette color extracted from SVG `fill`, `stroke`, and `stop-color` attributes.
public struct SVGPaletteColor: Identifiable, Equatable, Sendable {
    public let id: String
    public let rawColor: String
    public let normalizedHex: String?
    public let usageCount: Int

    public init(id: String, rawColor: String, normalizedHex: String?, usageCount: Int) {
        self.id = id
        self.rawColor = rawColor
        self.normalizedHex = normalizedHex
        self.usageCount = usageCount
    }
}

/// A single drawable element entry in depth-first pre-order from the SVG DOM.
public struct SVGElementItem: Identifiable, Equatable, Sendable {
    public let id: Int
    public let tag: String
    public let elementID: String?
    public let fill: String?
    public let stroke: String?
    public let depth: Int
    public let summary: String

    public init(
        id: Int,
        tag: String,
        elementID: String?,
        fill: String?,
        stroke: String?,
        depth: Int,
        summary: String
    ) {
        self.id = id
        self.tag = tag
        self.elementID = elementID
        self.fill = fill
        self.stroke = stroke
        self.depth = depth
        self.summary = summary
    }
}

/// Complete structural and color inspection of a sanitized SVG document.
public struct SVGInspection: Equatable, Sendable {
    public let palette: [SVGPaletteColor]
    public let elements: [SVGElementItem]
    public let totalElements: Int
    public let drawableCount: Int
    public let hasDetectedBackground: Bool

    public init(
        palette: [SVGPaletteColor],
        elements: [SVGElementItem],
        totalElements: Int,
        drawableCount: Int,
        hasDetectedBackground: Bool
    ) {
        self.palette = palette
        self.elements = elements
        self.totalElements = totalElements
        self.drawableCount = drawableCount
        self.hasDetectedBackground = hasDetectedBackground
    }
}

/// Inspects SVG DOM structure, palette colors, and leading canvas-background layers.
public enum SVGInspectorModel: Sendable {
    struct DrawableElementEntry {
        let index: Int
        let element: XMLElement
        let depth: Int
        let ancestors: [XMLElement]
    }

    static let drawableTags: Set<String> = [
        "path", "rect", "circle", "ellipse", "line", "polyline", "polygon", "use", "text"
    ]
    static let excludedSubtreeTags: Set<String> = [
        "defs", "clipPath", "mask", "pattern", "linearGradient", "radialGradient", "symbol"
    ]

    /// Inspects a sanitized SVG document and returns its palette, drawable element list, and background status.
    public static func inspect(_ sanitizedSVG: String) -> SVGInspection {
        guard let document = try? XMLDocument(xmlString: sanitizedSVG, options: [.nodeLoadExternalEntitiesNever]),
              let root = document.rootElement(),
              tagName(of: root) == "svg" else {
            return SVGInspection(
                palette: [],
                elements: [],
                totalElements: 0,
                drawableCount: 0,
                hasDetectedBackground: false
            )
        }

        let totalElements = countElements(from: root)
        let drawables = collectDrawableElements(in: root)
        let viewBox = parseViewBox(of: root)
        let backgroundIndices = detectedBackgroundIndices(in: drawables, viewBox: viewBox)

        let items = drawables.map { entry in
            let el = entry.element
            let tag = tagName(of: el)
            let elementID = nonEmptyAttribute("id", on: el)
            let fill = resolvedAttribute("fill", on: el, ancestors: entry.ancestors)
            let stroke = resolvedAttribute("stroke", on: el, ancestors: entry.ancestors)
            return SVGElementItem(
                id: entry.index,
                tag: tag,
                elementID: elementID,
                fill: fill,
                stroke: stroke,
                depth: entry.depth,
                summary: makeSummary(for: el, tag: tag)
            )
        }

        let palette = extractPalette(from: root)
        return SVGInspection(
            palette: palette,
            elements: items,
            totalElements: totalElements,
            drawableCount: items.count,
            hasDetectedBackground: !backgroundIndices.isEmpty
        )
    }

    /// Normalizes CSS color literals (`#rgb`, `#rgba`, `#rrggbb`, `#rrggbbaa`, `rgb(...)`, `rgba(...)`,
    /// `hsl(...)`, `hsla(...)`, and standard CSS named colors) to uppercase `#RRGGBB` or `#RRGGBBAA`.
    public static func normalizeColor(_ value: String) -> String? {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !isIgnoredPaint(trimmed) else { return nil }

        if trimmed.hasPrefix("#") {
            return normalizeHex(String(trimmed.dropFirst()))
        }

        let lower = trimmed.lowercased()
        if let named = namedColors[lower] {
            return named
        }
        if lower.hasPrefix("rgba(") || lower.hasPrefix("rgb(") {
            return parseRGBFunction(lower)
        }
        if lower.hasPrefix("hsla(") || lower.hasPrefix("hsl(") {
            return parseHSLFunction(lower)
        }
        return nil
    }

    /// Determines whether an element is a full-canvas background rectangle (`>= 95%` of `viewBox` width and height)
    /// with a non-`"none"` / non-transparent fill.
    public static func isCanvasBackgroundElement(_ element: XMLElement, viewBox: CGRect) -> Bool {
        guard viewBox.width > 0, viewBox.height > 0 else { return false }
        let tag = tagName(of: element)
        guard tag == "rect" || tag == "path" else { return false }

        if let fill = resolvedAttributeFromParents("fill", on: element) {
            let lower = fill.lowercased()
            if lower == "none" || lower == "transparent" { return false }
            if let hex = normalizeColor(fill), hex.count == 9, hex.hasSuffix("00") {
                return false
            }
        }
        if let opacity = resolvedAttributeFromParents("opacity", on: element).flatMap(parseOpacityValue),
           opacity <= 0 {
            return false
        }
        if let fillOpacity = resolvedAttributeFromParents("fill-opacity", on: element).flatMap(parseOpacityValue),
           fillOpacity <= 0 {
            return false
        }

        let localTransform: CGAffineTransform
        if let transformAttr = nonEmptyAttribute("transform", on: element) {
            guard let parsed = parseAxisAlignedTransform(transformAttr) else { return false }
            localTransform = parsed
        } else {
            localTransform = .identity
        }

        let bounds: CGRect?
        if tag == "rect" {
            bounds = rectGeometry(of: element, viewBox: viewBox)
        } else {
            bounds = pathRectangleGeometry(of: element)
        }
        guard let rawBounds = bounds else { return false }
        let transformed = rawBounds.applying(localTransform)
        let covered = transformed.intersection(viewBox)
        guard !covered.isNull else { return false }
        return covered.width >= viewBox.width * 0.95 && covered.height >= viewBox.height * 0.95
    }

    // MARK: - Shared DOM Traversal & Helpers

    static func tagName(of element: XMLElement) -> String {
        element.localName ?? element.name ?? ""
    }

    static func isIgnoredPaint(_ value: String) -> Bool {
        let lower = value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if lower.isEmpty { return true }
        switch lower {
        case "none", "transparent", "currentcolor", "inherit", "initial", "unset":
            return true
        default:
            return lower.hasPrefix("url(") || lower.contains("url(")
        }
    }

    static func collectDrawableElements(in root: XMLElement) -> [DrawableElementEntry] {
        var entries: [DrawableElementEntry] = []

        func walk(_ element: XMLElement, depth: Int, ancestors: [XMLElement]) {
            let tag = tagName(of: element)
            if excludedSubtreeTags.contains(tag) { return }
            if nonEmptyAttribute("display", on: element)?.lowercased() == "none" { return }

            if drawableTags.contains(tag) {
                entries.append(DrawableElementEntry(
                    index: entries.count,
                    element: element,
                    depth: depth,
                    ancestors: ancestors
                ))
            }

            let nextAncestors = ancestors + [element]
            for child in element.children ?? [] {
                guard let childElement = child as? XMLElement else { continue }
                walk(childElement, depth: depth + 1, ancestors: nextAncestors)
            }
        }

        for child in root.children ?? [] {
            guard let childElement = child as? XMLElement else { continue }
            walk(childElement, depth: 0, ancestors: [])
        }
        return entries
    }

    static func parseViewBox(of root: XMLElement) -> CGRect {
        if let raw = nonEmptyAttribute("viewBox", on: root) {
            let parts = raw.split { $0 == "," || $0.isWhitespace }.compactMap { Double($0) }
            if parts.count == 4, parts.allSatisfy(\.isFinite), parts[2] > 0, parts[3] > 0 {
                return CGRect(x: parts[0], y: parts[1], width: parts[2], height: parts[3])
            }
        }
        if let width = nonEmptyAttribute("width", on: root).flatMap(parseLength),
           let height = nonEmptyAttribute("height", on: root).flatMap(parseLength),
           width > 0, height > 0 {
            return CGRect(x: 0, y: 0, width: width, height: height)
        }
        return CGRect(x: 0, y: 0, width: 2_048, height: 2_048)
    }

    static func detectedBackgroundIndices(
        in drawables: [DrawableElementEntry],
        viewBox: CGRect
    ) -> Set<Int> {
        var indices: Set<Int> = []
        for entry in drawables.prefix(2) {
            guard let effectiveViewBox = adjustedViewBox(viewBox, throughAncestors: entry.ancestors) else {
                break
            }
            guard isCanvasBackgroundElement(entry.element, viewBox: effectiveViewBox) else {
                break
            }
            indices.insert(entry.index)
        }
        return indices
    }

    static func parseLength(_ raw: String) -> Double? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.hasSuffix("%") else { return nil }
        let units: [(String, Double)] = [
            ("px", 1.0), ("in", 96.0), ("cm", 96.0 / 2.54), ("mm", 96.0 / 25.4),
            ("q", 96.0 / 101.6), ("pt", 96.0 / 72.0), ("pc", 16.0)
        ]
        let lower = trimmed.lowercased()
        for (suffix, scale) in units where lower.hasSuffix(suffix) {
            let numeric = String(trimmed.dropLast(suffix.count))
            guard let value = Double(numeric), value.isFinite else { return nil }
            return value * scale
        }
        guard let value = Double(trimmed), value.isFinite else { return nil }
        return value
    }

    // MARK: - Private DOM Helpers

    private static func countElements(from root: XMLElement) -> Int {
        var total = 1
        for child in root.children ?? [] {
            guard let el = child as? XMLElement else { continue }
            total += countElements(from: el)
        }
        return total
    }

    private static func nonEmptyAttribute(_ name: String, on element: XMLElement) -> String? {
        guard let value = element.attribute(forName: name)?.stringValue?
            .trimmingCharacters(in: .whitespacesAndNewlines),
              !value.isEmpty else {
            return nil
        }
        return value
    }

    private static func resolvedAttribute(
        _ name: String,
        on element: XMLElement,
        ancestors: [XMLElement]
    ) -> String? {
        if let direct = nonEmptyAttribute(name, on: element) {
            return direct
        }
        for ancestor in ancestors.reversed() {
            if let inherited = nonEmptyAttribute(name, on: ancestor) {
                return inherited
            }
        }
        return nil
    }

    private static func resolvedAttributeFromParents(_ name: String, on element: XMLElement) -> String? {
        var current: XMLElement? = element
        while let node = current {
            if let value = nonEmptyAttribute(name, on: node) {
                return value
            }
            current = node.parent as? XMLElement
        }
        return nil
    }

    private static func adjustedViewBox(_ viewBox: CGRect, throughAncestors ancestors: [XMLElement]) -> CGRect? {
        var transform = CGAffineTransform.identity
        for ancestor in ancestors {
            guard tagName(of: ancestor) == "g" else { return nil }
            if let raw = nonEmptyAttribute("transform", on: ancestor) {
                guard let parsed = parseAxisAlignedTransform(raw) else { return nil }
                transform = parsed.concatenating(transform)
            }
        }
        if transform.isIdentity { return viewBox }
        let det = transform.a * transform.d - transform.b * transform.c
        guard abs(det) > 1e-9 else { return nil }
        let inv = transform.inverted()
        return viewBox.applying(inv)
    }

    private static func parseOpacityValue(_ raw: String) -> Double? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasSuffix("%") {
            guard let pct = Double(trimmed.dropLast()), pct.isFinite else { return nil }
            return pct / 100.0
        }
        guard let val = Double(trimmed), val.isFinite else { return nil }
        return val
    }

    private static func extractPalette(from root: XMLElement) -> [SVGPaletteColor] {
        struct Bucket {
            var rawColor: String
            var normalizedHex: String?
            var count: Int
        }
        var buckets: [String: Bucket] = [:]

        func visit(_ element: XMLElement) {
            for attrName in ["fill", "stroke", "stop-color"] {
                guard let raw = nonEmptyAttribute(attrName, on: element), !isIgnoredPaint(raw) else {
                    continue
                }
                let normalized = normalizeColor(raw)
                let key = normalized ?? raw.lowercased()
                if var existing = buckets[key] {
                    existing.count += 1
                    buckets[key] = existing
                } else {
                    buckets[key] = Bucket(rawColor: raw, normalizedHex: normalized, count: 1)
                }
            }
            for child in element.children ?? [] {
                guard let childEl = child as? XMLElement else { continue }
                visit(childEl)
            }
        }

        visit(root)
        return buckets.map { key, bucket in
            SVGPaletteColor(
                id: key,
                rawColor: bucket.rawColor,
                normalizedHex: bucket.normalizedHex,
                usageCount: bucket.count
            )
        }.sorted { lhs, rhs in
            if lhs.usageCount != rhs.usageCount {
                return lhs.usageCount > rhs.usageCount
            }
            return lhs.id < rhs.id
        }
    }

    private static func makeSummary(for element: XMLElement, tag: String) -> String {
        switch tag {
        case "path":
            guard let d = nonEmptyAttribute("d", on: element) else { return "Empty path" }
            let parsed = SVGPathValidator.parseAndNormalize(d)
            if parsed.commands.isEmpty { return "Empty path" }
            let noun = parsed.commands.count == 1 ? "cmd" : "cmds"
            let preview = parsed.normalized.count > 32
                ? String(parsed.normalized.prefix(31)) + "…"
                : parsed.normalized
            return "\(parsed.commands.count) \(noun) · \(preview)"
        case "rect":
            let w = nonEmptyAttribute("width", on: element) ?? "0"
            let h = nonEmptyAttribute("height", on: element) ?? "0"
            if let x = nonEmptyAttribute("x", on: element), let y = nonEmptyAttribute("y", on: element) {
                return "\(w)×\(h) at (\(x), \(y))"
            }
            return "\(w)×\(h)"
        case "circle":
            let cx = nonEmptyAttribute("cx", on: element) ?? "0"
            let cy = nonEmptyAttribute("cy", on: element) ?? "0"
            let r = nonEmptyAttribute("r", on: element) ?? "0"
            return "(\(cx), \(cy)) r=\(r)"
        case "ellipse":
            let cx = nonEmptyAttribute("cx", on: element) ?? "0"
            let cy = nonEmptyAttribute("cy", on: element) ?? "0"
            let rx = nonEmptyAttribute("rx", on: element) ?? "0"
            let ry = nonEmptyAttribute("ry", on: element) ?? "0"
            return "(\(cx), \(cy)) \(rx)×\(ry)"
        case "line":
            let x1 = nonEmptyAttribute("x1", on: element) ?? "0"
            let y1 = nonEmptyAttribute("y1", on: element) ?? "0"
            let x2 = nonEmptyAttribute("x2", on: element) ?? "0"
            let y2 = nonEmptyAttribute("y2", on: element) ?? "0"
            return "(\(x1), \(y1)) → (\(x2), \(y2))"
        case "polyline", "polygon":
            let nums = nonEmptyAttribute("points", on: element).map(SVGPathValidator.parseNumericList) ?? []
            let pts = nums.count / 2
            return "\(pts) \(pts == 1 ? "pt" : "pts")"
        case "use":
            let target = nonEmptyAttribute("href", on: element)
                ?? nonEmptyAttribute("xlink:href", on: element)
                ?? ""
            return target.isEmpty ? "use" : "→ \(target)"
        case "text":
            let text = (element.stringValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if text.isEmpty { return "Empty text" }
            let snippet = text.count > 36 ? String(text.prefix(35)) + "…" : text
            return "“\(snippet)”"
        default:
            return tag
        }
    }

    // MARK: - Geometry Helpers for Background Detection

    private static func rectGeometry(of element: XMLElement, viewBox: CGRect) -> CGRect? {
        let x = parseCoord(nonEmptyAttribute("x", on: element), span: viewBox.width, origin: viewBox.minX) ?? 0
        let y = parseCoord(nonEmptyAttribute("y", on: element), span: viewBox.height, origin: viewBox.minY) ?? 0
        guard let w = parseDimension(nonEmptyAttribute("width", on: element), span: viewBox.width),
              let h = parseDimension(nonEmptyAttribute("height", on: element), span: viewBox.height),
              w > 0, h > 0 else {
            return nil
        }
        return CGRect(x: x, y: y, width: w, height: h)
    }

    private static func parseCoord(_ raw: String?, span: CGFloat, origin: CGFloat) -> CGFloat? {
        guard let raw else { return nil }
        if raw.hasSuffix("%"), let pct = Double(raw.dropLast()), pct.isFinite {
            return origin + CGFloat(pct / 100.0) * span
        }
        return parseLength(raw).map { CGFloat($0) }
    }

    private static func parseDimension(_ raw: String?, span: CGFloat) -> CGFloat? {
        guard let raw else { return nil }
        if raw.hasSuffix("%"), let pct = Double(raw.dropLast()), pct.isFinite {
            return CGFloat(pct / 100.0) * span
        }
        return parseLength(raw).map { CGFloat($0) }
    }

    private static func pathRectangleGeometry(of element: XMLElement) -> CGRect? {
        guard let d = nonEmptyAttribute("d", on: element) else { return nil }
        let parsed = SVGPathValidator.parseAndNormalize(d)
        guard !parsed.commands.isEmpty else { return nil }

        var current = CGPoint.zero
        var start = CGPoint.zero
        var vertices: [CGPoint] = []
        var started = false
        var closed = false

        for cmd in parsed.commands {
            switch cmd.letter {
            case "M":
                guard !started else { return nil } // Multiple subpaths -> not a single rectangle
                started = true
                current = CGPoint(x: cmd.values[0], y: cmd.values[1])
                start = current
                vertices.append(current)
            case "m":
                guard !started else { return nil }
                started = true
                current = CGPoint(x: current.x + cmd.values[0], y: current.y + cmd.values[1])
                start = current
                vertices.append(current)
            case "L":
                guard started, !closed else { return nil }
                current = CGPoint(x: cmd.values[0], y: cmd.values[1])
                vertices.append(current)
            case "l":
                guard started, !closed else { return nil }
                current = CGPoint(x: current.x + cmd.values[0], y: current.y + cmd.values[1])
                vertices.append(current)
            case "H":
                guard started, !closed else { return nil }
                current.x = CGFloat(cmd.values[0])
                vertices.append(current)
            case "h":
                guard started, !closed else { return nil }
                current.x += CGFloat(cmd.values[0])
                vertices.append(current)
            case "V":
                guard started, !closed else { return nil }
                current.y = CGFloat(cmd.values[0])
                vertices.append(current)
            case "v":
                guard started, !closed else { return nil }
                current.y += CGFloat(cmd.values[0])
                vertices.append(current)
            case "Z", "z":
                guard started else { return nil }
                closed = true
                current = start
            default:
                return nil
            }
        }

        let tolerance: CGFloat = 1e-3
        func closeEnough(_ a: CGPoint, _ b: CGPoint) -> Bool {
            abs(a.x - b.x) <= tolerance && abs(a.y - b.y) <= tolerance
        }

        if !closed {
            guard vertices.count >= 5, closeEnough(vertices[0], vertices[vertices.count - 1]) else {
                return nil
            }
        }

        var unique: [CGPoint] = []
        for pt in vertices {
            if let prev = unique.last, closeEnough(prev, pt) { continue }
            unique.append(pt)
        }
        if let first = unique.first, let last = unique.last, unique.count > 1, closeEnough(first, last) {
            unique.removeLast()
        }
        guard unique.count == 4 else { return nil }

        var minX = unique[0].x
        var maxX = unique[0].x
        var minY = unique[0].y
        var maxY = unique[0].y
        for pt in unique.dropFirst() {
            minX = min(minX, pt.x)
            maxX = max(maxX, pt.x)
            minY = min(minY, pt.y)
            maxY = max(maxY, pt.y)
        }
        guard maxX - minX > tolerance, maxY - minY > tolerance else { return nil }

        for i in 0..<4 {
            let a = unique[i]
            let b = unique[(i + 1) % 4]
            let onCornerA = (abs(a.x - minX) <= tolerance || abs(a.x - maxX) <= tolerance)
                && (abs(a.y - minY) <= tolerance || abs(a.y - maxY) <= tolerance)
            guard onCornerA else { return nil }

            let dx = abs(a.x - b.x)
            let dy = abs(a.y - b.y)
            let horizontal = dy <= tolerance && dx > tolerance
            let vertical = dx <= tolerance && dy > tolerance
            guard horizontal || vertical else { return nil }
        }

        return CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
    }

    private static func parseAxisAlignedTransform(_ raw: String) -> CGAffineTransform? {
        var result = CGAffineTransform.identity
        let matches = raw.matches(of: /([a-zA-Z]+)\s*\(([^)]*)\)/)
        guard !matches.isEmpty else { return nil }

        var cursor = raw.startIndex
        for match in matches {
            let gap = raw[cursor..<match.range.lowerBound]
            guard gap.allSatisfy({ $0.isWhitespace || $0 == "," }) else { return nil }
            cursor = match.range.upperBound

            let fn = String(match.1).lowercased()
            let args = SVGPathValidator.parseNumericList(String(match.2))
            let step: CGAffineTransform
            switch fn {
            case "translate":
                guard args.count == 1 || args.count == 2 else { return nil }
                step = CGAffineTransform(translationX: args[0], y: args.count == 2 ? args[1] : 0)
            case "scale":
                guard args.count == 1 || args.count == 2 else { return nil }
                step = CGAffineTransform(scaleX: args[0], y: args.count == 2 ? args[1] : args[0])
            case "matrix":
                guard args.count == 6, abs(args[1]) <= 1e-6, abs(args[2]) <= 1e-6 else { return nil }
                step = CGAffineTransform(a: args[0], b: args[1], c: args[2], d: args[3], tx: args[4], ty: args[5])
            case "rotate":
                guard let angle = args.first, abs(angle.truncatingRemainder(dividingBy: 360)) <= 1e-6 else {
                    return nil
                }
                step = .identity
            default:
                return nil
            }
            result = step.concatenating(result)
        }
        let trailing = raw[cursor..<raw.endIndex]
        guard trailing.allSatisfy({ $0.isWhitespace || $0 == "," }) else { return nil }
        return result
    }

    // MARK: - Color Parsing Helpers

    private static func normalizeHex(_ hex: String) -> String? {
        guard hex.allSatisfy(\.isHexDigit) else { return nil }
        let chars = Array(hex.uppercased())
        switch chars.count {
        case 3:
            return "#" + chars.map { "\($0)\($0)" }.joined()
        case 4:
            return "#" + chars.map { "\($0)\($0)" }.joined()
        case 6, 8:
            return "#" + String(chars)
        default:
            return nil
        }
    }

    private static func parseRGBFunction(_ lower: String) -> String? {
        guard let open = lower.firstIndex(of: "("),
              let close = lower.lastIndex(of: ")"),
              close == lower.index(before: lower.endIndex) else {
            return nil
        }
        let inner = String(lower[lower.index(after: open)..<close]).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !inner.isEmpty else { return nil }

        let rgbParts: [String]
        let alphaPart: String?
        if inner.contains(",") {
            let parts = inner.split(separator: ",", omittingEmptySubsequences: false).map {
                $0.trimmingCharacters(in: .whitespacesAndNewlines)
            }
            guard parts.count == 3 || parts.count == 4 else { return nil }
            rgbParts = Array(parts.prefix(3))
            alphaPart = parts.count == 4 ? parts[3] : nil
        } else if let slash = inner.firstIndex(of: "/") {
            let left = inner[..<slash].split(whereSeparator: \.isWhitespace).map(String.init)
            let right = inner[inner.index(after: slash)...].trimmingCharacters(in: .whitespacesAndNewlines)
            guard left.count == 3, !right.isEmpty else { return nil }
            rgbParts = left
            alphaPart = right
        } else {
            let parts = inner.split(whereSeparator: \.isWhitespace).map(String.init)
            guard parts.count == 3 else { return nil }
            rgbParts = parts
            alphaPart = nil
        }

        guard let r = parseRGBChannel(rgbParts[0]),
              let g = parseRGBChannel(rgbParts[1]),
              let b = parseRGBChannel(rgbParts[2]) else {
            return nil
        }

        if let alphaPart {
            guard let a = parseAlphaChannel(alphaPart) else { return nil }
            if a < 255 {
                return String(format: "#%02X%02X%02X%02X", r, g, b, a)
            }
        }
        return String(format: "#%02X%02X%02X", r, g, b)
    }

    private static func parseRGBChannel(_ token: String) -> Int? {
        if token.hasSuffix("%") {
            guard let pct = Double(token.dropLast()), pct.isFinite else { return nil }
            let clamped = min(100.0, max(0.0, pct))
            return Int((clamped / 100.0 * 255.0).rounded())
        }
        guard let value = Double(token), value.isFinite else { return nil }
        return Int(min(255.0, max(0.0, value)).rounded())
    }

    private static func parseAlphaChannel(_ token: String) -> Int? {
        if token.hasSuffix("%") {
            guard let pct = Double(token.dropLast()), pct.isFinite else { return nil }
            let clamped = min(100.0, max(0.0, pct)) / 100.0
            return Int((clamped * 255.0).rounded())
        }
        guard let value = Double(token), value.isFinite else { return nil }
        let clamped = min(1.0, max(0.0, value))
        return Int((clamped * 255.0).rounded())
    }

    private static func parseHSLFunction(_ lower: String) -> String? {
        guard let open = lower.firstIndex(of: "("),
              let close = lower.lastIndex(of: ")"),
              close == lower.index(before: lower.endIndex) else {
            return nil
        }
        let inner = String(lower[lower.index(after: open)..<close]).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !inner.isEmpty else { return nil }

        let hslParts: [String]
        let alphaPart: String?
        if inner.contains(",") {
            let parts = inner.split(separator: ",", omittingEmptySubsequences: false).map {
                $0.trimmingCharacters(in: .whitespacesAndNewlines)
            }
            guard parts.count == 3 || parts.count == 4 else { return nil }
            hslParts = Array(parts.prefix(3))
            alphaPart = parts.count == 4 ? parts[3] : nil
        } else if let slash = inner.firstIndex(of: "/") {
            let left = inner[..<slash].split(whereSeparator: \.isWhitespace).map(String.init)
            let right = inner[inner.index(after: slash)...].trimmingCharacters(in: .whitespacesAndNewlines)
            guard left.count == 3, !right.isEmpty else { return nil }
            hslParts = left
            alphaPart = right
        } else {
            let parts = inner.split(whereSeparator: \.isWhitespace).map(String.init)
            guard parts.count == 3 else { return nil }
            hslParts = parts
            alphaPart = nil
        }

        guard let hueDeg = parseHueDegrees(hslParts[0]),
              let sat = parsePercent01(hslParts[1]),
              let light = parsePercent01(hslParts[2]) else {
            return nil
        }

        let h = ((hueDeg.truncatingRemainder(dividingBy: 360.0)) + 360.0).truncatingRemainder(dividingBy: 360.0) / 360.0
        let (rf, gf, bf) = hslToRGB(h: h, s: sat, l: light)
        let r = Int((rf * 255.0).rounded())
        let g = Int((gf * 255.0).rounded())
        let b = Int((bf * 255.0).rounded())

        if let alphaPart {
            guard let a = parseAlphaChannel(alphaPart) else { return nil }
            if a < 255 {
                return String(format: "#%02X%02X%02X%02X", r, g, b, a)
            }
        }
        return String(format: "#%02X%02X%02X", r, g, b)
    }

    private static func parseHueDegrees(_ token: String) -> Double? {
        if token.hasSuffix("deg") {
            guard let v = Double(token.dropLast(3)), v.isFinite else { return nil }
            return v
        }
        if token.hasSuffix("grad") {
            guard let v = Double(token.dropLast(4)), v.isFinite else { return nil }
            return v * 0.9
        }
        if token.hasSuffix("rad") {
            guard let v = Double(token.dropLast(3)), v.isFinite else { return nil }
            return v * 180.0 / .pi
        }
        if token.hasSuffix("turn") {
            guard let v = Double(token.dropLast(4)), v.isFinite else { return nil }
            return v * 360.0
        }
        guard let v = Double(token), v.isFinite else { return nil }
        return v
    }

    private static func parsePercent01(_ token: String) -> Double? {
        let raw = token.hasSuffix("%") ? String(token.dropLast()) : token
        guard let v = Double(raw), v.isFinite else { return nil }
        return min(1.0, max(0.0, v / 100.0))
    }

    private static func hslToRGB(h: Double, s: Double, l: Double) -> (Double, Double, Double) {
        if s == 0 { return (l, l, l) }
        let q = l < 0.5 ? l * (1.0 + s) : l + s - l * s
        let p = 2.0 * l - q
        func hueToChannel(_ tInput: Double) -> Double {
            var t = tInput
            if t < 0 { t += 1 }
            if t > 1 { t -= 1 }
            if t < 1.0 / 6.0 { return p + (q - p) * 6.0 * t }
            if t < 0.5 { return q }
            if t < 2.0 / 3.0 { return p + (q - p) * (2.0 / 3.0 - t) * 6.0 }
            return p
        }
        return (hueToChannel(h + 1.0 / 3.0), hueToChannel(h), hueToChannel(h - 1.0 / 3.0))
    }

    // Standard W3C CSS Color 4 named colors (148 keywords).
    private static let namedColors: [String: String] = [
        "aliceblue": "#F0F8FF",
        "antiquewhite": "#FAEBD7",
        "aqua": "#00FFFF",
        "aquamarine": "#7FFFD4",
        "azure": "#F0FFFF",
        "beige": "#F5F5DC",
        "bisque": "#FFE4C4",
        "black": "#000000",
        "blanchedalmond": "#FFEBCD",
        "blue": "#0000FF",
        "blueviolet": "#8A2BE2",
        "brown": "#A52A2A",
        "burlywood": "#DEB887",
        "cadetblue": "#5F9EA0",
        "chartreuse": "#7FFF00",
        "chocolate": "#D2691E",
        "coral": "#FF7F50",
        "cornflowerblue": "#6495ED",
        "cornsilk": "#FFF8DC",
        "crimson": "#DC143C",
        "cyan": "#00FFFF",
        "darkblue": "#00008B",
        "darkcyan": "#008B8B",
        "darkgoldenrod": "#B8860B",
        "darkgray": "#A9A9A9",
        "darkgreen": "#006400",
        "darkgrey": "#A9A9A9",
        "darkkhaki": "#BDB76B",
        "darkmagenta": "#8B008B",
        "darkolivegreen": "#556B2F",
        "darkorange": "#FF8C00",
        "darkorchid": "#9932CC",
        "darkred": "#8B0000",
        "darksalmon": "#E9967A",
        "darkseagreen": "#8FBC8F",
        "darkslateblue": "#483D8B",
        "darkslategray": "#2F4F4F",
        "darkslategrey": "#2F4F4F",
        "darkturquoise": "#00CED1",
        "darkviolet": "#9400D3",
        "deeppink": "#FF1493",
        "deepskyblue": "#00BFFF",
        "dimgray": "#696969",
        "dimgrey": "#696969",
        "dodgerblue": "#1E90FF",
        "firebrick": "#B22222",
        "floralwhite": "#FFFAF0",
        "forestgreen": "#228B22",
        "fuchsia": "#FF00FF",
        "gainsboro": "#DCDCDC",
        "ghostwhite": "#F8F8FF",
        "gold": "#FFD700",
        "goldenrod": "#DAA520",
        "gray": "#808080",
        "green": "#008000",
        "greenyellow": "#ADFF2F",
        "grey": "#808080",
        "honeydew": "#F0FFF0",
        "hotpink": "#FF69B4",
        "indianred": "#CD5C5C",
        "indigo": "#4B0082",
        "ivory": "#FFFFF0",
        "khaki": "#F0E68C",
        "lavender": "#E6E6FA",
        "lavenderblush": "#FFF0F5",
        "lawngreen": "#7CFC00",
        "lemonchiffon": "#FFFACD",
        "lightblue": "#ADD8E6",
        "lightcoral": "#F08080",
        "lightcyan": "#E0FFFF",
        "lightgoldenrodyellow": "#FAFAD2",
        "lightgray": "#D3D3D3",
        "lightgreen": "#90EE90",
        "lightgrey": "#D3D3D3",
        "lightpink": "#FFB6C1",
        "lightsalmon": "#FFA07A",
        "lightseagreen": "#20B2AA",
        "lightskyblue": "#87CEFA",
        "lightslategray": "#778899",
        "lightslategrey": "#778899",
        "lightsteelblue": "#B0C4DE",
        "lightyellow": "#FFFFE0",
        "lime": "#00FF00",
        "limegreen": "#32CD32",
        "linen": "#FAF0E6",
        "magenta": "#FF00FF",
        "maroon": "#800000",
        "mediumaquamarine": "#66CDAA",
        "mediumblue": "#0000CD",
        "mediumorchid": "#BA55D3",
        "mediumpurple": "#9370DB",
        "mediumseagreen": "#3CB371",
        "mediumslateblue": "#7B68EE",
        "mediumspringgreen": "#00FA9A",
        "mediumturquoise": "#48D1CC",
        "mediumvioletred": "#C71585",
        "midnightblue": "#191970",
        "mintcream": "#F5FFFA",
        "mistyrose": "#FFE4E1",
        "moccasin": "#FFE4B5",
        "navajowhite": "#FFDEAD",
        "navy": "#000080",
        "oldlace": "#FDF5E6",
        "olive": "#808000",
        "olivedrab": "#6B8E23",
        "orange": "#FFA500",
        "orangered": "#FF4500",
        "orchid": "#DA70D6",
        "palegoldenrod": "#EEE8AA",
        "palegreen": "#98FB98",
        "paleturquoise": "#AFEEEE",
        "palevioletred": "#DB7093",
        "papayawhip": "#FFEFD5",
        "peachpuff": "#FFDAB9",
        "peru": "#CD853F",
        "pink": "#FFC0CB",
        "plum": "#DDA0DD",
        "powderblue": "#B0E0E6",
        "purple": "#800080",
        "rebeccapurple": "#663399",
        "red": "#FF0000",
        "rosybrown": "#BC8F8F",
        "royalblue": "#4169E1",
        "saddlebrown": "#8B4513",
        "salmon": "#FA8072",
        "sandybrown": "#F4A460",
        "seagreen": "#2E8B57",
        "seashell": "#FFF5EE",
        "sienna": "#A0522D",
        "silver": "#C0C0C0",
        "skyblue": "#87CEEB",
        "slateblue": "#6A5ACD",
        "slategray": "#708090",
        "slategrey": "#708090",
        "snow": "#FFFAFA",
        "springgreen": "#00FF7F",
        "steelblue": "#4682B4",
        "tan": "#D2B48C",
        "teal": "#008080",
        "thistle": "#D8BFD8",
        "tomato": "#FF6347",
        "turquoise": "#40E0D0",
        "violet": "#EE82EE",
        "wheat": "#F5DEB3",
        "white": "#FFFFFF",
        "whitesmoke": "#F5F5F5",
        "yellow": "#FFFF00",
        "yellowgreen": "#9ACD32"
    ]
}
