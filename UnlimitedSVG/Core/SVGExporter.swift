import AppKit
import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

public enum CodeExportFormat: String, CaseIterable, Identifiable, Sendable {
    case svg, reactJSX, reactTSX, dataURI, cssBackground, swiftUIShape

    public var id: Self { self }
}

public enum FileExportFormat: String, CaseIterable, Identifiable, Sendable {
    case svg, pdf, png1x, png2x, png3x

    public var id: Self { self }
}

public enum SVGExportError: Error, Equatable, Sendable {
    case invalidSVG
    case rasterizationFailed
    case pdfCreationFailed
}

public enum SVGExporter {
    private static let maxRasterEdge: CGFloat = 8192
    private static let defaultRasterSize = CGSize(width: 1024, height: 1024)
    private static let defaultViewBox = CGRect(x: 0, y: 0, width: 2048, height: 2048)

    public static func formatCode(
        _ svg: String,
        as format: CodeExportFormat,
        componentName: String = "VectorIcon"
    ) -> String {
        switch format {
        case .svg:
            return svg
        case .reactJSX:
            return formatReact(svg, componentName: componentName, typescript: false)
        case .reactTSX:
            return formatReact(svg, componentName: componentName, typescript: true)
        case .dataURI:
            return encodeDataURI(svg)
        case .cssBackground:
            let dataURI = encodeDataURI(svg)
            return "background-image: url(\"\(dataURI)\");"
        case .swiftUIShape:
            return formatSwiftUIShape(svg, componentName: componentName)
        }
    }

    public static func intrinsicSize(of svg: String) -> CGSize {
        guard let root = svgRootElement(from: svg) else {
            return defaultRasterSize
        }
        let width = parseLength(root.attribute(forName: "width")?.stringValue)
        let height = parseLength(root.attribute(forName: "height")?.stringValue)
        if let width, let height {
            return CGSize(width: width, height: height)
        }
        if let viewBox = parseViewBox(root.attribute(forName: "viewBox")?.stringValue) {
            if let width {
                return CGSize(width: width, height: width * (viewBox.height / viewBox.width))
            }
            if let height {
                return CGSize(width: height * (viewBox.width / viewBox.height), height: height)
            }
            return viewBox.size
        }
        return defaultRasterSize
    }

    public static func renderPNG(
        _ svg: String,
        scale: CGFloat = 1,
        background: CGColor? = nil
    ) throws -> Data {
        guard scale.isFinite, scale > 0 else {
            throw SVGExportError.rasterizationFailed
        }
        let trimmed = try validatedSVGString(svg)
        let size = intrinsicSize(of: trimmed)
        let rawWidth = size.width * scale
        let rawHeight = size.height * scale
        guard rawWidth.isFinite, rawHeight.isFinite, rawWidth > 0, rawHeight > 0 else {
            throw SVGExportError.rasterizationFailed
        }
        let limitScale = min(1, maxRasterEdge / max(rawWidth, rawHeight))
        let pixelWidth = max(1, min(Int(maxRasterEdge), Int((rawWidth * limitScale).rounded())))
        let pixelHeight = max(1, min(Int(maxRasterEdge), Int((rawHeight * limitScale).rounded())))

        return try autoreleasepool {
            guard let image = NSImage(data: Data(trimmed.utf8)) else {
                throw SVGExportError.invalidSVG
            }
            guard let srgb = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB() as CGColorSpace?,
                  let context = CGContext(
                      data: nil,
                      width: pixelWidth,
                      height: pixelHeight,
                      bitsPerComponent: 8,
                      bytesPerRow: pixelWidth * 4,
                      space: srgb,
                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
                  ) else {
                throw SVGExportError.rasterizationFailed
            }

            let targetRect = CGRect(x: 0, y: 0, width: pixelWidth, height: pixelHeight)
            if let background {
                context.setFillColor(background)
                context.fill(targetRect)
            }

            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
            image.draw(in: targetRect, from: .zero, operation: .sourceOver, fraction: 1)
            NSGraphicsContext.restoreGraphicsState()

            guard let cgImage = context.makeImage() else {
                throw SVGExportError.rasterizationFailed
            }
            let output = NSMutableData()
            guard let destination = CGImageDestinationCreateWithData(
                output,
                UTType.png.identifier as CFString,
                1,
                nil
            ) else {
                throw SVGExportError.rasterizationFailed
            }
            CGImageDestinationAddImage(destination, cgImage, nil)
            guard CGImageDestinationFinalize(destination) else {
                throw SVGExportError.rasterizationFailed
            }
            return output as Data
        }
    }

    public static func renderPDF(_ svg: String) throws -> Data {
        let trimmed = try validatedSVGString(svg)
        let size = intrinsicSize(of: trimmed)
        guard size.width.isFinite, size.height.isFinite, size.width > 0, size.height > 0 else {
            throw SVGExportError.pdfCreationFailed
        }

        return try autoreleasepool {
            guard let image = NSImage(data: Data(trimmed.utf8)) else {
                throw SVGExportError.invalidSVG
            }
            let data = NSMutableData()
            var mediaBox = CGRect(origin: .zero, size: size)
            guard let consumer = CGDataConsumer(data: data),
                  let pdfContext = CGContext(consumer: consumer, mediaBox: &mediaBox, nil) else {
                throw SVGExportError.pdfCreationFailed
            }

            pdfContext.beginPDFPage(nil)
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(cgContext: pdfContext, flipped: false)
            image.draw(in: mediaBox, from: .zero, operation: .copy, fraction: 1)
            NSGraphicsContext.restoreGraphicsState()
            pdfContext.endPDFPage()
            pdfContext.closePDF()

            guard data.length > 0 else {
                throw SVGExportError.pdfCreationFailed
            }
            return data as Data
        }
    }

    // MARK: - Validation & Sizing

    private static func validatedSVGString(_ svg: String) throws -> String {
        let trimmed = svg.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let xml = try? XMLDocument(xmlString: trimmed, options: [.nodeLoadExternalEntitiesNever]),
              let root = xml.rootElement(),
              root.localName == "svg" || root.name == "svg" else {
            throw SVGExportError.invalidSVG
        }
        return trimmed
    }

    private static func svgRootElement(from svg: String) -> XMLElement? {
        let trimmed = svg.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let xml = try? XMLDocument(xmlString: trimmed, options: [.nodeLoadExternalEntitiesNever]),
              let root = xml.rootElement(),
              root.localName == "svg" || root.name == "svg" else {
            return nil
        }
        return root
    }

