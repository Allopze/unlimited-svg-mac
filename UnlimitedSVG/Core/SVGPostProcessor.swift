import CoreGraphics
import Foundation

/// Configuration flags for deterministic post-processing of sanitized SVGs.
public struct SVGPostProcessOptions: Equatable, Codable, Sendable {
    public var cropToContentBounds: Bool = false
    public var stripBackground: Bool = false
    public var minify: Bool = false
    public var validateAndRepairPaths: Bool = true
    public var decimalPrecision: Int? = nil
    public var pruneUnusedDefs: Bool = false
    public var collapseEmptyGroups: Bool = false
    public var colorOverrides: [String: String] = [:]
    public var monochromeCurrentColor: Bool = false
    public var hiddenElementIndices: Set<Int> = []

    public init(
        cropToContentBounds: Bool = false,
        stripBackground: Bool = false,
        minify: Bool = false,
        validateAndRepairPaths: Bool = true,
        decimalPrecision: Int? = nil,
        pruneUnusedDefs: Bool = false,
        collapseEmptyGroups: Bool = false,
        colorOverrides: [String: String] = [:],
        monochromeCurrentColor: Bool = false,
        hiddenElementIndices: Set<Int> = []
    ) {
        self.cropToContentBounds = cropToContentBounds
        self.stripBackground = stripBackground
        self.minify = minify
        self.validateAndRepairPaths = validateAndRepairPaths
        self.decimalPrecision = decimalPrecision
        self.pruneUnusedDefs = pruneUnusedDefs
        self.collapseEmptyGroups = collapseEmptyGroups
        self.colorOverrides = colorOverrides
        self.monochromeCurrentColor = monochromeCurrentColor
        self.hiddenElementIndices = hiddenElementIndices
    }
}

/// Output and telemetry from `SVGPostProcessor.process(_:imagePixelSize:options:)`.
public struct SVGPostProcessResult: Equatable, Sendable {
    public let svg: String
    public let originalBytes: Int
    public let outputBytes: Int
    public let repairedPaths: Int
    public let strippedBackgroundCount: Int
    public let removedDefsCount: Int

    public init(
        svg: String,
        originalBytes: Int,
        outputBytes: Int,
        repairedPaths: Int,
        strippedBackgroundCount: Int,
        removedDefsCount: Int
    ) {
        self.svg = svg
        self.originalBytes = originalBytes
        self.outputBytes = outputBytes
        self.repairedPaths = repairedPaths
        self.strippedBackgroundCount = strippedBackgroundCount
        self.removedDefsCount = removedDefsCount
    }
}

/// Performs deterministic SVG optimization, cropping, background removal, path repair,
/// color overrides, and `<defs>` pruning over an `XMLDocument` DOM.
public enum SVGPostProcessor: Sendable {
    private static let textualTags: Set<String> = ["text", "tspan", "title", "desc"]
    private static let numericAttributeNames: Set<String> = [
        "x", "y", "width", "height", "cx", "cy", "r", "rx", "ry",
        "x1", "y1", "x2", "y2", "fx", "fy", "fr", "offset", "stroke-width", "points"
    ]
    private static let redundantOpacityAttributes: Set<String> = [
        "opacity", "fill-opacity", "stroke-opacity"
    ]
    private static let lengthUnits = ["px", "in", "cm", "mm", "q", "pt", "pc", "%"]

