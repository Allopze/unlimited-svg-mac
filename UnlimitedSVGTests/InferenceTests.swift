import CoreGraphics
import CryptoKit
import Foundation
import ImageIO
import Metal
import MLX
import Synchronization
import Testing
import UniformTypeIdentifiers
@testable import UnlimitedSVGCore

#if SWIFT_PACKAGE
private let fixtures = Bundle.module.resourceURL!.appending(path: "Fixtures")
#else
private final class FixtureBundle: NSObject {}
private let fixtures = Bundle(for: FixtureBundle.self).resourceURL!.appending(path: "Fixtures")
#endif

private let environment = ProcessInfo.processInfo.environment
private let q8Model = environment["UNLIMITEDSVG_TEST_Q8"].map { URL(filePath: $0) }
private let bf16Model = environment["UNLIMITEDSVG_TEST_BF16"].map { URL(filePath: $0) }
private let references = environment["UNLIMITEDSVG_TEST_REFERENCES"].map { URL(filePath: $0) }
private let catalogURL = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
    .appending(path: "UnlimitedSVG/Resources/Models.json")

@Test func validatesNativeSchema() {
    let schema = Checkpoint.schema(.q8)
    let bf16 = Checkpoint.schema(.bf16)
    #expect(bf16.count == 631)
    #expect(bf16["language_model.model.layers.11.mlp.switch_mlp.down_proj.weight"] == TensorSpec(dtype: "BF16", shape: [64, 1280, 896]))
    #expect(schema.count == 1159)
    let attention = "language_model.model.layers.11.self_attn"
    #expect(schema[attention + ".k_proj.weight"] == TensorSpec(dtype: "U32", shape: [1280, 320]))
    #expect(schema[attention + ".v_proj.scales"] == TensorSpec(dtype: "BF16", shape: [1280, 20]))
    let experts = "language_model.model.layers.11.mlp.switch_mlp"
    #expect(schema[experts + ".down_proj.weight"] == TensorSpec(dtype: "U32", shape: [64, 1280, 224]))
    #expect(schema[experts + ".up_proj.biases"] == TensorSpec(dtype: "BF16", shape: [64, 896, 20]))
}

@Test func rejectsInvalidSafetensorsRanges() throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let file = folder.appendingPathComponent("test.safetensors")
    func write(_ header: String, bytes: Int) throws {
        var length = UInt64(header.utf8.count).littleEndian
        var contents = withUnsafeBytes(of: &length) { Data($0) }
        contents.append(contentsOf: header.utf8)
        contents.append(Data(repeating: 0, count: bytes))
        try contents.write(to: file)
    }
    let valid = #"{"x":{"dtype":"BF16","shape":[2],"data_offsets":[0,4]}}"#
    try write(valid, bytes: 4)
    let (headers, _) = try Checkpoint.readShard(file)
    #expect(headers["x"]?.spec == TensorSpec(dtype: "BF16", shape: [2]))
    try write(valid, bytes: 3)
    #expect(throws: NativeInferenceError.self) { try Checkpoint.readShard(file) }
    try write(#"{"x":{"dtype":"U32","shape":[1],"data_offsets":[4,8]}}"#, bytes: 8)
    #expect(throws: NativeInferenceError.self) { try Checkpoint.readShard(file) }
}

@Test func rgbCanvasMatchesReference() throws {
    let canvas = try Canvas.pixels(from: Data(contentsOf: fixtures.appendingPathComponent("mountains.png")))
    #expect(canvas.count == 2048 * 2048 * 3)
    #expect(checksum(canvas) == "3368800da3fbc2208f852419efd6cde981096e1054d9cad4f028ba5622d3d326")
}

@Test func padsAndOrientsImages() throws {
    let alpha = try Canvas.pixels(from: Data(contentsOf: fixtures.appendingPathComponent("transparent.png")))
    let exif = try Canvas.pixels(from: Data(contentsOf: fixtures.appendingPathComponent("oriented.jpg")))
    func pixel(_ values: [UInt8], _ x: Int, _ y: Int) -> [UInt8] {
        let i = (y * 2048 + x) * 3
        return Array(values[i..<(i + 3)])
    }
    #expect(pixel(alpha, 1024, 0) == [127, 127, 127])
    #expect(pixel(alpha, 0, 1024) != [127, 127, 127])
    #expect(pixel(exif, 0, 1024) == [127, 127, 127])
    #expect(pixel(exif, 1024, 0) != [127, 127, 127])
    #expect(checksum(alpha) == "ab481903a3a0ed502a6a4163bc5b1c8602329fd8bc41835175d6763dd3aeaded")
}

