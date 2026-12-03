import Foundation
import CoreGraphics

enum SVGComposition {
    static func aspect(of document: SVGDocument) -> Double? {
        guard let root = root(of: document) else { return nil }
        func length(_ name: String) -> Double? {
            let raw = root.attribute(forName: name)?.stringValue ?? ""
            let number = Double(raw.hasSuffix("px") ? String(raw.dropLast(2)) : raw)
            return number.flatMap { $0 > 0 && $0.isFinite ? $0 : nil }
        }
        if let width = length("width"), let height = length("height") { return width / height }
        guard let values = root.attribute(forName: "viewBox")?.stringValue?
            .split(whereSeparator: { $0.isWhitespace || $0 == "," }).compactMap({ Double($0) }),
              values.count == 4, values.allSatisfy(\.isFinite), values[2] > 0, values[3] > 0 else { return nil }
        return values[2] / values[3]
    }

    static func rasterSource(_ document: SVGDocument, width: Int, height: Int) -> String? {
        guard let root = root(of: document) else { return nil }
        set("width", String(width), on: root)
        set("height", String(height), on: root)
        return root.xmlString
    }

    static func replace(
        in baseline: SVGDocument, with local: SVGDocument,
        viewport: CGRect, crop: CGRect, patch: CGRect
    ) -> SVGDocument? {
        guard baseline.complete, local.complete, let base = root(of: baseline), let repair = root(of: local),
              viewport.contains(patch), crop.contains(patch), !patch.isEmpty else { return nil }
        var ids = Set<String>()
        for node in elements(base) {
            if let id = node.attribute(forName: "id")?.stringValue, !ids.insert(id).inserted { return nil }
        }
        var prefix = "repair-"
        let baseSource = base.xmlString
        while baseSource.contains(prefix) { prefix += "r" }
        guard renameIDs(in: repair, prefix: prefix + "-local-") else { return nil }
        let frame = CGRect(origin: .zero, size: viewport.size)
        let hole = patch.offsetBy(dx: -viewport.minX, dy: -viewport.minY)
        position(base, in: frame)
        position(repair, in: crop.offsetBy(dx: -viewport.minX, dy: -viewport.minY))
        let top = CGRect(x: 0, y: 0, width: frame.width, height: hole.minY)
        let bottom = CGRect(x: 0, y: hole.maxY, width: frame.width, height: frame.height - hole.maxY)
        let left = CGRect(x: 0, y: hole.minY, width: hole.minX, height: hole.height)
        let right = CGRect(x: hole.maxX, y: hole.minY, width: frame.width - hole.maxX, height: hole.height)

        let output = XMLElement(name: "svg")
        output.addNamespace(XMLNode.namespace(withName: "", stringValue: "http://www.w3.org/2000/svg") as! XMLNode)
        set("viewBox", "0 0 \(frame.width) \(frame.height)", on: output)
        set("width", "\(frame.width)", on: output)
        set("height", "\(frame.height)", on: output)
        let defs = XMLElement(name: "defs")
        defs.addChild(clip(prefix + "outside", to: [top, bottom, left, right]))
        defs.addChild(clip(prefix + "inside", to: [hole]))
        output.addChild(defs)
        output.addChild(group(base, clippedTo: prefix + "outside"))
        output.addChild(group(repair, clippedTo: prefix + "inside"))
        let merged = SVGDocument(raw: output.xmlString)
        return merged.complete ? merged : nil
    }

    private static func root(of document: SVGDocument) -> XMLElement? {
        guard let source = document.preview,
              let xml = try? XMLDocument(xmlString: source, options: [.nodeLoadExternalEntitiesNever]),
              let root = xml.rootElement() else { return nil }
        root.detach()
        return root
    }

    private static func set(_ name: String, _ value: String, on node: XMLElement) {
        node.removeAttribute(forName: name)
        node.addAttribute(XMLNode.attribute(withName: name, stringValue: value) as! XMLNode)
    }

    private static func position(_ node: XMLElement, in rect: CGRect) {
        set("x", "\(rect.minX)", on: node)
        set("y", "\(rect.minY)", on: node)
        set("width", "\(rect.width)", on: node)
        set("height", "\(rect.height)", on: node)
        set("overflow", "hidden", on: node)
    }

    private static func clip(_ id: String, to rectangles: [CGRect]) -> XMLElement {
        let clip = XMLElement(name: "clipPath")
        set("id", id, on: clip)
        set("clipPathUnits", "userSpaceOnUse", on: clip)
        for rect in rectangles where !rect.isEmpty {
            let node = XMLElement(name: "rect")
            position(node, in: rect)
            node.removeAttribute(forName: "overflow")
            clip.addChild(node)
        }
        return clip
    }

    private static func group(_ svg: XMLElement, clippedTo id: String) -> XMLElement {
        let group = XMLElement(name: "g")
        set("clip-path", "url(#\(id))", on: group)
        group.addChild(svg)
        return group
    }

    private static func elements(_ root: XMLElement) -> [XMLElement] {
        [root] + (root.children ?? []).compactMap { $0 as? XMLElement }.flatMap(elements)
    }

    private static func renameIDs(in root: XMLElement, prefix: String) -> Bool {
        let nodes = elements(root)
        var ids: [String: String] = [:]
        for node in nodes {
            guard let id = node.attribute(forName: "id")?.stringValue else { continue }
            guard ids[id] == nil else { return false }
            ids[id] = prefix + id
            set("id", prefix + id, on: node)
        }
        for node in nodes {
            for attribute in node.attributes ?? [] {
                guard let name = attribute.name, let value = attribute.stringValue else { continue }
                if name == "href", value.hasPrefix("#") {
                    guard let id = ids[String(value.dropFirst())] else { return false }
                    set(name, "#" + id, on: node)
                } else if let match = value.wholeMatch(of: /url\(\s*#([^\s)]+)\s*\)/) {
                    guard let id = ids[String(match.1)] else { return false }
                    set(name, "url(#\(id))", on: node)
                }
            }
        }
        return true
    }
}
