import CoreGraphics
import CryptoKit
import Darwin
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
    public let loops: Int
    public let recoveries: Int
    public let similarity: Double?
    public let refinementAttempts: Int
    public let refinements: Int
    public let tokenBudget: Int?
    public let resumedFromTokens: Int
    public let usedVisualCache: Bool
    public let kvCacheBytes: Int64?
    public let elementCount: Int
    public let drawingCount: Int

    public init(
        tokens: Int,
        elapsed: Double,
        tps: Double,
        firstToken: Double?,
        peakBytes: Int64?,
        rssBytes: Int64?,
        loops: Int,
        recoveries: Int,
        similarity: Double?,
        refinementAttempts: Int,
        refinements: Int,
        tokenBudget: Int? = nil,
        resumedFromTokens: Int = 0,
        usedVisualCache: Bool = false,
        kvCacheBytes: Int64? = nil,
        elementCount: Int = 0,
        drawingCount: Int = 0
    ) {
        self.tokens = tokens
        self.elapsed = elapsed
        self.tps = tps
        self.firstToken = firstToken
        self.peakBytes = peakBytes
        self.rssBytes = rssBytes
        self.loops = loops
        self.recoveries = recoveries
        self.similarity = similarity
        self.refinementAttempts = refinementAttempts
        self.refinements = refinements
        self.tokenBudget = tokenBudget
        self.resumedFromTokens = resumedFromTokens
        self.usedVisualCache = usedVisualCache
        self.kvCacheBytes = kvCacheBytes
        self.elementCount = elementCount
        self.drawingCount = drawingCount
    }

    static var processPeakRSS: Int64? {
        var usage = rusage()
        return getrusage(RUSAGE_SELF, &usage) == 0 ? Int64(usage.ru_maxrss) : nil
    }
}

public enum GenerationMode: String, CaseIterable, Sendable {
    case fast, adaptive, refine
}

public enum InferencePhase: Sendable {
    case generating, recovering, evaluating, refining, merging
}

public enum InferenceUpdate: Sendable {
    case loading, loaded(Double), encoding, streaming(String, InferenceMetrics, SVGDocument?)
    case phase(InferencePhase)
}

public struct InferenceResult: Sendable {
    public enum Status: Sendable { case complete, incomplete, repetition, stopped, tokenLimitReached }
    public let status: Status
    public let document: SVGDocument
    public let metrics: InferenceMetrics
}

public enum InferenceError: Error, Equatable, Sendable {
    case unavailable, busy, invalidCheckpoint, invalidImage, insufficientMemory, backend
}

