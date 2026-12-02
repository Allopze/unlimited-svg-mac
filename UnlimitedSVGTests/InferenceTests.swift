import Foundation
import Synchronization
import Testing
@testable import UnlimitedSVGCore

@Test func cancelsGenerationAndRestartsWhenModelChanges() async throws {
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let bin = root.appending(path: "bin")
    try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
    let fake = bin.appending(path: "python3.12")
    let code = #"""
    #!/bin/sh
    while IFS= read -r command; do
      case "$command" in
        *'"cancel"'*) printf '%s\n' '{"kind":"finished","raw":"<svg><path d=\"M0 0\"/>","tokens":20}' ;;
        *'"bf16"'*)
          printf '%s\n' '{"kind":"loaded","loadSeconds":2}'
          printf '%s\n' '{"kind":"finished","raw":"<svg><circle r=\"2\"/></svg>","tokens":26}' ;;
        *'"run"'*) printf '%s\n' '{"kind":"progress","raw":"<svg>","tokens":5}' ;;
      esac
    done
    """#
    try Data(code.utf8).write(to: fake)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fake.path)
    let engine = InferenceEngine(runtime: root, script: fake)
    let started = AsyncStream<Void>.makeStream()
    let first = Task {
        try await engine.generate(model: root.appending(path: "q8"), precision: "q8", image: root) {
            if case .streaming = $0 { started.continuation.yield(()); started.continuation.finish() }
        }
    }
    for await _ in started.stream { await engine.cancel() }
    let stopped = try await first.value
    #expect(stopped.status == .stopped)
    #expect(stopped.document.preview?.contains("M0 0") == true)
    let second = try await engine.generate(model: root.appending(path: "bf16"), precision: "bf16", image: root) { _ in }
    #expect(second.status == .complete)
    #expect(second.document.preview?.contains("circle") == true)
    await engine.unload()
}

private let realApp = ProcessInfo.processInfo.environment["UNLIMITEDSVG_TEST_APP"]
private let realModel = ProcessInfo.processInfo.environment["UNLIMITEDSVG_TEST_MODEL"]
private let realImage = ProcessInfo.processInfo.environment["UNLIMITEDSVG_TEST_IMAGE"]

@Test(.enabled(if: realApp != nil && realModel != nil && realImage != nil))
func realModelConversion() async throws {
    let resources = URL(filePath: try #require(realApp)).appending(path: "Contents/Resources")
    let model = URL(filePath: try #require(realModel))
    let image = URL(filePath: try #require(realImage))
    let catalog = try ModelEntry.catalog(Data(contentsOf: resources.appending(path: "Models.json")))
    let entry = try #require(catalog.first { $0.directory == model.lastPathComponent })
    let scratch = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: scratch) }
    try await ModelStore(data: scratch).validate(entry, at: model)
    let load = Mutex<Double?>(nil)
    let engine = InferenceEngine(runtime: resources.appending(path: "Runtime"), script: resources.appending(path: "worker.py"))
    let result = try await engine.generate(model: model, precision: entry.id, image: image) {
        if case .loaded(let seconds) = $0 { load.withLock { $0 = seconds } }
    }
    #expect(result.status == .complete)
    #expect(result.metrics.tokens > 0)
    let svg = try #require(result.document.preview)
    #expect(SVGDocument(raw: svg).complete)
    if let output = ProcessInfo.processInfo.environment["UNLIMITEDSVG_TEST_OUTPUT"] {
        try Data(svg.utf8).write(to: URL(filePath: output), options: .atomic)
    }
    print("precision=\(entry.id) load=\(load.withLock { $0 } ?? 0) tokens=\(result.metrics.tokens) first=\(result.metrics.firstToken ?? 0) elapsed=\(result.metrics.elapsed) tps=\(result.metrics.tps) peak=\(result.metrics.peakBytes ?? 0) rss=\(result.metrics.rssBytes ?? 0)")
    await engine.unload()
}

@Test(.enabled(if: ProcessInfo.processInfo.environment["UNLIMITEDSVG_TEST_NETWORK"] == "1"))
func liveWeightProbes() async throws {
    let root = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
    let entries = try ModelEntry.catalog(Data(contentsOf: root.appending(path: "UnlimitedSVG/Resources/Models.json")))
    await withTaskGroup(of: Void.self) { group in
        for entry in entries {
            for source in [DownloadSource.huggingFace, .modelScope] {
                guard let revision = entry.sources[source.rawValue] else { continue }
                group.addTask {
                    do {
                        try await ModelDownloader().probe(source: source, revision: revision, files: entry.files)
                        print("\(entry.id) \(source.label): weight range confirmed")
                    } catch {
                        print("\(entry.id) \(source.label): \(error)")
                        if source == .modelScope { Issue.record(error) }
                    }
                }
            }
        }
    }
}

@Test(.enabled(if: ProcessInfo.processInfo.environment["UNLIMITEDSVG_TEST_CANCEL"] == "1"))
func realGenerationCancellation() async throws {
    let resources = URL(filePath: try #require(realApp)).appending(path: "Contents/Resources")
    let model = URL(filePath: try #require(realModel))
    let image = URL(filePath: try #require(realImage))
    let engine = InferenceEngine(runtime: resources.appending(path: "Runtime"), script: resources.appending(path: "worker.py"))
    let events = AsyncStream<Void>.makeStream()
    let task = Task {
        defer { events.continuation.finish() }
        return try await engine.generate(model: model, precision: "q8", image: image) {
            if case .streaming = $0 { events.continuation.yield(()); events.continuation.finish() }
        }
    }
    for await _ in events.stream { await engine.cancel() }
    let result = try await task.value
    #expect(result.status == .stopped)
    #expect(result.metrics.tokens > 0)
    let next = try await engine.generate(model: model, precision: "q8", image: image) { _ in }
    #expect(next.status == .complete)
    await engine.unload()
}

@Test(.enabled(if: ProcessInfo.processInfo.environment["UNLIMITEDSVG_TEST_FALLBACK"] == "1"))
func liveFallbackInstallsFromVerifiedCache() async throws {
    let root = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
    let catalog = try ModelEntry.catalog(Data(contentsOf: root.appending(path: "UnlimitedSVG/Resources/Models.json")))
    let recommendation = catalog.first(where: \.recommended)
    let entry = try #require(recommendation)
    let model = URL(filePath: try #require(realModel))
    let data = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: data) }
    let store = ModelStore(data: data)
    let cache = store.downloads.appending(path: "\(entry.id)/Verified")
    try FileManager.default.createDirectory(at: cache, withIntermediateDirectories: true)
    // Populate completed shards with the locally verified model; fetch one real file.
    for file in entry.files where file.name != "config.json" {
        try FileManager.default.copyItem(at: model.appending(path: file.name), to: cache.appending(path: file.name))
    }
    let sources = Mutex<[DownloadSource]>([])
    let installed = try await store.install(entry, root: store.defaultModels, source: .auto) {
        progress in sources.withLock { if $0.last != progress.source { $0.append(progress.source) } }
    }
    try await store.validate(entry, at: installed)
    #expect(sources.withLock { $0.first } == .huggingFace)
    print("Selected source chain: \(sources.withLock { $0.map(\.label).joined(separator: " → ") })")
}
