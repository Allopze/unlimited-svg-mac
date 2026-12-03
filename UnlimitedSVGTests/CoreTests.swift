import CoreGraphics
import CryptoKit
import Foundation
import Synchronization
import Testing
@testable import UnlimitedSVGCore

private func scratch() throws -> URL {
    let url = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

private let fixtures = [
    "config.json": Data(#"{"model_type":"deepseek_vl_v2","unlimited_svg_mlx":{"format_version":1,"precision":"q8"}}"#.utf8),
    "tokenizer.json": Data("{}".utf8),
    "model.safetensors.index.json": Data(#"{"weight_map":{"fixture":"model.safetensors"}}"#.utf8),
    "model.safetensors": Data(repeating: 65, count: 256),
    "LICENSE": Data("MIT fixture".utf8)
]

private func checkpoint(hfOnly: Bool = false) -> ModelEntry {
    let revision = String(repeating: "a", count: 40)
    let hf = ModelEntry.Revision(repo: "team/model", revision: revision)
    let ms = ModelEntry.Revision(repo: "team/model", revision: String(repeating: "b", count: 40))
    return ModelEntry(
        id: "q8", precision: "Q8", recommended: true, recommendedMemoryGiB: 16, directory: "fixture",
        sources: hfOnly ? ["huggingFace": hf] : ["huggingFace": hf, "modelScope": ms],
        files: fixtures.sorted(by: { $0.key < $1.key }).map {
            .init(name: $0.key, bytes: Int64($0.value.count),
                  sha256: SHA256.hash(data: $0.value).map { String(format: "%02x", $0) }.joined())
        }
    )
}

@Test func pinnedCatalog() throws {
    let root = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
    let data = try Data(contentsOf: root.appending(path: "UnlimitedSVG/Resources/Models.json"))
    let entries = try ModelEntry.catalog(data)
    #expect(entries.map(\.id) == ["q8", "bf16"])
    #expect(entries.first(where: \.recommended)?.bytes == 3_567_941_488)
    #expect(throws: ModelError.catalog) {
        try ModelEntry.catalog(Data(String(decoding: data, as: UTF8.self)
            .replacingOccurrences(of: "model-00001", with: "../model-00001").utf8))
    }
}

@Test func checksHashAndInvalidatesReceiptAfterChange() async throws {
    let root = try scratch()
    defer { try? FileManager.default.removeItem(at: root) }
    let store = ModelStore(data: root.appending(path: "Data"))
    let entry = checkpoint()
    let folder = root.appending(path: entry.directory)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
    for (name, data) in fixtures { try data.write(to: folder.appending(path: name)) }
    try await store.validate(entry, at: folder)
    #expect(await store.available(entry, in: root) == folder)
    let weights = folder.appending(path: "model.safetensors")
    try Data(repeating: 0, count: 256).write(to: weights, options: .atomic)
    await #expect(throws: ModelError.invalidFile("model.safetensors")) { try await store.validate(entry, at: folder) }
    try fixtures["model.safetensors"]!.write(to: weights, options: .atomic)
    #expect(await store.available(entry, in: root) == folder)
}

private final class SimulatedNetwork: URLProtocol, @unchecked Sendable {
    struct Request: Equatable, Sendable { let host: String; let name: String; let range: String? }
    struct Behavior: Sendable {
        var requests: [Request] = []
        var corrupt = false
        var offline = false
    }

    static let behavior = Mutex(Behavior())
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        let url = request.url!
        let name = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first {
            $0.name == "FilePath"
        }?.value ?? url.lastPathComponent
        let range = request.value(forHTTPHeaderField: "Range")
        let behavior = Self.behavior.withLock {
            $0.requests.append(.init(host: url.host!, name: name, range: range))
            return $0
        }
        guard !behavior.offline, url.host == "modelscope.cn", let data = fixtures[name] else {
            client?.urlProtocol(self, didFailWithError: URLError(.timedOut))
            return
        }
        let start = range.flatMap { Int($0.dropFirst(6).prefix(while: { $0 != "-" })) } ?? 0
        let end = range == "bytes=0-0" ? 0 : data.count - 1
        var headers = ["Content-Length": String(end - start + 1)]
        if range != nil { headers["Content-Range"] = "bytes \(start)-\(end)/\(data.count)" }
        let response = HTTPURLResponse(url: url, statusCode: range == nil ? 200 : 206,
                                       httpVersion: "HTTP/1.1", headerFields: headers)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        let bytes = behavior.corrupt && range != "bytes=0-0" ? Data(repeating: 0, count: end - start + 1) : data[start...end]
        client?.urlProtocol(self, didLoad: bytes)
        client?.urlProtocolDidFinishLoading(self)
    }
}

@Test func downloadFallbackResumeIntegrityAndOfflineReuse() async throws {
    let directory = try scratch()
    defer { try? FileManager.default.removeItem(at: directory) }
    let store = ModelStore(data: directory, downloader: ModelDownloader(protocols: [SimulatedNetwork.self]))
    let entry = checkpoint()
    let cache = store.downloads.appending(path: "q8/huggingFace-" + String(repeating: "a", count: 40))
    try FileManager.default.createDirectory(at: cache, withIntermediateDirectories: true)
    try Data(repeating: 0, count: 19).write(to: cache.appending(path: "model.safetensors.part"))
    let resumed = store.downloads.appending(path: "q8/modelScope-" + String(repeating: "b", count: 40))
    try FileManager.default.createDirectory(at: resumed, withIntermediateDirectories: true)
    try fixtures["model.safetensors"]!.prefix(32).write(to: resumed.appending(path: "model.safetensors.part"))
    SimulatedNetwork.behavior.withLock { $0 = .init() }
    let destination = try await store.install(entry, root: store.defaultModels, source: .auto) { _ in }
    let requests = SimulatedNetwork.behavior.withLock { $0.requests }
    #expect(requests.first == .init(host: "huggingface.co", name: "model.safetensors", range: "bytes=0-0"))
    #expect(requests.contains(.init(host: "modelscope.cn", name: "model.safetensors", range: "bytes=32-")))
    #expect(!requests.contains { $0.range == "bytes=19-" })
    #expect(try Data(contentsOf: destination.appending(path: "model.safetensors")) == fixtures["model.safetensors"])
    SimulatedNetwork.behavior.withLock { $0 = .init(offline: true) }
    #expect(try await store.install(entry, root: store.defaultModels, source: .auto) { _ in } == destination)
    #expect(SimulatedNetwork.behavior.withLock { $0.requests.isEmpty })
    try await store.removeDownloaded(entry, from: store.defaultModels)
    SimulatedNetwork.behavior.withLock { $0 = .init(corrupt: true) }
    await #expect(throws: ModelError.self) {
        _ = try await store.install(entry, root: store.defaultModels, source: .modelScope) { _ in }
    }
    #expect(await store.available(entry, in: store.defaultModels) == nil)
}