    private static func parseLength(_ raw: String?) -> CGFloat? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let numeric = trimmed.hasSuffix("px") ? String(trimmed.dropLast(2)) : trimmed
        guard let value = Double(numeric), value.isFinite, value > 0 else { return nil }
        return CGFloat(value)
    }

    private static func parseViewBox(_ raw: String?) -> CGRect? {
        guard let raw else { return nil }
        let values = raw
            .split(whereSeparator: { $0.isWhitespace || $0 == "," })
            .compactMap { Double($0) }
        guard values.count == 4,
              values.allSatisfy(\.isFinite),
              values[2] > 0,
              values[3] > 0 else {
            return nil
        }
        return CGRect(x: values[0], y: values[1], width: values[2], height: values[3])
    }

    private static func sanitizeComponentName(_ raw: String) -> String {
        let tokens = raw.split { character in
            !character.isASCII || (!character.isLetter && !character.isNumber)
        }
        var name = tokens.map { token -> String in
            guard let first = token.first else { return "" }
            return String(first).uppercased() + token.dropFirst()
        }.joined()
        if name.isEmpty {
            return "VectorIcon"
        }
        if let first = name.first, first.isNumber {
            name = "Icon" + name
        }
        if ["Self", "Type", "Protocol"].contains(name) {
            name += "Icon"
        }
        return name
    }

    // MARK: - Data URI

    private static func encodeDataURI(_ svg: String) -> String {
        let normalized = svg
            .replacingOccurrences(of: "\r\n", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\r", with: " ")
            .replacingOccurrences(of: "\t", with: " ")
            .replacingOccurrences(of: "\"", with: "'")
            .replacingOccurrences(of: #" {2,}"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)

        var encoded = String()
        encoded.reserveCapacity(normalized.utf8.count + 32)
        for byte in normalized.utf8 {
            switch byte {
            case 0x25: encoded += "%25" // %
            case 0x23: encoded += "%23" // #
            case 0x3C: encoded += "%3C" // <
            case 0x3E: encoded += "%3E" // >
            case 0x7B: encoded += "%7B" // {
            case 0x7D: encoded += "%7D" // }
            case 0x20...0x7E:
                encoded.append(Character(UnicodeScalar(byte)))
            default:
                let hex = String(byte, radix: 16, uppercase: true)
                encoded += byte < 0x10 ? "%0\(hex)" : "%\(hex)"
            }
        }
        return "data:image/svg+xml;utf8,\(encoded)"
    }

    // MARK: - React JSX / TSX

    private static let jsxAttributeMap: [String: String] = [
        "stroke-width": "strokeWidth",
        "stroke-linecap": "strokeLinecap",
        "stroke-linejoin": "strokeLinejoin",
        "stroke-miterlimit": "strokeMiterlimit",
        "stroke-dasharray": "strokeDasharray",
        "stroke-dashoffset": "strokeDashoffset",
        "stroke-opacity": "strokeOpacity",
        "fill-rule": "fillRule",
        "fill-opacity": "fillOpacity",
        "clip-path": "clipPath",
        "clip-rule": "clipRule",
        "stop-color": "stopColor",
        "stop-opacity": "stopOpacity",
        "font-family": "fontFamily",
        "font-size": "fontSize",
        "font-weight": "fontWeight",
        "font-style": "fontStyle",
        "text-anchor": "textAnchor",
        "dominant-baseline": "dominantBaseline",
        "alignment-baseline": "alignmentBaseline",
        "letter-spacing": "letterSpacing",
        "word-spacing": "wordSpacing",
        "vector-effect": "vectorEffect",
        "shape-rendering": "shapeRendering",
        "gradient-units": "gradientUnits",
        "gradient-transform": "gradientTransform",
        "spread-method": "spreadMethod",
        "pattern-units": "patternUnits",
        "pattern-content-units": "patternContentUnits",
        "pattern-transform": "patternTransform",
        "mask-units": "maskUnits",
        "mask-content-units": "maskContentUnits",
        "clip-path-units": "clipPathUnits",
        "xlink:href": "xlinkHref",
        "class": "className",
        "for": "htmlFor",
        "tabindex": "tabIndex",
        "xml:space": "xmlSpace",
        "xml:lang": "xmlLang",
        "xmlns:xlink": "xmlnsXlink",
    ]

    private static let inlineTextTags: Set<String> = ["text", "tspan", "title", "desc"]

    private static func formatReact(_ svg: String, componentName: String, typescript: Bool) -> String {
        let name = sanitizeComponentName(componentName)
        let jsxMarkup: String
        if let root = svgRootElement(from: svg) {
            var lines: [String] = []
            serializeJSXElement(root, depth: 0, isRoot: true, into: &lines)
            jsxMarkup = lines.joined(separator: "\n")
        } else {
            jsxMarkup = fallbackTransformJSX(svg)
        }

        let indented = jsxMarkup
            .split(separator: "\n", omittingEmptySubsequences: false)
            .map { $0.isEmpty ? "" : "    \($0)" }
            .joined(separator: "\n")

        if typescript {
            return """
            import type { SVGProps } from "react";

            export function \(name)(props: SVGProps<SVGSVGElement>) {
              return (
            \(indented)
              );
            }
            """
        } else {
            return """
            export function \(name)(props) {
              return (
            \(indented)
              );
            }
            """
        }
    }

    private static func serializeJSXElement(
        _ element: XMLElement,
        depth: Int,
        isRoot: Bool,
        into lines: inout [String]
    ) {
        let tag = element.name ?? element.localName ?? "g"
        let indent = String(repeating: "  ", count: depth)
        var attrs: [String] = []

        if let namespaces = element.namespaces {
            for ns in namespaces {
                guard let uri = ns.stringValue, !uri.isEmpty else { continue }
                let nsName = ns.name ?? ""
                let attrName = nsName.isEmpty ? "xmlns" : jsxAttributeName("xmlns:\(nsName)")
                attrs.append("\(attrName)=\"\(escapeXMLAttribute(uri))\"")
            }
        }

        if let attributes = element.attributes {
            for attribute in attributes {
                guard let name = attribute.name, let value = attribute.stringValue else { continue }
                if name == "style" {
                    if let styleObject = formatJSXStyleObject(value) {
                        attrs.append("style={{\(styleObject)}}")
                    }
                } else {
                    let converted = jsxAttributeName(name)
                    attrs.append("\(converted)=\"\(escapeXMLAttribute(value))\"")
                }
            }
        }

        if isRoot {
            attrs.append("{...props}")
        }

        let attrSuffix = attrs.isEmpty ? "" : " " + attrs.joined(separator: " ")
        let children = element.children ?? []
        let inlineText = inlineTextTags.contains(tag)
        let meaningfulChildren = children.filter { node in
            if node.kind == .text {
                if inlineText { return !(node.stringValue ?? "").isEmpty }
                return !(node.stringValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            }
            return node.kind == .element || node.kind == .comment
        }

        if meaningfulChildren.isEmpty {
            lines.append("\(indent)<\(tag)\(attrSuffix) />")
            return
        }

        if inlineText && meaningfulChildren.allSatisfy({ $0.kind == .text }) {
            let text = meaningfulChildren.map { escapeJSXText($0.stringValue ?? "") }.joined()
            lines.append("\(indent)<\(tag)\(attrSuffix)>\(text)</\(tag)>")
            return
        }

        lines.append("\(indent)<\(tag)\(attrSuffix)>")
        for child in meaningfulChildren {
            switch child.kind {
            case .element:
                if let childElement = child as? XMLElement {
                    serializeJSXElement(childElement, depth: depth + 1, isRoot: false, into: &lines)
                }
            case .comment:
                let comment = (child.stringValue ?? "")
                    .replacingOccurrences(of: "*/", with: "* /")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                lines.append("\(indent)  {/* \(comment) */}")
            case .text:
                let text = escapeJSXText(child.stringValue ?? "")
                if !text.isEmpty {
                    lines.append("\(indent)  \(text)")
                }
            default:
                break
            }
        }
        lines.append("\(indent)</\(tag)>")
    }

    private static func jsxAttributeName(_ name: String) -> String {
        if let mapped = jsxAttributeMap[name] {
            return mapped
        }
        if name.hasPrefix("aria-") || name.hasPrefix("data-") {
            return name
        }
        guard name.contains("-") || name.contains(":") else {
            return name
        }
        let parts = name.split { $0 == "-" || $0 == ":" }
        guard let first = parts.first else { return name }
        let rest = parts.dropFirst().map { part -> String in
            guard let head = part.first else { return "" }
            return String(head).uppercased() + part.dropFirst()
        }
        return String(first) + rest.joined()
    }

    private static func formatJSXStyleObject(_ style: String) -> String? {
        var entries: [String] = []
        for declaration in splitCSSDeclarations(style) {
            guard let colon = declaration.firstIndex(of: ":") else { continue }
            let rawProp = declaration[..<colon].trimmingCharacters(in: .whitespacesAndNewlines)
            let rawVal = declaration[declaration.index(after: colon)...]
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !rawProp.isEmpty, !rawVal.isEmpty else { continue }

            let key: String
            let quotedKey: String
            if rawProp.hasPrefix("--") {
                key = rawProp
                quotedKey = "\"\(escapeJSString(key))\""
            } else {
                key = cssPropertyToCamelCase(rawProp)
                quotedKey = key
            }

            let formattedValue: String
            if isPlainJSNumber(rawVal) {
                formattedValue = rawVal
            } else {
                formattedValue = "\"\(escapeJSString(rawVal))\""
            }
            entries.append("\(quotedKey): \(formattedValue)")
        }
        guard !entries.isEmpty else { return nil }
        return " " + entries.joined(separator: ", ") + " "
    }

    private static func splitCSSDeclarations(_ style: String) -> [String] {
        var result: [String] = []
        var current = ""
        var quote: Character?
        var parenDepth = 0
        for ch in style {
            if let q = quote {
                current.append(ch)
                if ch == q { quote = nil }
            } else if ch == "\"" || ch == "'" {
                quote = ch
                current.append(ch)
            } else if ch == "(" {
                parenDepth += 1
                current.append(ch)
            } else if ch == ")" {
                parenDepth = max(0, parenDepth - 1)
                current.append(ch)
            } else if ch == ";" && parenDepth == 0 {
                result.append(current)
                current = ""
            } else {
                current.append(ch)
            }
        }
        if !current.isEmpty { result.append(current) }
        return result
    }

    private static func cssPropertyToCamelCase(_ property: String) -> String {
        let lower = property.lowercased()
        let parts = lower.split(separator: "-")
        guard !parts.isEmpty else { return lower }
        if lower.hasPrefix("-") {
            return parts.map { part in
                guard let first = part.first else { return "" }
                return String(first).uppercased() + part.dropFirst()
            }.joined()
        }
        let first = String(parts[0])
        let rest = parts.dropFirst().map { part -> String in
            guard let head = part.first else { return "" }
            return String(head).uppercased() + part.dropFirst()
        }
        return first + rest.joined()
    }

    private static func isPlainJSNumber(_ value: String) -> Bool {
        guard !value.isEmpty,
              !value.hasPrefix("+"),
              !value.hasPrefix("0x"),
              !value.hasPrefix("0X"),
              let number = Double(value),
              number.isFinite else {
            return false
        }
        return true
    }

    private static func escapeXMLAttribute(_ text: String) -> String {
        text.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
    }

    private static func escapeJSXText(_ text: String) -> String {
        var output = String()
        output.reserveCapacity(text.count)
        for character in text {
            switch character {
            case "&": output += "&amp;"
            case "<": output += "&lt;"
            case ">": output += "&gt;"
            case "{": output += "{\"{\"}"
            case "}": output += "{\"}\"}"
            default: output.append(character)
            }
        }
        return output
    }

    private static func escapeJSString(_ text: String) -> String {
        text.replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
            .replacingOccurrences(of: "\n", with: "\\n")
            .replacingOccurrences(of: "\r", with: "\\r")
    }

    private static func fallbackTransformJSX(_ svg: String) -> String {
        var output = svg
            .replacingOccurrences(of: #"<\?xml[^>]*\?>"#, with: "", options: .regularExpression)
            .replacingOccurrences(of: #"<!--([\s\S]*?)-->"#, with: "{/*$1*/}", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)

        for (svgAttr, jsxAttr) in jsxAttributeMap {
            let pattern = #"(?<=[\s<])\#(NSRegularExpression.escapedPattern(for: svgAttr))(?=\s*=)"#
            output = output.replacingOccurrences(of: pattern, with: jsxAttr, options: .regularExpression)
        }

        if let regex = try? NSRegularExpression(pattern: #"\bstyle\s*=\s*"([^"]*)""#) {
            let matches = regex.matches(in: output, range: NSRange(output.startIndex..., in: output)).reversed()
            for match in matches {
                guard let fullRange = Range(match.range, in: output),
                      let valueRange = Range(match.range(at: 1), in: output) else { continue }
                if let styleObject = formatJSXStyleObject(String(output[valueRange])) {
                    output.replaceSubrange(fullRange, with: "style={{\(styleObject)}}")
                } else {
                    output.replaceSubrange(fullRange, with: "")
                }
            }
        }

        if let svgOpen = output.range(of: #"<svg\b[^>]*?/?>"#, options: .regularExpression) {
            let tag = String(output[svgOpen])
            if tag.hasSuffix("/>") {
                let injected = tag.dropLast(2) + " {...props} />"
                output.replaceSubrange(svgOpen, with: injected)
            } else if tag.hasSuffix(">") {
                let injected = tag.dropLast(1) + " {...props}>"
                output.replaceSubrange(svgOpen, with: injected)
            }
        }
        return output
    }

    // MARK: - SwiftUI Shape

    private static let skippedShapeTags: Set<String> = [
        "defs", "clipPath", "mask", "pattern", "symbol",
        "linearGradient", "radialGradient", "title", "desc", "style", "script"
    ]

    private static func formatSwiftUIShape(_ svg: String, componentName: String) -> String {
        let name = sanitizeComponentName(componentName)
        let root = svgRootElement(from: svg)
        let viewBox: CGRect = {
            guard let root else { return defaultViewBox }
            if let vb = parseViewBox(root.attribute(forName: "viewBox")?.stringValue) {
                return vb
            }
            let width = parseLength(root.attribute(forName: "width")?.stringValue) ?? defaultViewBox.width
            let height = parseLength(root.attribute(forName: "height")?.stringValue) ?? defaultViewBox.height
            return CGRect(x: 0, y: 0, width: width, height: height)
        }()

        var bodyLines: [String] = []
        if let root {
            collectSwiftUIShapeCommands(root, ctm: .identity, into: &bodyLines)
        }

        let vbW = formatNumber(viewBox.width)
        let vbH = formatNumber(viewBox.height)
        let minXShift = viewBox.minX == 0 ? "" : " - \(formatNumber(viewBox.minX)) * scale"
        let minYShift = viewBox.minY == 0 ? "" : " - \(formatNumber(viewBox.minY)) * scale"

        var result = """
        struct \(name): Shape {
            func path(in rect: CGRect) -> Path {
        """
        if bodyLines.isEmpty {
            result += """

                    return Path()
                }
            }
            """
            return result
        }

        let usesPointHelper = bodyLines.contains { $0.contains("p(") }
        result += """

                var path = Path()
                guard rect.width > 0, rect.height > 0 else { return path }
                let scale = min(rect.width / \(vbW), rect.height / \(vbH))
                let offsetX = rect.minX + (rect.width - \(vbW) * scale) / 2\(minXShift)
                let offsetY = rect.minY + (rect.height - \(vbH) * scale) / 2\(minYShift)
        """
        if usesPointHelper {
            result += "\n        func p(_ x: CGFloat, _ y: CGFloat) -> CGPoint {\n"
            result += "            CGPoint(x: offsetX + x * scale, y: offsetY + y * scale)\n"
            result += "        }\n"
        } else {
            result += "\n        _ = (scale, offsetX, offsetY)\n"
        }
        for line in bodyLines {
            result += "        \(line)\n"
        }
        result += """
                return path
            }
        }
        """
        return result
    }

    private static func collectSwiftUIShapeCommands(
        _ element: XMLElement,
        ctm: CGAffineTransform,
        into lines: inout [String]
    ) {
        let tag = element.localName ?? element.name ?? ""
        if skippedShapeTags.contains(tag) { return }
        if element.attribute(forName: "display")?.stringValue == "none"
            || element.attribute(forName: "visibility")?.stringValue == "hidden" {
            return
        }

        let localTransform = parseSVGTransform(element.attribute(forName: "transform")?.stringValue)
        let effectiveCTM = localTransform.concatenating(ctm)

        switch tag {
        case "svg", "g":
            for child in element.children ?? [] {
                if let childElement = child as? XMLElement {
                    collectSwiftUIShapeCommands(childElement, ctm: effectiveCTM, into: &lines)
                }
            }
        case "rect":
            emitRect(element, ctm: effectiveCTM, into: &lines)
        case "circle":
            emitCircle(element, ctm: effectiveCTM, into: &lines)
        case "ellipse":
            emitEllipse(element, ctm: effectiveCTM, into: &lines)
        case "line":
            emitLine(element, ctm: effectiveCTM, into: &lines)
        case "polyline":
            emitPoly(element, closed: false, ctm: effectiveCTM, into: &lines)
        case "polygon":
            emitPoly(element, closed: true, ctm: effectiveCTM, into: &lines)
        case "path":
            if let d = element.attribute(forName: "d")?.stringValue {
                emitPath(d, ctm: effectiveCTM, into: &lines)
            }
        default:
            for child in element.children ?? [] {
                if let childElement = child as? XMLElement {
                    collectSwiftUIShapeCommands(childElement, ctm: effectiveCTM, into: &lines)
                }
            }
        }
    }

    private static func emitRect(_ element: XMLElement, ctm: CGAffineTransform, into lines: inout [String]) {
        let x = numberAttr(element, "x") ?? 0
        let y = numberAttr(element, "y") ?? 0
        guard let w = numberAttr(element, "width"), let h = numberAttr(element, "height"), w > 0, h > 0 else {
            return
        }
        let rawRx = numberAttr(element, "rx")
        let rawRy = numberAttr(element, "ry")
        var rx = rawRx ?? rawRy ?? 0
        var ry = rawRy ?? rawRx ?? 0
        rx = min(max(0, rx), w / 2)
        ry = min(max(0, ry), h / 2)

        if isAxisAlignedPositive(ctm) {
            let origin = CGPoint(x: x, y: y).applying(ctm)
            let nw = w * ctm.a
            let nh = h * ctm.d
            let nrx = rx * ctm.a
            let nry = ry * ctm.d
            let rectExpr = "CGRect(origin: p(\(formatNumber(origin.x)), \(formatNumber(origin.y))), size: CGSize(width: \(formatNumber(nw)) * scale, height: \(formatNumber(nh)) * scale))"
            if nrx > 0 && nry > 0 {
                lines.append("path.addRoundedRect(in: \(rectExpr), cornerSize: CGSize(width: \(formatNumber(nrx)) * scale, height: \(formatNumber(nry)) * scale), style: .circular)")
            } else {
                lines.append("path.addRect(\(rectExpr))")
            }
        } else if rx > 0 && ry > 0 {
            let k = 0.5522847498307936
            let kx = rx * k
            let ky = ry * k
            emitMove(CGPoint(x: x + rx, y: y), ctm: ctm, into: &lines)
            emitLineTo(CGPoint(x: x + w - rx, y: y), ctm: ctm, into: &lines)
            emitCurveTo(
                CGPoint(x: x + w, y: y + ry),
                c1: CGPoint(x: x + w - rx + kx, y: y),
                c2: CGPoint(x: x + w, y: y + ry - ky),
                ctm: ctm,
                into: &lines
            )
            emitLineTo(CGPoint(x: x + w, y: y + h - ry), ctm: ctm, into: &lines)
            emitCurveTo(
                CGPoint(x: x + w - rx, y: y + h),
                c1: CGPoint(x: x + w, y: y + h - ry + ky),
                c2: CGPoint(x: x + w - rx + kx, y: y + h),
                ctm: ctm,
                into: &lines
            )
            emitLineTo(CGPoint(x: x + rx, y: y + h), ctm: ctm, into: &lines)
            emitCurveTo(
                CGPoint(x: x, y: y + h - ry),
                c1: CGPoint(x: x + rx - kx, y: y + h),
                c2: CGPoint(x: x, y: y + h - ry + ky),
                ctm: ctm,
                into: &lines
            )
            emitLineTo(CGPoint(x: x, y: y + ry), ctm: ctm, into: &lines)
            emitCurveTo(
                CGPoint(x: x + rx, y: y),
                c1: CGPoint(x: x, y: y + ry - ky),
                c2: CGPoint(x: x + rx - kx, y: y),
                ctm: ctm,
                into: &lines
            )
            lines.append("path.closeSubpath()")
        } else {
            emitMove(CGPoint(x: x, y: y), ctm: ctm, into: &lines)
            emitLineTo(CGPoint(x: x + w, y: y), ctm: ctm, into: &lines)
            emitLineTo(CGPoint(x: x + w, y: y + h), ctm: ctm, into: &lines)
            emitLineTo(CGPoint(x: x, y: y + h), ctm: ctm, into: &lines)
            lines.append("path.closeSubpath()")
        }
    }

    private static func emitCircle(_ element: XMLElement, ctm: CGAffineTransform, into lines: inout [String]) {
        let cx = numberAttr(element, "cx") ?? 0
        let cy = numberAttr(element, "cy") ?? 0
        guard let r = numberAttr(element, "r"), r > 0 else { return }
        emitEllipseGeometry(cx: cx, cy: cy, rx: r, ry: r, ctm: ctm, into: &lines)
    }

    private static func emitEllipse(_ element: XMLElement, ctm: CGAffineTransform, into lines: inout [String]) {
        let cx = numberAttr(element, "cx") ?? 0
        let cy = numberAttr(element, "cy") ?? 0
        guard let rx = numberAttr(element, "rx"), let ry = numberAttr(element, "ry"), rx > 0, ry > 0 else {
            return
        }
        emitEllipseGeometry(cx: cx, cy: cy, rx: rx, ry: ry, ctm: ctm, into: &lines)
    }

    private static func emitEllipseGeometry(
        cx: Double,
        cy: Double,
        rx: Double,
        ry: Double,
        ctm: CGAffineTransform,
        into lines: inout [String]
    ) {
        if isAxisAlignedPositive(ctm) {
            let origin = CGPoint(x: cx - rx, y: cy - ry).applying(ctm)
            let nw = rx * 2 * ctm.a
            let nh = ry * 2 * ctm.d
            lines.append("path.addEllipse(in: CGRect(origin: p(\(formatNumber(origin.x)), \(formatNumber(origin.y))), size: CGSize(width: \(formatNumber(nw)) * scale, height: \(formatNumber(nh)) * scale)))")
        } else {
            let k = 0.5522847498307936
            let kx = rx * k
            let ky = ry * k
            emitMove(CGPoint(x: cx + rx, y: cy), ctm: ctm, into: &lines)
            emitCurveTo(
                CGPoint(x: cx, y: cy + ry),
                c1: CGPoint(x: cx + rx, y: cy + ky),
                c2: CGPoint(x: cx + kx, y: cy + ry),
                ctm: ctm,
                into: &lines
            )
            emitCurveTo(
                CGPoint(x: cx - rx, y: cy),
                c1: CGPoint(x: cx - kx, y: cy + ry),
                c2: CGPoint(x: cx - rx, y: cy + ky),
                ctm: ctm,
                into: &lines
            )
            emitCurveTo(
                CGPoint(x: cx, y: cy - ry),
                c1: CGPoint(x: cx - rx, y: cy - ky),
                c2: CGPoint(x: cx - kx, y: cy - ry),
                ctm: ctm,
                into: &lines
            )
            emitCurveTo(
                CGPoint(x: cx + rx, y: cy),
                c1: CGPoint(x: cx + kx, y: cy - ry),
                c2: CGPoint(x: cx + rx, y: cy - ky),
                ctm: ctm,
                into: &lines
            )
            lines.append("path.closeSubpath()")
        }
    }

    private static func emitLine(_ element: XMLElement, ctm: CGAffineTransform, into lines: inout [String]) {
        let x1 = numberAttr(element, "x1") ?? 0
        let y1 = numberAttr(element, "y1") ?? 0
        let x2 = numberAttr(element, "x2") ?? 0
        let y2 = numberAttr(element, "y2") ?? 0
        emitMove(CGPoint(x: x1, y: y1), ctm: ctm, into: &lines)
        emitLineTo(CGPoint(x: x2, y: y2), ctm: ctm, into: &lines)
    }

    private static func emitPoly(
        _ element: XMLElement,
        closed: Bool,
        ctm: CGAffineTransform,
        into lines: inout [String]
    ) {
        guard let rawPoints = element.attribute(forName: "points")?.stringValue else { return }
        var scanner = SVGNumberScanner(rawPoints)
        var coordinates: [Double] = []
        while let value = scanner.nextNumber() {
            coordinates.append(value)
        }
        guard coordinates.count >= 2 else { return }
        emitMove(CGPoint(x: coordinates[0], y: coordinates[1]), ctm: ctm, into: &lines)
        var index = 2
        while index + 1 < coordinates.count {
            emitLineTo(CGPoint(x: coordinates[index], y: coordinates[index + 1]), ctm: ctm, into: &lines)
            index += 2
        }
        if closed {
            lines.append("path.closeSubpath()")
        }
    }

    private static func emitPath(_ d: String, ctm: CGAffineTransform, into lines: inout [String]) {
        var scanner = SVGNumberScanner(d)
        var current = CGPoint.zero
        var subpathStart = CGPoint.zero
        var hasCurrentPoint = false
        var lastCommand: Character?
        var lastControl = CGPoint.zero

        while let command = scanner.nextCommand() {
            switch command {
            case "M", "m":
                let isRelative = command == "m"
                var isFirstPair = true
                while scanner.hasNextNumber() {
                    guard let x = scanner.nextNumber(), let y = scanner.nextNumber() else { break }
                    let target: CGPoint
                    if isRelative && (!isFirstPair || hasCurrentPoint) {
                        target = CGPoint(x: current.x + x, y: current.y + y)
                    } else {
                        target = CGPoint(x: x, y: y)
                    }
                    let pairCommand = isFirstPair ? command : (isRelative ? "l" : "L")
                    if isFirstPair {
                        emitMove(target, ctm: ctm, into: &lines)
                        subpathStart = target
                        hasCurrentPoint = true
                        isFirstPair = false
                    } else {
                        emitLineTo(target, ctm: ctm, into: &lines)
                    }
                    current = target
                    lastCommand = pairCommand
                }

            case "L", "l":
                let isRelative = command == "l"
                while scanner.hasNextNumber() {
                    guard let x = scanner.nextNumber(), let y = scanner.nextNumber() else { break }
                    let target = isRelative ? CGPoint(x: current.x + x, y: current.y + y) : CGPoint(x: x, y: y)
                    emitLineTo(target, ctm: ctm, into: &lines)
                    current = target
                    hasCurrentPoint = true
                    lastCommand = command
                }

            case "H", "h":
                let isRelative = command == "h"
                while scanner.hasNextNumber() {
                    guard let x = scanner.nextNumber() else { break }
                    let targetX = isRelative ? current.x + x : x
                    let target = CGPoint(x: targetX, y: current.y)
                    emitLineTo(target, ctm: ctm, into: &lines)
                    current = target
                    hasCurrentPoint = true
                    lastCommand = command
                }

            case "V", "v":
                let isRelative = command == "v"
                while scanner.hasNextNumber() {
                    guard let y = scanner.nextNumber() else { break }
                    let targetY = isRelative ? current.y + y : y
                    let target = CGPoint(x: current.x, y: targetY)
                    emitLineTo(target, ctm: ctm, into: &lines)
                    current = target
                    hasCurrentPoint = true
                    lastCommand = command
                }

            case "C", "c":
                let isRelative = command == "c"
                while scanner.hasNextNumber() {
                    guard let x1 = scanner.nextNumber(), let y1 = scanner.nextNumber(),
                          let x2 = scanner.nextNumber(), let y2 = scanner.nextNumber(),
                          let x = scanner.nextNumber(), let y = scanner.nextNumber() else { break }
                    let c1 = isRelative ? CGPoint(x: current.x + x1, y: current.y + y1) : CGPoint(x: x1, y: y1)
                    let c2 = isRelative ? CGPoint(x: current.x + x2, y: current.y + y2) : CGPoint(x: x2, y: y2)
                    let end = isRelative ? CGPoint(x: current.x + x, y: current.y + y) : CGPoint(x: x, y: y)
                    emitCurveTo(end, c1: c1, c2: c2, ctm: ctm, into: &lines)
                    lastControl = c2
                    current = end
                    hasCurrentPoint = true
                    lastCommand = command
                }

            case "S", "s":
                let isRelative = command == "s"
                while scanner.hasNextNumber() {
                    guard let x2 = scanner.nextNumber(), let y2 = scanner.nextNumber(),
                          let x = scanner.nextNumber(), let y = scanner.nextNumber() else { break }
                    let c1: CGPoint
                    if let prev = lastCommand, ["C", "c", "S", "s"].contains(prev) {
                        c1 = CGPoint(x: 2 * current.x - lastControl.x, y: 2 * current.y - lastControl.y)
                    } else {
                        c1 = current
                    }
                    let c2 = isRelative ? CGPoint(x: current.x + x2, y: current.y + y2) : CGPoint(x: x2, y: y2)
                    let end = isRelative ? CGPoint(x: current.x + x, y: current.y + y) : CGPoint(x: x, y: y)
                    emitCurveTo(end, c1: c1, c2: c2, ctm: ctm, into: &lines)
                    lastControl = c2
                    current = end
                    hasCurrentPoint = true
                    lastCommand = command
                }

            case "Q", "q":
                let isRelative = command == "q"
                while scanner.hasNextNumber() {
                    guard let x1 = scanner.nextNumber(), let y1 = scanner.nextNumber(),
                          let x = scanner.nextNumber(), let y = scanner.nextNumber() else { break }
                    let control = isRelative ? CGPoint(x: current.x + x1, y: current.y + y1) : CGPoint(x: x1, y: y1)
                    let end = isRelative ? CGPoint(x: current.x + x, y: current.y + y) : CGPoint(x: x, y: y)
                    emitQuadCurveTo(end, control: control, ctm: ctm, into: &lines)
                    lastControl = control
                    current = end
                    hasCurrentPoint = true
                    lastCommand = command
                }

            case "T", "t":
                let isRelative = command == "t"
                while scanner.hasNextNumber() {
                    guard let x = scanner.nextNumber(), let y = scanner.nextNumber() else { break }
                    let control: CGPoint
                    if let prev = lastCommand, ["Q", "q", "T", "t"].contains(prev) {
                        control = CGPoint(x: 2 * current.x - lastControl.x, y: 2 * current.y - lastControl.y)
                    } else {
                        control = current
                    }
                    let end = isRelative ? CGPoint(x: current.x + x, y: current.y + y) : CGPoint(x: x, y: y)
                    emitQuadCurveTo(end, control: control, ctm: ctm, into: &lines)
                    lastControl = control
                    current = end
                    hasCurrentPoint = true
                    lastCommand = command
                }

            case "A", "a":
                let isRelative = command == "a"
                while scanner.hasNextNumber() {
                    guard let rx = scanner.nextNumber(),
                          let ry = scanner.nextNumber(),
                          let rotation = scanner.nextNumber(),
                          let largeArc = scanner.nextFlag(),
                          let sweep = scanner.nextFlag(),
                          let x = scanner.nextNumber(),
                          let y = scanner.nextNumber() else { break }
                    let end = isRelative ? CGPoint(x: current.x + x, y: current.y + y) : CGPoint(x: x, y: y)
                    emitArc(
                        from: current,
                        to: end,
                        rx: rx,
                        ry: ry,
                        xAxisRotationDegrees: rotation,
                        largeArc: largeArc,
                        sweep: sweep,
                        ctm: ctm,
                        into: &lines
                    )
                    current = end
                    hasCurrentPoint = true
                    lastCommand = command
                }

            case "Z", "z":
                lines.append("path.closeSubpath()")
                current = subpathStart
                lastCommand = command

            default:
                break
            }
        }
    }

    // W3C SVG 1.1 Appendix F.6.5 / F.6.6 endpoint-to-center parameterization converted to cubic Beziers.
    private static func emitArc(
        from start: CGPoint,
        to end: CGPoint,
        rx rxInput: Double,
        ry ryInput: Double,
        xAxisRotationDegrees: Double,
        largeArc: Bool,
        sweep: Bool,
        ctm: CGAffineTransform,
        into lines: inout [String]
    ) {
        let x1 = Double(start.x)
        let y1 = Double(start.y)
        let x2 = Double(end.x)
        let y2 = Double(end.y)
        guard x1 != x2 || y1 != y2 else { return }

        var rx = abs(rxInput)
        var ry = abs(ryInput)
        guard rx > 0, ry > 0 else {
            emitLineTo(end, ctm: ctm, into: &lines)
            return
        }

        let phi = xAxisRotationDegrees * .pi / 180.0
        let cosPhi = cos(phi)
        let sinPhi = sin(phi)

        let dx2 = (x1 - x2) / 2.0
        let dy2 = (y1 - y2) / 2.0
        let x1p = cosPhi * dx2 + sinPhi * dy2
        let y1p = -sinPhi * dx2 + cosPhi * dy2

        let x1p2 = x1p * x1p
        let y1p2 = y1p * y1p
        var rx2 = rx * rx
        var ry2 = ry * ry
        let lambda = x1p2 / rx2 + y1p2 / ry2
        if lambda > 1.0 {
            let scale = sqrt(lambda)
            rx *= scale
            ry *= scale
            rx2 = rx * rx
            ry2 = ry * ry
        }

        let denominator = rx2 * y1p2 + ry2 * x1p2
        guard denominator > 0 else {
            emitLineTo(end, ctm: ctm, into: &lines)
            return
        }

        let numerator = max(0.0, rx2 * ry2 - rx2 * y1p2 - ry2 * x1p2)
        let sign = (largeArc == sweep) ? -1.0 : 1.0
        let factor = sign * sqrt(numerator / denominator)
        let cxp = factor * (rx * y1p / ry)
        let cyp = factor * (-ry * x1p / rx)

        let cx = cosPhi * cxp - sinPhi * cyp + (x1 + x2) / 2.0
        let cy = sinPhi * cxp + cosPhi * cyp + (y1 + y2) / 2.0

        func vectorAngle(_ ux: Double, _ uy: Double, _ vx: Double, _ vy: Double) -> Double {
            let lengthProduct = sqrt((ux * ux + uy * uy) * (vx * vx + vy * vy))
            guard lengthProduct > 0 else { return 0 }
            let ratio = max(-1.0, min(1.0, (ux * vx + uy * vy) / lengthProduct))
            let angleSign = (ux * vy - uy * vx) < 0 ? -1.0 : 1.0
            return angleSign * acos(ratio)
        }

        let ux = (x1p - cxp) / rx
        let uy = (y1p - cyp) / ry
        let vx = (-x1p - cxp) / rx
        let vy = (-y1p - cyp) / ry

        let theta1 = vectorAngle(1.0, 0.0, ux, uy)
        var dTheta = vectorAngle(ux, uy, vx, vy)
        if !sweep && dTheta > 0 {
            dTheta -= 2.0 * .pi
        } else if sweep && dTheta < 0 {
            dTheta += 2.0 * .pi
        }

        let segments = max(1, Int(ceil(abs(dTheta) / (.pi / 2.0))))
        let delta = dTheta / Double(segments)
        let alpha = (4.0 / 3.0) * tan(delta / 4.0)

        func mapPoint(_ unitX: Double, _ unitY: Double) -> CGPoint {
            let ex = rx * unitX
            let ey = ry * unitY
            return CGPoint(
                x: cx + cosPhi * ex - sinPhi * ey,
                y: cy + sinPhi * ex + cosPhi * ey
            )
        }

        for segment in 0..<segments {
            let t1 = theta1 + Double(segment) * delta
            let t2 = theta1 + Double(segment + 1) * delta
            let cos1 = cos(t1), sin1 = sin(t1)
            let cos2 = cos(t2), sin2 = sin(t2)

            let c1 = mapPoint(cos1 - alpha * sin1, sin1 + alpha * cos1)
            let c2 = mapPoint(cos2 + alpha * sin2, sin2 - alpha * cos2)
            let target = (segment == segments - 1) ? end : mapPoint(cos2, sin2)
            emitCurveTo(target, c1: c1, c2: c2, ctm: ctm, into: &lines)
        }
    }

    private static func isAxisAlignedPositive(_ transform: CGAffineTransform) -> Bool {
        transform.b == 0 && transform.c == 0 && transform.a > 0 && transform.d > 0
    }

    private static func emitMove(_ point: CGPoint, ctm: CGAffineTransform, into lines: inout [String]) {
        let p = point.applying(ctm)
        lines.append("path.move(to: p(\(formatNumber(p.x)), \(formatNumber(p.y))))")
    }

    private static func emitLineTo(_ point: CGPoint, ctm: CGAffineTransform, into lines: inout [String]) {
        let p = point.applying(ctm)
        lines.append("path.addLine(to: p(\(formatNumber(p.x)), \(formatNumber(p.y))))")
    }

    private static func emitQuadCurveTo(
        _ point: CGPoint,
        control: CGPoint,
        ctm: CGAffineTransform,
        into lines: inout [String]
    ) {
        let p = point.applying(ctm)
        let c = control.applying(ctm)
        lines.append("path.addQuadCurve(to: p(\(formatNumber(p.x)), \(formatNumber(p.y))), control: p(\(formatNumber(c.x)), \(formatNumber(c.y))))")
    }

    private static func emitCurveTo(
        _ point: CGPoint,
        c1: CGPoint,
        c2: CGPoint,
        ctm: CGAffineTransform,
        into lines: inout [String]
    ) {
        let p = point.applying(ctm)
        let cp1 = c1.applying(ctm)
        let cp2 = c2.applying(ctm)
        lines.append("path.addCurve(to: p(\(formatNumber(p.x)), \(formatNumber(p.y))), control1: p(\(formatNumber(cp1.x)), \(formatNumber(cp1.y))), control2: p(\(formatNumber(cp2.x)), \(formatNumber(cp2.y))))")
    }

    private static func numberAttr(_ element: XMLElement, _ name: String) -> Double? {
        guard let raw = element.attribute(forName: name)?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty else {
            return nil
        }
        let cleaned = raw.hasSuffix("px") ? String(raw.dropLast(2)) : raw
        guard let value = Double(cleaned), value.isFinite else { return nil }
        return value
    }

    private static func parseSVGTransform(_ raw: String?) -> CGAffineTransform {
        guard let raw = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return .identity
        }
        let pattern = #"([A-Za-z]+)\s*\(([^)]*)\)"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else {
            return .identity
        }
        let matches = regex.matches(in: raw, range: NSRange(raw.startIndex..., in: raw))
        var operations: [CGAffineTransform] = []
        for match in matches {
            guard let nameRange = Range(match.range(at: 1), in: raw),
                  let argsRange = Range(match.range(at: 2), in: raw) else { continue }
            let op = raw[nameRange].lowercased()
            var scanner = SVGNumberScanner(String(raw[argsRange]))
            var args: [Double] = []
            while let value = scanner.nextNumber() {
                args.append(value)
            }
            switch op {
            case "translate" where !args.isEmpty:
                let tx = args[0]
                let ty = args.count > 1 ? args[1] : 0
                operations.append(CGAffineTransform(translationX: tx, y: ty))
            case "scale" where !args.isEmpty:
                let sx = args[0]
                let sy = args.count > 1 ? args[1] : sx
                operations.append(CGAffineTransform(scaleX: sx, y: sy))
            case "rotate" where !args.isEmpty:
                let angle = args[0] * .pi / 180.0
                if args.count >= 3 {
                    let cx = args[1]
                    let cy = args[2]
                    let t = CGAffineTransform(translationX: -cx, y: -cy)
                        .concatenating(CGAffineTransform(rotationAngle: angle))
                        .concatenating(CGAffineTransform(translationX: cx, y: cy))
                    operations.append(t)
                } else {
                    operations.append(CGAffineTransform(rotationAngle: angle))
                }
            case "skewx" where !args.isEmpty:
                operations.append(CGAffineTransform(a: 1, b: 0, c: tan(args[0] * .pi / 180.0), d: 1, tx: 0, ty: 0))
            case "skewy" where !args.isEmpty:
                operations.append(CGAffineTransform(a: 1, b: tan(args[0] * .pi / 180.0), c: 0, d: 1, tx: 0, ty: 0))
            case "matrix" where args.count >= 6:
                operations.append(CGAffineTransform(
                    a: args[0], b: args[1], c: args[2], d: args[3], tx: args[4], ty: args[5]
                ))
            default:
                break
            }
        }
        return operations.reversed().reduce(.identity) { $0.concatenating($1) }
    }

    private static func formatNumber(_ value: Double) -> String {
        let cleaned = abs(value) < 0.00005 ? 0.0 : value
        let rounded = (cleaned * 10_000).rounded() / 10_000
        if rounded == rounded.rounded(.towardZero), abs(rounded) < 1e12 {
            return String(Int64(rounded))
        }
        var formatted = String(format: "%.4f", locale: Locale(identifier: "en_US_POSIX"), rounded)
        while formatted.last == "0" {
            formatted.removeLast()
        }
        if formatted.last == "." {
            formatted.removeLast()
        }
        return formatted == "-0" ? "0" : formatted
    }
}

private struct SVGNumberScanner {
    private let scalars: [UnicodeScalar]
    private var index = 0

    init(_ string: String) {
        self.scalars = Array(string.unicodeScalars)
    }

    mutating func nextCommand() -> Character? {
        skipSeparators()
        while index < scalars.count {
            let scalar = scalars[index]
            if isCommand(scalar) {
                index += 1
                return Character(scalar)
            }
            if isNumberStart(scalar) {
                return nil
            }
            index += 1
        }
        return nil
    }

    mutating func hasNextNumber() -> Bool {
        skipSeparators()
        guard index < scalars.count else { return false }
        return isNumberStart(scalars[index])
    }

    mutating func nextFlag() -> Bool? {
        skipSeparators()
        guard index < scalars.count else { return nil }
        let scalar = scalars[index]
        if scalar == "0" {
            index += 1
            return false
        }
        if scalar == "1" {
            index += 1
            return true
        }
        return nil
    }

    mutating func nextNumber() -> Double? {
        skipSeparators()
        guard index < scalars.count else { return nil }
        let start = index

        if scalars[index] == "+" || scalars[index] == "-" {
            index += 1
        }

        var hasDigits = false
        while index < scalars.count, isDigit(scalars[index]) {
            hasDigits = true
            index += 1
        }

        if index < scalars.count, scalars[index] == "." {
            index += 1
            while index < scalars.count, isDigit(scalars[index]) {
                hasDigits = true
                index += 1
            }
        }

        guard hasDigits else {
            index = start
            return nil
        }

        if index < scalars.count, scalars[index] == "e" || scalars[index] == "E" {
            let expStart = index
            index += 1
            if index < scalars.count, scalars[index] == "+" || scalars[index] == "-" {
                index += 1
            }
            var hasExpDigits = false
            while index < scalars.count, isDigit(scalars[index]) {
                hasExpDigits = true
                index += 1
            }
            if !hasExpDigits {
                index = expStart
            }
        }

        var text = String()
        text.unicodeScalars.append(contentsOf: scalars[start..<index])
        guard let value = Double(text), value.isFinite else {
            return nil
        }
        return value
    }

    private mutating func skipSeparators() {
        while index < scalars.count {
            let s = scalars[index]
            if s == "," || CharacterSet.whitespacesAndNewlines.contains(s) {
                index += 1
            } else {
                break
            }
        }
    }

    private func isDigit(_ s: UnicodeScalar) -> Bool {
        s.value >= 48 && s.value <= 57
    }

    private func isNumberStart(_ s: UnicodeScalar) -> Bool {
        isDigit(s) || s == "+" || s == "-" || s == "."
    }

    private func isCommand(_ s: UnicodeScalar) -> Bool {
        switch s {
        case "M", "m", "L", "l", "H", "h", "V", "v", "C", "c", "S", "s",
             "Q", "q", "T", "t", "A", "a", "Z", "z":
            return true
        default:
            return false
        }
    }
}