private func checksum(_ bytes: [UInt8]) -> String {
    SHA256.hash(data: Data(bytes)).map { String(format: "%02x", $0) }.joined()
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

@Test(.enabled(if: ProcessInfo.processInfo.environment["UNLIMITEDSVG_TEST_FALLBACK"] == "1"))
func liveFallbackInstallsFromVerifiedCache() async throws {
    let root = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
    let catalog = try ModelEntry.catalog(Data(contentsOf: root.appending(path: "UnlimitedSVG/Resources/Models.json")))
    let recommendation = catalog.first(where: \.recommended)
    let entry = try #require(recommendation)
    let model = try #require(q8Model)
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

@Test func closingTagAcrossTokens() {
    var tag = ClosingTag()
    for (chunk, expected) in [("<svg></s", false), ("vg \n", false), (">", true),
                              ("</svgExtra>", false), ("</svg>", true)] {
        let found = tag.feed(Array(chunk.utf8)[...])
        #expect(found == expected)
    }
}

@Test func rejectsInvalidImageAndFitsExtremeAspectRatio() throws {
    #expect(throws: InferenceError.self) { try Canvas.pixels(from: Data([0, 1, 2])) }
    let width = 8192
    let height = 2
    let context = try #require(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                         bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
                                         bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
    context.setFillColor(red: 1, green: 1, blue: 1, alpha: 1)
    context.fill(CGRect(x: 0, y: 0, width: width, height: height))
    let data = NSMutableData()
    let image = try #require(context.makeImage())
    let destination = try #require(CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil))
    CGImageDestinationAddImage(destination, image, nil)
    #expect(CGImageDestinationFinalize(destination))
    let rgb = try Canvas.pixels(from: data as Data)
    #expect(rgb.count == 2048 * 2048 * 3)
    #expect(rgb.prefix(1024 * 2048 * 3).allSatisfy { $0 == 127 })
    #expect(rgb[(1024 * 2048 * 3)..<(1025 * 2048 * 3)].allSatisfy { $0 == 255 })
}

@Test(.enabled(if: MTLCreateSystemDefaultDevice() != nil, "The MLX allocator needs a Metal device"))
func kvCachePreservesPositionsToContextLimit() {
    Device.withDefaultDevice(.cpu) {
        var cache = KVCache()
        var offset = 0
        for size in [1060, 2048, 8192, 12_000, 9467, 1] {
            let marker = Int32(offset)
            let key = Tensor(Array(repeating: marker, count: size), [1, 1, size, 1])
            let value = Tensor(Array(repeating: -marker, count: size), [1, 1, size, 1])
            let (keys, values) = cache.append(key, value, at: offset)
            #expect(keys.dim(2) == offset + size)
            #expect(keys.slice(2, 0..<1).int == 0)
            #expect(keys.slice(2, offset..<(offset + 1)).int == offset)
            #expect(values.slice(2, offset..<(offset + 1)).int == -offset)
            offset += size
        }
        #expect(offset == ModelConfiguration.context)
    }
}

@Suite(.serialized)
struct RealInferenceTests {
    private struct Reference: Decodable {
        let ids: [Int]
        let raw: String

        init(fixture: String) throws {
            self = try JSONDecoder().decode(Self.self, from: Data(contentsOf: fixtures.appending(path: fixture)))
        }
    }

    @Test(.enabled(if: q8Model != nil || bf16Model != nil))
    func checkpointTokenizerAndGeneration() async throws {
        let image = try Data(contentsOf: fixtures.appending(path: "mountains.png"))
        let entries = try ModelEntry.catalog(Data(contentsOf: catalogURL))
        let scratch = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: scratch) }
        let store = ModelStore(data: scratch)
        for (id, folder) in [("q8", q8Model), ("bf16", bf16Model)] {
            guard let folder else { continue }
            let entry = try #require(entries.first { $0.id == id })
            try await store.validate(entry, at: folder)
            try autoreleasepool {
                let start = ProcessInfo.processInfo.systemUptime
                let inventory = try Checkpoint.inspect(folder)
                #expect(inventory.precision.rawValue == id)
                #expect(inventory.assignments.count == (id == "q8" ? 7 : 14))
                #expect(inventory.specs.count == (id == "q8" ? 1159 : 631))
                try checkTokenizer(folder)
                let model = try SVGModel(folder, inventory: inventory)
                print("\(id) loadSeconds=\(ProcessInfo.processInfo.systemUptime - start) activeBytes=\(Memory.activeMemory)")

                let expected = try Reference(fixture: "\(id)-mountains.json")
                let trace = try references.map {
                    try MLX.loadArrays(url: $0.appending(path: "\(id)/ref.safetensors"))
                }

                for screened in [true, false] {
                    var ids: [Int] = []
                    let result = try model.generate(
                        image: image, useScreenedHead: screened,
                        observeStage: trace.flatMap { trace in
                            screened ? nil : { key, output in
                                let expected = try #require(trace[key])
                                #expect(expected.shape == output.shape)
                                let difference = output.value.asType(.float32) - expected.asType(.float32)
                                let maxError = abs(difference).max().item(Float.self)
                                let relative = (norm(difference.flattened()) / norm(expected.asType(.float32).flattened()))
                                    .item(Float.self)
                                print("\(id) \(key) maxError=\(maxError) relativeL2=\(relative)")
                                #expect(relative <= 0.005)
                                if key == "logits" {
                                    #expect(expected.argMax().item(Int.self) == output.argmax().int)
                                }
                            }
                        },
                        observeToken: { ids.append($0) }, update: { _ in }
                    )
                    #expect(result.status == .complete)
                    #expect(ids == expected.ids)
                    #expect(result.document.source == expected.raw)
                    print("\(id) screened=\(screened) \(result.metrics)")
                }

                if id == "q8" {
                    let sample = try Data(contentsOf: fixtures.appending(path: "anionex-sample.png"))
                    let reference = try Reference(fixture: "q8-anionex-sample.json")
                    var ids: [Int] = []
                    let result = try model.generate(image: sample, observeToken: { ids.append($0) }, update: { _ in })
                    #expect(result.status == .complete)
                    #expect(ids == reference.ids)
                    #expect(result.document.source == reference.raw)
                }
            }
            Memory.clearCache()
            print("\(id) after unload activeBytes=\(Memory.activeMemory) cacheBytes=\(Memory.cacheMemory)")
        }
    }

    @Test(.enabled(if: q8Model != nil))
    func cancellationRecoverySwitchAndUnload() async throws {
        let q8 = try #require(q8Model)
        let image = try Data(contentsOf: fixtures.appending(path: "mountains.png"))
        let engine = InferenceEngine()
        let events = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let task = Task {
            defer { events.continuation.finish() }
            return try await engine.generate(model: q8, precision: "q8", image: image) {
                if case .streaming = $0 { events.continuation.yield(()) }
            }
        }
        var stream = events.stream.makeAsyncIterator()
        if await stream.next() != nil {
            await engine.unload(onlyIfIdle: true)
            await #expect(throws: InferenceError.busy) {
                try await engine.generate(model: q8, precision: "q8", image: image) { _ in }
            }
            task.cancel()
        }
        let stopped = try await task.value
        #expect(stopped.status == .stopped)
        #expect(stopped.metrics.tokens > 0)
        #expect(!stopped.document.source.isEmpty)

        let badFolder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        await #expect(throws: InferenceError.invalidCheckpoint) {
            try await engine.generate(model: badFolder, precision: "q8", image: image) { _ in }
        }
        let restart = try await engine.generate(model: q8, precision: "q8", image: image) { _ in }
        #expect(restart.status == .complete)
        await #expect(throws: InferenceError.invalidImage) {
            try await engine.generate(model: q8, precision: "q8", image: Data()) { _ in }
        }

        let next = bf16Model ?? q8
        let precision = bf16Model == nil ? "q8" : "bf16"
        let switched = try await engine.generate(model: next, precision: precision, image: image) { _ in }
        #expect(switched.status == .complete)
        let encoding = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let interrupted = Task {
            defer { encoding.continuation.finish() }
            return try await engine.generate(model: next, precision: precision, image: image) {
                if case .encoding = $0 { encoding.continuation.yield(()) }
            }
        }
        for await _ in encoding.stream {
            await engine.unload()
            break
        }
        let unloaded = try await interrupted.value
        #expect(unloaded.status == .stopped)
        #expect(Memory.cacheMemory == 0)
        let loaded = Mutex(false)
        let reloaded = try await engine.generate(model: q8, precision: "q8", image: image) {
            if case .loaded = $0 { loaded.withLock { $0 = true } }
        }
        #expect(reloaded.status == .complete)
        #expect(loaded.withLock { $0 })
        await engine.unload()
    }

    private func checkTokenizer(_ folder: URL) throws {
        struct Example: Decodable {
            let text: String
            let bos: Bool
            let ids: [Int32]
            let decoded: String
            let includingSpecial: String
        }
        let url = fixtures.appending(path: "tokenizer-parity.json")
        let examples = try JSONDecoder().decode([Example].self, from: Data(contentsOf: url))
        let tokenizer = try SVGTokenizer(folder: folder)
        for example in examples {
            let ids = example.ids.map(Int.init)
            #expect(try tokenizer.encode(example.text, withBOS: example.bos) == example.ids)
            #expect(tokenizer.decode(ids) == example.decoded)
            #expect(tokenizer.decode(ids, skipSpecial: false) == example.includingSpecial)
        }
    }
}