    /// Post-processes a sanitized SVG string according to the supplied options.
    public static func process(
        _ sanitizedSVG: String,
        imagePixelSize: CGSize? = nil,
        options: SVGPostProcessOptions = SVGPostProcessOptions()
    ) -> SVGPostProcessResult {
        let originalBytes = sanitizedSVG.utf8.count
        guard let document = try? XMLDocument(xmlString: sanitizedSVG, options: [.nodeLoadExternalEntitiesNever]),
              let root = document.rootElement(),
              SVGInspectorModel.tagName(of: root) == "svg" else {
            return SVGPostProcessResult(
                svg: sanitizedSVG,
                originalBytes: originalBytes,
                outputBytes: originalBytes,
                repairedPaths: 0,
                strippedBackgroundCount: 0,
                removedDefsCount: 0
            )
        }

        // Step 1 & Step 2: Stable pre-order drawable collection, hiding, and background stripping.
        let drawables = SVGInspectorModel.collectDrawableElements(in: root)
        let originalViewBox = SVGInspectorModel.parseViewBox(of: root)
        let backgroundIndices: Set<Int> = options.stripBackground
            ? SVGInspectorModel.detectedBackgroundIndices(in: drawables, viewBox: originalViewBox)
            : []

        var strippedBackgroundCount = 0
        var nodesToDetach: [XMLElement] = []
        for entry in drawables {
            let isHidden = options.hiddenElementIndices.contains(entry.index)
            let isBackground = backgroundIndices.contains(entry.index)
            if isHidden || isBackground {
                nodesToDetach.append(entry.element)
                if isBackground && !isHidden {
                    strippedBackgroundCount += 1
                }
            }
        }
        for node in nodesToDetach {
            node.detach()
        }

        // Step 3: Crop square viewBox to input image content bounds when aspect ratios diverge.
        if options.cropToContentBounds, let imagePixelSize {
            applyContentCrop(to: root, originalViewBox: originalViewBox, imagePixelSize: imagePixelSize, options: options)
        }

        // Step 4: Apply color overrides or monochrome currentColor conversion across all elements.
        if options.monochromeCurrentColor || !options.colorOverrides.isEmpty {
            applyColorTransformations(in: root, options: options)
        }

        // Step 5: Repair/normalize <path d="..."> and round numeric coordinates when requested.
        var repairedPaths = 0
        if options.validateAndRepairPaths || options.decimalPrecision != nil || options.minify {
            repairedPaths = normalizePathsAndNumerics(in: root, options: options)
        }

        // Step 6: Prune unreferenced <defs> children (preserving transitive refs) and strip default opacity="1".
        var removedDefsCount = 0
        if options.pruneUnusedDefs {
            removedDefsCount = pruneUnusedDefinitions(in: root)
            stripRedundantDefaultAttributes(in: root)
        }

        // Step 7: Recursively collapse empty <g> and <defs> containers.
        if options.collapseEmptyGroups {
            collapseEmptyContainers(in: root)
        }

        // Step 8: Serialize cleanly without an XML declaration preamble.
        var serialized = ""
        serialize(root, depth: 0, pretty: !options.minify, into: &serialized)
        return SVGPostProcessResult(
            svg: serialized,
            originalBytes: originalBytes,
            outputBytes: serialized.utf8.count,
            repairedPaths: repairedPaths,
            strippedBackgroundCount: strippedBackgroundCount,
            removedDefsCount: removedDefsCount
        )
    }

    // MARK: - Step 3: Cropping

    private static func applyContentCrop(
        to root: XMLElement,
        originalViewBox: CGRect,
        imagePixelSize: CGSize,
        options: SVGPostProcessOptions
    ) {
        guard imagePixelSize.width.isFinite, imagePixelSize.height.isFinite,
              originalViewBox.width > 0, originalViewBox.height > 0 else { return }
        let pixelWidth = Int(imagePixelSize.width.rounded())
        let pixelHeight = Int(imagePixelSize.height.rounded())
        guard pixelWidth > 0, pixelHeight > 0 else { return }

        let svgAspect = Double(originalViewBox.width / originalViewBox.height)
        let inputAspect = Double(pixelWidth) / Double(pixelHeight)
        guard abs(svgAspect - 1.0) <= 0.025,
              abs(svgAspect / inputAspect - 1.0) > 0.025,
              let bounds = InferenceEngine.normalizedInputBounds(pixelWidth: pixelWidth, pixelHeight: pixelHeight) else {
            return
        }

        let cropped = CGRect(
            x: originalViewBox.minX + bounds.minX * originalViewBox.width,
            y: originalViewBox.minY + bounds.minY * originalViewBox.height,
            width: bounds.width * originalViewBox.width,
            height: bounds.height * originalViewBox.height
        )
        let formattedBox = [cropped.minX, cropped.minY, cropped.width, cropped.height].map {
            SVGPathValidator.formatNumber(Double($0), decimalPlaces: options.decimalPrecision, minify: false)
        }.joined(separator: " ")
        setAttribute("viewBox", value: formattedBox, on: root)

        scaleDimensionAttribute("width", factor: Double(bounds.width), on: root, options: options)
        scaleDimensionAttribute("height", factor: Double(bounds.height), on: root, options: options)
    }

