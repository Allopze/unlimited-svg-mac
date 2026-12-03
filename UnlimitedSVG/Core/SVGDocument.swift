import Foundation

public struct SVGDocument: Sendable {
    public let source: String
    public let preview: String?
    public let complete: Bool
    public let elementCount: Int
    let drawingCount: Int

    public init(raw: String) {
        let first = raw.firstMatch(of: /<svg(?=[\s\/>])/)
        let candidate = first.map { String(raw[$0.range.lowerBound...]) } ?? raw
        if let end = candidate.range(of: "</svg\\s*>", options: [.regularExpression, .backwards]),
           candidate[end.upperBound...].trimmingCharacters(in: .whitespacesAndNewlines) == "```" {
            source = String(candidate[..<end.upperBound])
        } else {
            source = candidate
        }
        guard first != nil, source.utf8.count <= 5_000_000,
              !raw.contains(/(?i)<!\s*(?:doctype|entity)|<\?xml-stylesheet/)
        else { preview = nil; complete = false; elementCount = 0; drawingCount = 0; return }

        let parser = XMLParser(data: Data(source.utf8))
        let builder = SVGBuilder()
        parser.delegate = builder
        parser.shouldProcessNamespaces = true
        parser.externalEntityResolvingPolicy = .never
        parser.shouldResolveExternalEntities = false
        let valid = parser.parse()
        complete = valid && builder.closed && !builder.rejected
        preview = builder.rejected ? nil : builder.render()
        elementCount = builder.rejected ? 0 : builder.elementCount
        drawingCount = builder.rejected ? 0 : builder.drawingCount
    }
}

private final class SVGBuilder: NSObject, XMLParserDelegate {
    private static let namespace = "http://www.w3.org/2000/svg"
    private static let tags = Set("""
        svg g defs path rect circle ellipse line polyline polygon linearGradient radialGradient stop
        clipPath mask pattern symbol use text tspan title desc
        """.split(separator: " ").flatMap { $0.split(whereSeparator: \.isWhitespace) }.map(String.init))
    private static let geometry: Set<String> = ["path", "rect", "circle", "ellipse", "line", "polyline", "polygon"]
    private static let gradients: Set<String> = ["linearGradient", "radialGradient"]
    private static let textual: Set<String> = ["text", "tspan", "title", "desc"]
    private static let attributes = Set("""
        id width height x y x1 y1 x2 y2 cx cy r rx ry fx fy fr d points transform viewBox preserveAspectRatio
        fill fill-opacity fill-rule stroke stroke-width stroke-opacity stroke-linecap stroke-linejoin
        stroke-miterlimit stroke-dasharray stroke-dashoffset opacity color display visibility font-family
        font-size font-weight font-style text-anchor dominant-baseline alignment-baseline letter-spacing word-spacing
        clip-path clip-rule href mask offset stop-color stop-opacity gradientUnits gradientTransform spreadMethod
        patternUnits patternContentUnits patternTransform vector-effect shape-rendering overflow maskUnits maskContentUnits
        clipPathUnits
        """.split(whereSeparator: \.isWhitespace).map(String.init))

    private final class Node {
        let tag: String
        var attributes: [String: String]
        var contents: [Content] = []
        init(_ tag: String, _ attributes: [String: String]) { self.tag = tag; self.attributes = attributes }
    }

    private enum Content {
        case node(Node), text(String)
    }

    private var root: Node?
    private var stack: [Node?] = []
    private var ids: [String: Node] = [:]
    private var count = 0
    private(set) var elementCount = 0
    private(set) var drawingCount = 0
    private(set) var closed = false
    private(set) var rejected = false

    func parser(
        _ parser: XMLParser, didStartElement name: String, namespaceURI: String?,
        qualifiedName: String?, attributes: [String: String]
    ) {
        count += 1
        guard stack.count < 96, count <= 40_000 else { rejected = true; parser.abortParsing(); return }
        guard namespaceURI == nil || namespaceURI == "" || namespaceURI == Self.namespace,
              Self.tags.contains(name), stack.isEmpty ? name == "svg" : stack.last! != nil
        else { stack.append(nil); return }

        let attrs = Dictionary(attributes.sorted(by: { $0.key < $1.key }).compactMap { key, value in
            let attribute = key == "xlink:href" ? "href" : key
            return safe(attribute, value, tag: name) ? (attribute, value) : nil
        }, uniquingKeysWith: { first, _ in first })
        let node = Node(name, attrs)
        if let parent = stack.last ?? nil {
            parent.contents.append(.node(node))
        } else {
            root = node
            node.attributes["xmlns"] = Self.namespace
            if attrs["viewBox"] == nil {
                let width = attrs["width"].flatMap(Double.init).flatMap { $0.isFinite && $0 > 0 ? $0 : nil } ?? 2_048
                let height = attrs["height"].flatMap(Double.init).flatMap { $0.isFinite && $0 > 0 ? $0 : nil } ?? 2_048
                node.attributes["viewBox"] = "0 0 \(width) \(height)"
            }
        }
        if let id = node.attributes["id"] { ids[id] = node }
        stack.append(node)
    }