@Test func extractsAndSanitizesSVG() throws {
    let source = #"""
    ```svg
    <svg xmlns="http://www.w3.org/2000/svg" xmlns:xlink="http://www.w3.org/1999/xlink" onclick="run()">
      <path id="shape" d="M1 2L3 4"/><script>alert(1)</script>
      <image href="https://example.invalid/"/><style>@import url(file:///tmp/private);</style>
      <use xlink:href="#shape"/><use href="file:///tmp/private"/><use id="r" href="#r"/>
      <foreignObject><p>unsafe</p></foreignObject>
      <text>A &amp; B</text>
    </svg>
    ```
    """#
    let document = SVGDocument(raw: source)
    #expect(document.complete)
    let svg = try #require(document.preview)
    #expect(svg.contains("M1 2L3 4"))
    #expect(svg.contains(##"<use href="#shape"/>"##))
    #expect(svg.contains("A &amp; B"))
    for bad in ["script", "onclick", "file://", "example.invalid", "foreignObject", "@import", "#r"] {
        #expect(!svg.contains(bad))
    }
}

@Test func formatsSanitizedSVGWithoutTouchingText() throws {
    let raw = #"""
    <svg xmlns="http://www.w3.org/2000/svg" width="10" height="10"><g id="a"><path d="M1 2"/><text x="1" y="2">A &amp; B<tspan> C</tspan></text></g><rect width="2" height="2"/></svg>
    """#
    let document = SVGDocument(raw: raw)
    #expect(document.complete)
    let svg = try #require(document.preview)
    #expect(svg == """
    <svg height="10" viewBox="0 0 10.0 10.0" width="10" xmlns="http://www.w3.org/2000/svg">
      <g id="a">
        <path d="M1 2"/>
        <text x="1" y="2">A &amp; B<tspan> C</tspan></text>
      </g>
      <rect height="2" width="2"/>
    </svg>
    """)
    #expect(SVGDocument(raw: svg).complete)
}

@Test func preservesSafePartialAndRejectsXMLDeclarations() throws {
    let document = SVGDocument(raw: #"<svg><g><path d="M1 2"/><path d="#)
    #expect(!document.complete)
    let recovered = try #require(document.preview)
    #expect(recovered.contains("M1 2"))
    #expect(SVGDocument(raw: recovered).complete)
    #expect(SVGDocument(raw: #"<!DOCTYPE svg [<!ENTITY test SYSTEM "file:///etc/hosts">]><svg><text>&test;</text></svg>"#).preview == nil)
    #expect(SVGDocument(raw: "<svg/>").complete)
    #expect(!SVGDocument(raw: "<svg><g></svg>").complete)
}

@Test func detectsDrawingLoopsAndKeepsRepeatedGradientStops() {
    let path = ##"<path fill="#001122" d="M000 000 L000 000 C000 000 000 000 000 000Z"/>"##
    let repeated = String(repeating: path + "\n", count: 65)
    let prefix = "<svg><circle r=\"2\"/>\n"
    var guardrail = RepeatGuard()
    #expect(guardrail.feed(prefix + repeated) == nil)
    #expect(guardrail.feed(prefix + repeated + String(repeating: path + "\n", count: 6))?.rule == .lines)
    let stop = #"<stop offset="1%" stop-color="green" stop-opacity="1.0"/>"#
    let gradient = String(repeating: stop, count: 150)
    guardrail = RepeatGuard()
    #expect(guardrail.feed("<svg><linearGradient>" + gradient) == nil)
    #expect(guardrail.feed("<svg><linearGradient>" + gradient + gradient) == nil)
}

@Test func keepsVariedPathsAndDetectsSingleLineCounterLoop() {
    let varied = (0..<150).map { i in
        "<path fill=\"\(["red", "green", "blue", "silver", "lime"][i % 5])\" d=\"M\(i) \(i * i) \(["L1 8", "Q2 3 4 5", "H1 V2"][i % 3])Z\"/>"
    }.joined(separator: "\n")
    var guardrail = RepeatGuard()
    #expect(guardrail.feed("<svg>" + varied) == nil)
    #expect(guardrail.feed("<svg>" + varied + varied.prefix(800)) == nil)
    let loop = (2000..<2070).map { i in "<path transform=\"translate(\(i) 2048)\" fill=\"#fed123\" d=\"M234 958 L348 432Z\"/>" }
    guardrail = RepeatGuard()
    #expect(guardrail.feed("<svg>" + loop.prefix(54).joined()) == nil)
    #expect(guardrail.feed("<svg>" + loop.joined())?.rule == .numeric)
}

@Test func localizesTokenLoopsAndKeepsPositionedMotifs() {
    func detect(_ pieces: [String], ids: [Int]) -> Int? {
        var bytes: [UInt8] = []
        var ends = [0]
        for piece in pieces {
            bytes.append(contentsOf: piece.utf8)
            ends.append(bytes.count)
        }
        return GenerationLoop.start(tokens: ids, byteEnds: ends, bytes: bytes)
    }

    let prefix = ["<svg>", "<circle r='1'/>"]
    let path = ["<path d='", "M2 3", "L4 5", "Z'/>", "\n"]
    let pieces = prefix + Array(repeating: path, count: 22).flatMap { $0 }
    let ids = [101, 102] + Array(repeating: [1, 2, 3, 4, 5], count: 22).flatMap { $0 }
    #expect(detect(pieces, ids: ids) == 2)

    let varied = (0..<64).map { "<use href='#glyph' x='\($0)' y='12'/>" }
    #expect(detect(varied, ids: Array(varied.indices)) == nil)
    let same = (0..<64).map { i in
        i.isMultiple(of: 2) ? "<path fill='red' d='M1 2Z'/>" : "<path d='M1 2Z'  fill='red' />"
    }
    #expect(detect(same, ids: Array(same.indices)) == 0)
    let stoppedGradient = Array(repeating: "<stop offset='1' stop-color='blue'/>", count: 64)
    #expect(detect(stoppedGradient, ids: Array(repeating: 50, count: 64)) == nil)

    let commands = ["<svg><path d='M1 2"] + Array(repeating: " L1 2", count: 63)
    #expect(detect(commands, ids: [100] + Array(repeating: 55, count: 63)) == 1)
}

@Test func generationCheckpointRestoresSplitTagAndRetainsBestPartial() {
    var output = GenerationOutput()
    func append(_ bytes: String, token: Int) -> GenerationOutput.Decision {
        output.bytes.append(contentsOf: bytes.utf8)
        return output.record(token, adaptive: true, update: { _ in })
    }

    _ = append("<svg><path d='M1 2'/></sv", token: 10)
    _ = append("X discarded", token: 11)
    output.rewind(to: 1, exhausted: false, update: { _ in })
    #expect(output.tokens == [10])
    guard case .complete = append("g>", token: 12) else {
        Issue.record("The restored closing scanner missed an SVG close")
        return
    }
    #expect(output.finish(stopped: false).document.complete)
    output.rewind(to: 0, exhausted: true, update: { _ in })
    let result = output.finish(stopped: false)
    #expect(result.status == .repetition)
    #expect(result.document.preview?.contains("<path") == true)
    #expect(result.metrics.tokens == 3)
    #expect(result.metrics.recoveries == 1)
}

@Test func fullLogitSamplerAppliesNucleusPenaltyAndBranchExclusions() {
    let strategy = RecoverySampling(temperature: 0.4, topK: 3, topP: 0.4, penalty: 1.2, tokens: 10)
    let logits: [Float] = [9.5, 10, 9, 8, .nan]
    var seed: UInt64 = 17
    #expect(strategy.choose(logits, recent: [], excluding: [], seed: &seed) == 1)
    #expect(strategy.choose(logits, recent: [1], excluding: [], seed: &seed) == 0)
    #expect(strategy.choose(logits, recent: [1], excluding: [0], seed: &seed) == 2)
}

@Test func normalizesModelPaddingForImageComparison() throws {
    let landscape = try #require(InferenceEngine.normalizedInputBounds(pixelWidth: 78, pixelHeight: 58))
    let portrait = try #require(InferenceEngine.normalizedInputBounds(pixelWidth: 58, pixelHeight: 78))
    #expect(landscape == CGRect(x: 0, y: 262.0 / 2048, width: 1, height: 1523.0 / 2048))
    #expect(portrait == CGRect(x: 262.0 / 2048, y: 0, width: 1523.0 / 2048, height: 1))
    #expect(InferenceEngine.normalizedInputBounds(pixelWidth: 78, pixelHeight: 78) == CGRect(x: 0, y: 0, width: 1, height: 1))
}

@Test func composesDisjointEditableSVGWithGradientIDsAndTransform() throws {
    let base = SVGDocument(raw: #"<svg width="100" height="100" viewBox="10 20 100 100"><defs><linearGradient id="paint"><stop offset="0" stop-color="red"/></linearGradient></defs><rect x="10" y="20" width="100" height="100" fill="url(#paint)"/></svg>"#)
    let local = SVGDocument(raw: ##"<svg viewBox="30 40 20 20"><defs><linearGradient id="paint"><stop offset="0" stop-color="blue"/></linearGradient><linearGradient id="other" href="#paint"/><clipPath id="outside"><rect x="30" y="40" width="20" height="20"/></clipPath></defs><g clip-path="url(#outside)" opacity=".5"><rect width="20" height="20" transform="translate(30 40)" fill="url(#other)"/></g></svg>"##)
    let rect = CGRect(x: 25, y: 25, width: 50, height: 50)
    let merged = try #require(SVGComposition.replace(in: base, with: local,
                                                     viewport: CGRect(x: 0, y: 0, width: 100, height: 100),
                                                     crop: rect, patch: rect))
    let svg = try #require(merged.preview)
    #expect(svg.contains("href=\"#repair--local-paint\""))
    #expect(svg.contains("url(#repair--local-outside)"))
    #expect(svg.contains("url(#paint)"))
    #expect(!svg.contains("<image"))
    let raster = try #require(VisualRaster.render(merged, width: 100, height: 100))
    let outside = raster.color(at: 10 * 100 + 10)
    let inside = raster.color(at: 50 * 100 + 50)
    #expect(outside.x > 0.95 && outside.z < 0.05)
    #expect(inside.z > 0.95 && inside.x > 0.45 && inside.x < 0.55)
    #expect((122...135).contains(raster.rgba[(50 * 100 + 50) * 4 + 3]))
}

@Test func visualFeedbackAcceptsOnlyLocalizedImprovements() throws {
    let baseline = SVGDocument(raw: #"<svg viewBox="0 0 128 128"><rect width="128" height="128" fill="white"/></svg>"#)
    let target = SVGDocument(raw: #"<svg viewBox="0 0 128 128"><rect width="128" height="128" fill="white"/><rect x="49" y="49" width="30" height="30" fill="black"/></svg>"#)
    let reference = try #require(VisualRaster.render(target, width: 128, height: 128))
    let previous = try #require(VisualRaster.render(baseline, width: 128, height: 128))
    let before = try VisualQuality(reference: reference, output: previous)
    let full = CGRect(x: 0, y: 0, width: 128, height: 128)
    let region = try #require(before.regions(in: full).first)
    #expect(before.regions(in: full).count == 1)
    #expect(region.contains(CGRect(x: 49, y: 49, width: 30, height: 30)))
    let best = try VisualQuality(reference: reference, output: reference)
    #expect(best.improves(before, inside: region, before: previous, after: reference))
    #expect(!before.improves(best, inside: region, before: reference, after: previous))
}

@Test func refinementKeepsLastAcceptedResultAcrossRejectedCrops() throws {
    let edge = Canvas.edge
    let frame = CGRect(x: 0, y: 0, width: edge, height: edge)
    var pixels = [UInt8](repeating: 255, count: edge * edge * 3)
    for origin in [384, 1_344] {
        for row in origin..<(origin + 192) {
            let start = (row * edge + origin) * 3
            pixels.replaceSubrange(start..<(start + 192 * 3), with: repeatElement(0, count: 192 * 3))
        }
    }
    let prepared = Canvas.Prepared(pixels: pixels, content: frame)
    let base = SVGDocument(raw: #"<svg viewBox="0 0 2048 2048"><rect width="2048" height="2048" fill="white"/></svg>"#)
    let metrics = GenerationOutput().finish(stopped: false).metrics
    let result = Refinement.run(.init(status: .complete, document: base, metrics: metrics), prepared: prepared,
                               generate: { crop, _, _ in
        let origin = crop.midX < 1_000 ? 384 : 1_344
        let local = SVGDocument(raw: """
        <svg viewBox="\(crop.minX) \(crop.minY) \(crop.width) \(crop.height)">
          <rect x="\(crop.minX)" y="\(crop.minY)" width="\(crop.width)" height="\(crop.height)" fill="white"/>
          <rect x="\(origin)" y="\(origin)" width="192" height="192" fill="\(origin == 384 ? "black" : "white")"/>
        </svg>
        """)
        return .init(status: .complete, document: local, metrics: metrics)
    }, update: { _ in })
    #expect(result.status == .complete)
    #expect(result.metrics.refinementAttempts == 2)
    #expect(result.metrics.refinements == 1)
    #expect(result.document.source != base.source)
}