    private static func scaleDimensionAttribute(
        _ name: String,
        factor: Double,
        on element: XMLElement,
        options: SVGPostProcessOptions
    ) {
        guard let raw = element.attribute(forName: name)?.stringValue?
            .trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty,
              !raw.hasSuffix("%"),
              let (number, suffix) = splitNumericAndUnit(raw) else {
            return
        }
        let scaled = number * factor
        let formatted = SVGPathValidator.formatNumber(scaled, decimalPlaces: options.decimalPrecision, minify: false)
        setAttribute(name, value: formatted + suffix, on: element)
    }

    // MARK: - Step 4: Color Overrides

    private static func applyColorTransformations(in root: XMLElement, options: SVGPostProcessOptions) {
        var rawOverrides: [String: String] = [:]
        var hexOverrides: [String: String] = [:]
        for (key, replacement) in options.colorOverrides {
            let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            rawOverrides[trimmed.lowercased()] = replacement
            if let normalizedKey = SVGInspectorModel.normalizeColor(trimmed) {
                hexOverrides[normalizedKey] = replacement
            }
        }

        func visit(_ element: XMLElement) {
            for attrName in ["fill", "stroke", "stop-color"] {
                guard let raw = element.attribute(forName: attrName)?.stringValue else { continue }
                let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !SVGInspectorModel.isIgnoredPaint(trimmed) else { continue }

                if options.monochromeCurrentColor {
                    setAttribute(attrName, value: "currentColor", on: element)
                } else {
                    let rawLower = trimmed.lowercased()
                    let normalized = SVGInspectorModel.normalizeColor(trimmed)
                    if let replacement = rawOverrides[rawLower]
                        ?? normalized.flatMap({ rawOverrides[$0.lowercased()] ?? hexOverrides[$0] }) {
                        setAttribute(attrName, value: replacement, on: element)
                    }
                }
            }
            for child in element.children ?? [] {
                guard let childEl = child as? XMLElement else { continue }
                visit(childEl)
            }
        }

        visit(root)
    }

    // MARK: - Step 5: Path Repair & Numeric Precision

    private static func normalizePathsAndNumerics(
        in root: XMLElement,
        options: SVGPostProcessOptions
    ) -> Int {
        var repairedTotal = 0

        func visit(_ element: XMLElement) {
            let tag = SVGInspectorModel.tagName(of: element)
            if tag == "path", let d = element.attribute(forName: "d")?.stringValue {
                let result = SVGPathValidator.parseAndNormalize(
                    d,
                    decimalPlaces: options.decimalPrecision,
                    minify: options.minify
                )
                setAttribute("d", value: result.normalized, on: element)
                repairedTotal += result.repairedIssues
            }

            if let dp = options.decimalPrecision {
                roundNumericAttributes(on: element, decimalPlaces: dp, minify: options.minify)
            }

            for child in element.children ?? [] {
                guard let childEl = child as? XMLElement else { continue }
                visit(childEl)
            }
        }

        visit(root)
        return repairedTotal
    }

    private static func roundNumericAttributes(on element: XMLElement, decimalPlaces: Int, minify: Bool) {
        for attr in element.attributes ?? [] {
            guard let name = attr.name, numericAttributeNames.contains(name),
                  let raw = attr.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !raw.isEmpty else {
                continue
            }
            if name == "points" {
                let numbers = SVGPathValidator.parseNumericList(raw)
                guard !numbers.isEmpty else { continue }
                let formatted = formatNumericList(numbers, decimalPlaces: decimalPlaces, minify: minify)
                setAttribute(name, value: formatted, on: element)
            } else if let (number, suffix) = splitNumericAndUnit(raw) {
                let formatted = SVGPathValidator.formatNumber(number, decimalPlaces: decimalPlaces, minify: false)
                setAttribute(name, value: formatted + suffix, on: element)
            }
        }
    }