    func parser(_ parser: XMLParser, didEndElement: String, namespaceURI: String?, qualifiedName: String?) {
        _ = stack.popLast()
        if stack.isEmpty { closed = root != nil }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        if let node = stack.last ?? nil, ["text", "tspan", "title", "desc"].contains(node.tag) {
            node.contents.append(.text(string))
        }
    }

    func parser(_ parser: XMLParser, foundCDATA data: Data) {
        self.parser(parser, foundCharacters: String(decoding: data, as: UTF8.self))
    }

    private func safe(_ key: String, _ value: String, tag: String) -> Bool {
        guard Self.attributes.contains(key), !value.contains(/(?i)(?:https?|ftp|data|file|javascript|vbscript)\s*:/) else { return false }
        if key == "href" {
            return ["use", "linearGradient", "radialGradient", "pattern"].contains(tag)
                && value.wholeMatch(of: /#[A-Za-z_][A-Za-z0-9_.:-]*/) != nil
        }
        if ["clip-path", "mask"].contains(key) {
            return value == "none" || value.wholeMatch(of: /url\(\s*#[A-Za-z_][A-Za-z0-9_.:-]*\s*\)/) != nil
        }
        if ["fill", "stroke", "color", "stop-color"].contains(key) {
            return value.wholeMatch(of: /(?:[A-Za-z][A-Za-z0-9-]*|#[0-9a-fA-F]{3,8}|(?:rgba?|hsla?)\([0-9.,%+\-\s]+\)|url\(\s*#[A-Za-z_][A-Za-z0-9_.:-]*\s*\))/) != nil
        }
        return !value.contains(/(?i)url\s*\(/)
    }

    func render() -> String? {
        guard let root else { return nil }
        var output = ""
        render(root, depth: 0, pretty: true, insideDefinition: false, drawable: true, into: &output)
        return output
    }

    private func render(
        _ node: Node, depth: Int, pretty: Bool, insideDefinition: Bool, drawable: Bool,
        into output: inout String
    ) {
        // Local use references may only instantiate a single leaf, never a subtree or another use.
        if node.tag == "use" {
            guard !insideDefinition, let target = node.attributes["href"].flatMap({ ids[String($0.dropFirst())] }),
                  Self.geometry.contains(target.tag), target.contents.isEmpty else { return }
        }
        elementCount += 1
        if drawable, Self.geometry.contains(node.tag) || node.tag == "use" || node.tag == "text" {
            drawingCount += 1
        }
        let definition = insideDefinition || ["mask", "clipPath", "pattern", "linearGradient", "radialGradient"].contains(node.tag)
        let inline = Self.textual.contains(node.tag)
        let childrenPretty = pretty && !inline
        if pretty {
            if !output.isEmpty { output += "\n" }
            output += String(repeating: "  ", count: depth)
        }
        output += "<" + node.tag
        for (key, value) in node.attributes.sorted(by: { $0.key < $1.key }) {
            if definition {
                if key == "href" {
                    guard Self.gradients.contains(node.tag), safeGradientChain(from: node) else { continue }
                } else if ["clip-path", "mask"].contains(key) || value.hasPrefix("url(") {
                    continue
                }
            }
            output += " " + key + "=\"" + Self.escape(value) + "\""
        }
        if node.contents.isEmpty {
            output += "/>"
            return
        }
        output += ">"
        for item in node.contents {
            switch item {
            case .node(let child):
                render(child, depth: depth + 1, pretty: childrenPretty, insideDefinition: definition,
                       drawable: drawable && !definition && node.tag != "defs" && node.tag != "symbol"
                           && node.attributes["display"] != "none", into: &output)
            case .text(let text): output += Self.escape(text)
            }
        }
        if childrenPretty {
            output += "\n" + String(repeating: "  ", count: depth)
        }
        output += "</" + node.tag + ">"
    }

    private func safeGradientChain(from node: Node) -> Bool {
        var seen = Set<ObjectIdentifier>()
        var current = node
        while let href = current.attributes["href"] {
            guard seen.count < 16, seen.insert(ObjectIdentifier(current)).inserted,
                  let next = ids[String(href.dropFirst())], Self.gradients.contains(next.tag) else { return false }
            current = next
        }
        return true
    }

    private static func escape(_ text: String) -> String {
        text.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;").replacingOccurrences(of: "\"", with: "&quot;")
    }
}