public actor InferenceEngine {
    private let executor: ModelExecutor
    private var generation: Task<InferenceResult, any Error>?
    private var unloading: Task<Void, Never>?
    private var preparedCache: (digest: Data, alphaBackground: RGBColor, prepared: Canvas.Prepared)?
    private var cacheEpoch: UInt64 = 0

    public init() { executor = ModelExecutor() }

    /// The input image's rectangle in the square model canvas, in top-left coordinates from 0 to 1.
    public static func normalizedInputBounds(pixelWidth: Int, pixelHeight: Int) -> CGRect? {
        guard pixelWidth > 0, pixelHeight > 0 else { return nil }
        let bounds = Canvas.contentRect(width: pixelWidth, height: pixelHeight)
        let scale = 1 / CGFloat(Canvas.edge)
        return bounds.applying(CGAffineTransform(scaleX: scale, y: scale))
    }

    public func generate(
        model folder: URL, precision: String, image: Data, mode: GenerationMode = .fast,
        update: @escaping @Sendable (InferenceUpdate) -> Void
    ) async throws -> InferenceResult {
        try await generate(
            model: folder,
            precision: precision,
            image: image,
            options: GenerationOptions(mode: mode),
            update: update
        )
    }

    public func generate(
        model folder: URL, precision: String, image: Data, options: GenerationOptions,
        update: @escaping @Sendable (InferenceUpdate) -> Void
    ) async throws -> InferenceResult {
        try await runExclusiveTask {
            let outcome = try await self.executor.generate(
                folder: folder, precision: precision, image: image, options: options, update: update
            )
            return outcome
        }
    }

    public func continueGeneration(
        model folder: URL, precision: String, image: Data,
        request: ContinuationRequest, options: GenerationOptions,
        update: @escaping @Sendable (InferenceUpdate) -> Void
    ) async throws -> InferenceResult {
        try await runExclusiveTask {
            try await self.executor.continueGeneration(
                folder: folder, precision: precision, image: image,
                request: request, options: options, update: update
            )
        }
    }

    public func refineRegion(
        model folder: URL, precision: String, image: Data,
        baselineSVG: String, normalizedRegion: CGRect, options: GenerationOptions,
        update: @escaping @Sendable (InferenceUpdate) -> Void
    ) async throws -> InferenceResult {
        try await runExclusiveTask {
            try await self.executor.refineRegion(
                folder: folder, precision: precision, image: image,
                baselineSVG: baselineSVG, normalizedRegion: normalizedRegion,
                options: options, update: update
            )
        }
    }

    public func evaluateVisualQuality(
        svg: String, image: Data, alphaBackground: RGBColor = .white
    ) async -> VisualEvaluationSummary? {
        let document = SVGDocument(raw: svg)
        guard document.drawingCount > 0 else { return nil }
        let digest = Data(SHA256.hash(data: image))
        let epoch = cacheEpoch
        let cachedPrepared: Canvas.Prepared? = if let cache = preparedCache,
                                                  cache.digest == digest,
                                                  cache.alphaBackground == alphaBackground {
            cache.prepared
        } else {
            nil
        }
        let outcome = await Task.detached(priority: .userInitiated) { () -> (VisualEvaluationSummary?, Canvas.Prepared?) in
            do {
                if let cachedPrepared {
                    return (try Refinement.evaluateSummary(document, prepared: cachedPrepared), nil)
                }
                let prepared = try Canvas.prepare(
                    image,
                    alphaBackground: (r: alphaBackground.r, g: alphaBackground.g, b: alphaBackground.b)
                )
                let summary = try Refinement.evaluateSummary(document, prepared: prepared)
                return (summary, prepared)
            } catch {
                return (nil, nil)
            }
        }.value
        if let prepared = outcome.1, unloading == nil, cacheEpoch == epoch {
            preparedCache = (digest, alphaBackground, prepared)
        }
        return outcome.0
    }

    public func hasActiveSession(forImage image: Data, model folder: URL, precision: String) async -> Bool {
        await executor.hasActiveSession(forImage: image, model: folder, precision: precision)
    }

    public func clearSession() async {
        await executor.clearSession()
    }

    public func diagnostics() async -> MemoryDiagnostics {
        await executor.diagnostics()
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
        cacheEpoch &+= 1
        preparedCache = nil
        let task = Task {
            if let active { _ = await active.result }
            await executor.unload()
        }
        unloading = task
        await task.value
        unloading = nil
    }

    private func runExclusiveTask(
        _ operation: @escaping @Sendable () async throws -> (result: InferenceResult, prepared: (Data, RGBColor, Canvas.Prepared)?)
    ) async throws -> InferenceResult {
        guard generation == nil, unloading == nil else { throw InferenceError.busy }
        let epoch = cacheEpoch
        let task = Task { () throws -> InferenceResult in
            let outcome = try await operation()
            if let cached = outcome.prepared {
                self.cachePrepared(digest: cached.0, alphaBackground: cached.1, prepared: cached.2, epoch: epoch)
            }
            return outcome.result
        }
        generation = task
        defer { generation = nil }
        return try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            task.cancel()
        }
    }

    private func cachePrepared(digest: Data, alphaBackground: RGBColor, prepared: Canvas.Prepared, epoch: UInt64) {
        guard unloading == nil, cacheEpoch == epoch else { return }
        preparedCache = (digest, alphaBackground, prepared)
    }
}