    private static func formatNumericList(_ numbers: [Double], decimalPlaces: Int, minify: Bool) -> String {
        if !minify {
            return numbers.map {
                SVGPathValidator.formatNumber($0, decimalPlaces: decimalPlaces, minify: false)
            }.joined(separator: " ")
        }
        var output = ""
        var prevToken: String?
        for value in numbers {
            let token = SVGPathValidator.formatNumber(value, decimalPlaces: decimalPlaces, minify: true)
            if let prev = prevToken {
                let startsWithMinus = token.hasPrefix("-")
                let startsWithUnambiguousDot = token.hasPrefix(".") && prev.contains(".")
                if !startsWithMinus && !startsWithUnambiguousDot {
                    output.append(" ")
                }
            }
            output.append(token)
            prevToken = token
        }
        return output
    }

    private static func splitNumericAndUnit(_ raw: String) -> (Double, String)? {
        let lower = raw.lowercased()
        for suffix in lengthUnits where lower.hasSuffix(suffix) {
            let numericPart = String(raw.dropLast(suffix.count))
            guard let number = Double(numericPart), number.isFinite else { return nil }
            let originalSuffix = String(raw.suffix(suffix.count))
            return (number, originalSuffix)
        }
        guard let number = Double(raw), number.isFinite else { return nil }
        return (number, "")
    }

    // MARK: - Step 6: Unused <defs> Pruning & Default Attributes

    private static func pruneUnusedDefinitions(in root: XMLElement) -> Int {
        var defsElements: [XMLElement] = []
        var defChildByID: [String: XMLElement] = [:]
        var seedReferences: [String] = []

        func indexTree(_ element: XMLElement, insideDefs: Bool) {
            let isDefs = SVGInspectorModel.tagName(of: element) == "defs"
            if isDefs {
                defsElements.append(element)
                for child in element.children ?? [] {
                    guard let defChild = child as? XMLElement else { continue }
                    for id in collectSubtreeIDs(in: defChild) {
                        defChildByID[id] = defChild
                    }
                }
                return
            }

            if !insideDefs {
                seedReferences.append(contentsOf: directReferences(on: element))
                for child in element.children ?? [] {
                    guard let childEl = child as? XMLElement else { continue }
                    indexTree(childEl, insideDefs: false)
                }
            }
        }

        indexTree(root, insideDefs: false)
        guard !defsElements.isEmpty else { return 0 }

        var reachableIDs: Set<String> = []
        var queue = seedReferences
        while !queue.isEmpty {
            let currentID = queue.removeFirst()
            guard reachableIDs.insert(currentID).inserted else { continue }
            if let defChild = defChildByID[currentID] {
                for nestedRef in subtreeReferences(in: defChild) where !reachableIDs.contains(nestedRef) {
                    queue.append(nestedRef)
                }
            }
        }

        var removedCount = 0
        for defs in defsElements {
            let children = (defs.children ?? []).compactMap { $0 as? XMLElement }
            for child in children {
                let ids = collectSubtreeIDs(in: child)
                let isUsed = ids.contains { reachableIDs.contains($0) }
                if !isUsed {
                    child.detach()
                    removedCount += 1
                }
            }
        }
        return removedCount
    }

    private static func collectSubtreeIDs(in element: XMLElement) -> [String] {
        var ids: [String] = []
        if let id = element.attribute(forName: "id")?.stringValue?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           !id.isEmpty {
            ids.append(id)
        }
        for child in element.children ?? [] {
            guard let childEl = child as? XMLElement else { continue }
            ids.append(contentsOf: collectSubtreeIDs(in: childEl))
        }
        return ids
    }

