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