private actor ModelExecutor {
    private static let log = Logger(subsystem: "com.allopze.unlimitedsvg", category: "Inference")
    private let queue = DispatchSerialQueue(label: "com.allopze.unlimitedsvg.inference", qos: .userInitiated)

    nonisolated var unownedExecutor: UnownedSerialExecutor { queue.asUnownedSerialExecutor() }

    private var model: SVGModel?
    private var key: ModelKey?
    private var visualPrefixCache: VisualPrefixCache?
    private var activeSession: ActiveSession?

    typealias ExecutionOutput = (result: InferenceResult, prepared: (Data, RGBColor, Canvas.Prepared)?)

    func generate(
        folder: URL, precision: String, image: Data, options: GenerationOptions,
        update: @Sendable (InferenceUpdate) -> Void
    ) throws -> ExecutionOutput {
        try performInference {
            activeSession = nil
            let (model, modelKey) = try ensureModelLoaded(folder: folder, precision: precision, update: update)
            let digest = imageDigest(image)
            update(.encoding)
            let (prepared, prefix, usedVisualCache, resetPeakMemory) = try resolveVisualPrefix(
                model: model, modelKey: modelKey, image: image, digest: digest,
                alphaBackground: options.alphaBackground
            )

            let baseOptions = options.mode == .refine
                ? GenerationOptions(
                    mode: .adaptive,
                    maxOutputTokens: options.maxOutputTokens,
                    allowExtendedContext: options.allowExtendedContext,
                    extendedContextLimit: options.extendedContextLimit,
                    sampling: options.sampling,
                    refine: options.refine,
                    alphaBackground: options.alphaBackground
                )
                : options

            let run = try model.runGeneration(
                prefixOverride: prefix,
                options: baseOptions,
                usedVisualCache: usedVisualCache,
                resetPeakMemory: resetPeakMemory,
                saveSession: true,
                update: update
            )
            if let state = run.session, run.result.status != .complete {
                activeSession = ActiveSession(
                    imageDigest: digest,
                    alphaBackground: options.alphaBackground,
                    modelKey: modelKey,
                    state: state
                )
            }

            let finalResult: InferenceResult
            if options.mode == .refine, run.result.status == .complete {
                finalResult = runAutoRefinement(
                    base: run.result, model: model, prepared: prepared, options: options, update: update
                )
            } else {
                finalResult = run.result
            }
            return (finalResult, (digest, options.alphaBackground, prepared))
        }
    }

    func continueGeneration(
        folder: URL, precision: String, image: Data,
        request: ContinuationRequest, options: GenerationOptions,
        update: @Sendable (InferenceUpdate) -> Void
    ) throws -> ExecutionOutput {
        try performInference {
            let (model, modelKey) = try ensureModelLoaded(folder: folder, precision: precision, update: update)
            let digest = imageDigest(image)
            let requestedRope = Decoder.RoPEConfig.extended(contextLimit: options.effectiveContextLimit)
            let baseOptions = options.mode == .refine
                ? GenerationOptions(
                    mode: .adaptive,
                    maxOutputTokens: options.maxOutputTokens,
                    allowExtendedContext: options.allowExtendedContext,
                    extendedContextLimit: options.extendedContextLimit,
                    sampling: options.sampling,
                    refine: options.refine,
                    alphaBackground: options.alphaBackground
                )
                : options

            let run: (result: InferenceResult, session: SVGModel.ContinuationState?)
            let preparedForResult: Canvas.Prepared?

            switch request.source {
            case .activeSession:
                guard let session = activeSession,
                      session.imageDigest == digest,
                      session.alphaBackground == options.alphaBackground,
                      session.modelKey == modelKey else {
                    throw InferenceError.unavailable
                }
                activeSession = nil
                if session.rope == requestedRope {
                    let cachedPrepared = visualPrefixCache.flatMap {
                        $0.imageDigest == digest && $0.alphaBackground == options.alphaBackground && $0.modelKey == modelKey
                            ? $0.prepared : nil
                    }
                    preparedForResult = cachedPrepared
                    run = try model.runGeneration(
                        resumingSession: session.state,
                        options: baseOptions,
                        additionalTokenLimit: request.additionalTokens,
                        breakLoopOrEOS: request.breakLoopOrEOS,
                        usedVisualCache: true,
                        resetPeakMemory: true,
                        saveSession: true,
                        update: update
                    )
                } else {
                    update(.encoding)
                    let (prepared, prefix, usedVisualCache, resetPeakMemory) = try resolveVisualPrefix(
                        model: model, modelKey: modelKey, image: image, digest: digest,
                        alphaBackground: options.alphaBackground
                    )
                    preparedForResult = prepared
                    run = try model.runGeneration(
                        prefixOverride: prefix,
                        resumingSession: session.state,
                        options: baseOptions,
                        additionalTokenLimit: request.additionalTokens,
                        breakLoopOrEOS: request.breakLoopOrEOS,
                        usedVisualCache: usedVisualCache,
                        resetPeakMemory: resetPeakMemory,
                        saveSession: true,
                        update: update
                    )
                }

            case .partialSVG(let rawSVG, let trimToCleanTag):
                activeSession = nil
                update(.encoding)
                let (prepared, prefix, usedVisualCache, resetPeakMemory) = try resolveVisualPrefix(
                    model: model, modelKey: modelKey, image: image, digest: digest,
                    alphaBackground: options.alphaBackground
                )
                preparedForResult = prepared
                run = try model.runGeneration(
                    prefixOverride: prefix,
                    partialSVG: (rawSVG, trimToCleanTag),
                    options: baseOptions,
                    additionalTokenLimit: request.additionalTokens,
                    breakLoopOrEOS: request.breakLoopOrEOS,
                    usedVisualCache: usedVisualCache,
                    resetPeakMemory: resetPeakMemory,
                    saveSession: true,
                    update: update
                )
            }

            if let state = run.session, run.result.status != .complete {
                activeSession = ActiveSession(
                    imageDigest: digest,
                    alphaBackground: options.alphaBackground,
                    modelKey: modelKey,
                    state: state
                )
            }

            let finalResult: InferenceResult
            if options.mode == .refine, run.result.status == .complete {
                let prepared: Canvas.Prepared
                if let existing = preparedForResult {
                    prepared = existing
                } else {
                    prepared = try Canvas.prepare(
                        image,
                        alphaBackground: (r: options.alphaBackground.r, g: options.alphaBackground.g, b: options.alphaBackground.b)
                    )
                }
                finalResult = runAutoRefinement(
                    base: run.result, model: model, prepared: prepared, options: options, update: update
                )
                return (finalResult, (digest, options.alphaBackground, prepared))
            } else {
                finalResult = run.result
                return (finalResult, preparedForResult.map { (digest, options.alphaBackground, $0) })
            }
        }
    }

    func refineRegion(
        folder: URL, precision: String, image: Data,
        baselineSVG: String, normalizedRegion: CGRect, options: GenerationOptions,
        update: @Sendable (InferenceUpdate) -> Void
    ) throws -> ExecutionOutput {
        try performInference {
            let (model, modelKey) = try ensureModelLoaded(folder: folder, precision: precision, update: update)
            let digest = imageDigest(image)
            let prepared: Canvas.Prepared
            if let cache = visualPrefixCache,
               cache.imageDigest == digest,
               cache.alphaBackground == options.alphaBackground,
               cache.modelKey == modelKey {
                prepared = cache.prepared
            } else {
                prepared = try Canvas.prepare(
                    image,
                    alphaBackground: (r: options.alphaBackground.r, g: options.alphaBackground.g, b: options.alphaBackground.b)
                )
            }
            let baseline = SVGDocument(raw: baselineSVG)
            let cropOptions = GenerationOptions(
                mode: options.mode == .fast ? .fast : .adaptive,
                maxOutputTokens: options.refine.cropTokenLimit,
                allowExtendedContext: options.allowExtendedContext,
                extendedContextLimit: options.extendedContextLimit,
                sampling: options.sampling,
                refine: options.refine,
                alphaBackground: options.alphaBackground
            )
            let result = Refinement.refineManualRegion(
                baseline,
                prepared: prepared,
                normalizedRegion: normalizedRegion,
                cropTokenLimit: options.refine.cropTokenLimit,
                timeout: options.refine.timeoutSeconds,
                generate: { crop, limit, deadline in
                    do {
                        return try autoreleasepool {
                            try model.runGeneration(
                                pixels: { try prepared.crop(crop) },
                                options: cropOptions,
                                tokenLimit: limit,
                                deadline: deadline,
                                saveSession: false,
                                update: { event in
                                    if case .phase(.recovering) = event { update(event) }
                                    if case .phase(.generating) = event { update(.phase(.refining)) }
                                }
                            ).result
                        }
                    } catch {
                        self.unload()
                        return nil
                    }
                },
                update: update
            )
            return (result, (digest, options.alphaBackground, prepared))
        }
    }

    func hasActiveSession(forImage image: Data, model folder: URL, precision: String) -> Bool {
        guard let session = activeSession else { return false }
        let requested = ModelKey(folder: folder.standardizedFileURL, precision: precision)
        return session.modelKey == requested && session.imageDigest == imageDigest(image)
    }

    func clearSession() {
        activeSession = nil
        Memory.clearCache()
    }

    func diagnostics() -> MemoryDiagnostics {
        MemoryDiagnostics(
            totalPhysicalBytes: ProcessInfo.processInfo.physicalMemory,
            metalRecommendedWorkingSetBytes: MTLCreateSystemDefaultDevice()?.recommendedMaxWorkingSetSize ?? 0,
            mlxActiveBytes: Int64(Memory.activeMemory),
            mlxCacheBytes: Int64(Memory.cacheMemory),
            mlxPeakBytes: Int64(Memory.peakMemory),
            loadedModelID: key?.precision,
            hasVisualCache: visualPrefixCache != nil,
            hasActiveSession: activeSession != nil,
            activeSessionTokens: activeSession?.state.output.tokens.count ?? 0,
            activeSessionKVBytes: activeSession?.state.decoder.estimatedKVCacheBytes ?? 0
        )
    }

    func unload() {
        model = nil
        key = nil
        visualPrefixCache = nil
        activeSession = nil
        Memory.clearCache()
    }

    private func imageDigest(_ data: Data) -> Data {
        Data(SHA256.hash(data: data))
    }

    private func ensureModelLoaded(
        folder: URL, precision: String, update: @Sendable (InferenceUpdate) -> Void
    ) throws -> (SVGModel, ModelKey) {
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
        return (model, requested)
    }

    private func resolveVisualPrefix(
        model: SVGModel,
        modelKey: ModelKey,
        image: Data,
        digest: Data,
        alphaBackground: RGBColor
    ) throws -> (prepared: Canvas.Prepared, prefix: Tensor, usedVisualCache: Bool, resetPeakMemory: Bool) {
        if let cache = visualPrefixCache,
           cache.imageDigest == digest,
           cache.alphaBackground == alphaBackground,
           cache.modelKey == modelKey {
            return (cache.prepared, cache.prefix, true, true)
        }
        visualPrefixCache = nil
        Memory.clearCache()
        Memory.peakMemory = 0
        let prepared = try Canvas.prepare(
            image,
            alphaBackground: (r: alphaBackground.r, g: alphaBackground.g, b: alphaBackground.b)
        )
        let prefix = try model.encodePrefix(pixels: prepared.pixels, checkCancelled: { try Task.checkCancellation() })
        visualPrefixCache = VisualPrefixCache(
            imageDigest: digest,
            alphaBackground: alphaBackground,
            modelKey: modelKey,
            prepared: prepared,
            prefix: prefix
        )
        return (prepared, prefix, false, false)
    }

    private func runAutoRefinement(
        base: InferenceResult,
        model: SVGModel,
        prepared: Canvas.Prepared,
        options: GenerationOptions,
        update: @Sendable (InferenceUpdate) -> Void
    ) -> InferenceResult {
        Refinement.run(base, prepared: prepared, budget: options.refine, generate: { crop, limit, deadline in
            do {
                return try autoreleasepool {
                    try model.generate(
                        pixels: { try prepared.crop(crop) },
                        mode: .adaptive,
                        tokenLimit: limit,
                        deadline: deadline,
                        update: { event in
                            if case .phase(.recovering) = event { update(event) }
                            if case .phase(.generating) = event { update(.phase(.refining)) }
                        }
                    )
                }
            } catch {
                self.unload()
                return nil
            }
        }, update: update)
    }

    private func performInference(_ body: () throws -> ExecutionOutput) throws -> ExecutionOutput {
        do {
            return try autoreleasepool {
                try body()
            }
        } catch is CancellationError {
            return (GenerationOutput().finish(stopped: true), nil)
        } catch InferenceError.invalidImage {
            throw InferenceError.invalidImage
        } catch InferenceError.unavailable {
            throw InferenceError.unavailable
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
}
