import Foundation
import Metal
import MLX
import OSLog

public struct InferenceMetrics: Sendable {
    public let tokens: Int
    public let elapsed: Double
    public let tps: Double
    public let firstToken: Double?
    public let peakBytes: Int64?
    public let rssBytes: Int64?
}

public enum InferenceUpdate: Sendable {
    case loading, loaded(Double), encoding, streaming(String, InferenceMetrics, SVGDocument?)
}

public struct InferenceResult: Sendable {
    public enum Status: Sendable { case complete, incomplete, repetition, stopped }
    public let status: Status
    public let document: SVGDocument
    public let metrics: InferenceMetrics
}

public enum InferenceError: Error, Equatable {
    case unavailable, busy, invalidCheckpoint, invalidImage, insufficientMemory, backend
}

public actor InferenceEngine {
    private let executor: ModelExecutor
    private var generation: Task<InferenceResult, any Error>?
    private var unloading: Task<Void, Never>?

    public init() { executor = ModelExecutor() }

    public func generate(
        model folder: URL, precision: String, image: Data,
        update: @escaping @Sendable (InferenceUpdate) -> Void
    ) async throws -> InferenceResult {
        guard generation == nil, unloading == nil else { throw InferenceError.busy }
        let task = Task {
            try await executor.generate(folder: folder, precision: precision, image: image, update: update)
        }
        generation = task
        defer { generation = nil }
        return try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            task.cancel()
        }
    }

    public func cancel() { generation?.cancel() }

    public func unload(onlyIfIdle: Bool = false) async {
        // An expired idle timer may arrive after the next generation has started.
        if onlyIfIdle, generation != nil || Task.isCancelled { return }
        if let unloading {
            await unloading.value
            return
        }
        // Queue disposal behind the operation and deny new generations until it finishes.
        let active = generation
        active?.cancel()
        let task = Task {
            if let active { _ = await active.result }
            await executor.unload()
        }
        unloading = task
        await task.value
        unloading = nil
    }
}

private actor ModelExecutor {
    private static let log = Logger(subsystem: "com.chenlongapps.unlimitedsvg", category: "Inference")
    private let queue = DispatchSerialQueue(label: "com.chenlongapps.unlimitedsvg.inference", qos: .userInitiated)

    nonisolated var unownedExecutor: UnownedSerialExecutor { queue.asUnownedSerialExecutor() }

    private var model: SVGModel?
    private var key: ModelKey?

    private struct ModelKey: Equatable {
        let folder: URL
        let precision: String
    }

    func generate(
        folder: URL, precision: String, image: Data,
        update: @Sendable (InferenceUpdate) -> Void
    ) throws -> InferenceResult {
        do {
            return try autoreleasepool {
                try Task.checkCancellation()
                guard let device = MTLCreateSystemDefaultDevice() else { throw InferenceError.unavailable }
                try MLX.withError {
                    guard Device.defaultDevice().deviceType == .gpu else { throw InferenceError.unavailable }
                }
                let requested = ModelKey(folder: folder.standardizedFileURL, precision: precision)
                if key != requested {
                    unload()
                    update(.loading)
                    let start = ProcessInfo.processInfo.systemUptime
                    let inventory: Checkpoint.Inventory
                    do {
                        inventory = try Checkpoint.inspect(folder)
                    } catch is CancellationError {
                        throw CancellationError()
                    } catch {
                        throw InferenceError.invalidCheckpoint
                    }
                    guard inventory.precision.rawValue == precision else { throw InferenceError.invalidCheckpoint }
                    // Reserve room for encoder activations and the initial KV cache.
                    guard inventory.bytes + 1_200_000_000 <= device.recommendedMaxWorkingSetSize else {
                        throw InferenceError.insufficientMemory
                    }
                    model = try SVGModel(folder, inventory: inventory)
                    key = requested
                    update(.loaded(ProcessInfo.processInfo.systemUptime - start))
                }
                guard let model else { throw InferenceError.unavailable }
                update(.encoding)
                return try model.generate(image: image, update: update)
            }
        } catch is CancellationError {
            return GenerationOutput().finish(stopped: true)
        } catch InferenceError.invalidImage {
            throw InferenceError.invalidImage
        } catch MLXError.caught(let message) {
            unload()
            Self.log.error("\(message, privacy: .private)")
            if message.contains("[metal::malloc]") || message.contains("[malloc] Unable to allocate") {
                throw InferenceError.insufficientMemory
            }
            throw InferenceError.backend
        } catch {
            unload()
            throw error
        }
    }

    func unload() {
        guard model != nil else { return }
        model = nil
        key = nil
        Memory.clearCache()
    }
}