    private static func directReferences(on element: XMLElement) -> [String] {
        var refs: [String] = []
        for attr in element.attributes ?? [] {
            guard let name = attr.name, let value = attr.stringValue else { continue }
            let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
            if (name == "href" || name == "xlink:href"), trimmed.hasPrefix("#"), trimmed.count > 1 {
                refs.append(String(trimmed.dropFirst()))
            } else {
                for match in trimmed.matches(of: /url\(\s*#([^\s)'"]+)\s*\)/) {
                    refs.append(String(match.1))
                }
            }
        }
        return refs
    }

    private static func subtreeReferences(in element: XMLElement) -> [String] {
        var refs = directReferences(on: element)
        for child in element.children ?? [] {
            guard let childEl = child as? XMLElement else { continue }
            refs.append(contentsOf: subtreeReferences(in: childEl))
        }
        return refs
    }

    private static func stripRedundantDefaultAttributes(in root: XMLElement) {
        func visit(_ element: XMLElement) {
            for attrName in redundantOpacityAttributes {
                guard let raw = element.attribute(forName: attrName)?.stringValue?
                    .trimmingCharacters(in: .whitespacesAndNewlines) else {
                    continue
                }
                let isUnit = if raw.hasSuffix("%") {
                    Double(raw.dropLast()) == 100.0
                } else {
                    Double(raw) == 1.0
                }
                if isUnit {
                    element.removeAttribute(forName: attrName)
                }
            }
            for child in element.children ?? [] {
                guard let childEl = child as? XMLElement else { continue }
                visit(childEl)
            }
        }
        visit(root)
    }

    // MARK: - Step 7: Empty Container Collapse

    private static func collapseEmptyContainers(in root: XMLElement) {
        func pruneChildren(of parent: XMLElement) {
            let children = (parent.children ?? []).compactMap { $0 as? XMLElement }
            for child in children {
                pruneChildren(of: child)
                let tag = SVGInspectorModel.tagName(of: child)
                if (tag == "g" || tag == "defs") && isContainerEmpty(child) {
                    child.detach()
                }
            }
        }
        pruneChildren(of: root)
    }

    private static func isContainerEmpty(_ element: XMLElement) -> Bool {
        for node in element.children ?? [] {
            if node is XMLElement { return false }
            if node.kind == .text,
               let text = node.stringValue,
               !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return false
            }
        }
        return true
    }

    // MARK: - XML Helpers & Serializer

    private static func setAttribute(_ name: String, value: String, on element: XMLElement) {
        element.removeAttribute(forName: name)
        if let attr = XMLNode.attribute(withName: name, stringValue: value) as? XMLNode {
            element.addAttribute(attr)
        }
    }

    private static func serialize(
        _ element: XMLElement,
        depth: Int,
        pretty: Bool,
        into output: inout String
    ) {
        let tag = element.name ?? SVGInspectorModel.tagName(of: element)
        let isInlineText = textualTags.contains(SVGInspectorModel.tagName(of: element))
        let childrenPretty = pretty && !isInlineText

        if pretty {
            if !output.isEmpty { output.append("\n") }
            output.append(String(repeating: "  ", count: depth))
        }
        output.append("<")
        output.append(tag)

        var attrs: [String: String] = [:]
        for ns in element.namespaces ?? [] {
            let prefix = ns.name ?? ""
            let key = prefix.isEmpty ? "xmlns" : "xmlns:\(prefix)"
            attrs[key] = ns.stringValue ?? ""
        }
        for attr in element.attributes ?? [] {
            guard let name = attr.name, attrs[name] == nil else { continue }
            attrs[name] = attr.stringValue ?? ""
        }
        for (key, value) in attrs.sorted(by: { $0.key < $1.key }) {
            output.append(" ")
            output.append(key)
            output.append("=\"")
            output.append(escapeXML(value))
            output.append("\"")
        }

        let childNodes = (element.children ?? []).filter { node in
            if node is XMLElement { return true }
            return isInlineText && node.kind == .text
        }
        if childNodes.isEmpty {
            output.append("/>")
            return
        }

        output.append(">")
        var wroteElementChild = false
        for child in childNodes {
            if let childEl = child as? XMLElement {
                wroteElementChild = true
                serialize(childEl, depth: depth + 1, pretty: childrenPretty, into: &output)
            } else if isInlineText, child.kind == .text, let text = child.stringValue {
                output.append(escapeXML(text))
            }
        }
        if childrenPretty && wroteElementChild {
            output.append("\n")
            output.append(String(repeating: "  ", count: depth))
        }
        output.append("</")
        output.append(tag)
        output.append(">")
    }

    private static func escapeXML(_ text: String) -> String {
        text.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
    }
}
