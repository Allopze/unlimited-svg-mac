import Foundation
import MLX

struct SVGModel {
    private struct WorkLimit: Error {}

    struct Branch: Hashable {
        let position: Int
        let prefix: UInt64

        init(position: Int, tokens: [Int]) {
            self.position = position
            prefix = tokens.prefix(position).reduce(0xcbf29ce484222325) { ($0 ^ UInt64($1)) &* 0x100000001b3 }
        }
    }

    struct ContinuationState {
        let rope: Decoder.RoPEConfig
        let prefixLength: Int
        var decoder: Decoder
        let prefixHidden: Tensor
        let lastHidden: Tensor
        var output: GenerationOutput
        let branches: [Branch: Set<Int>]
        let lastBranch: Int?
        let lastStatus: InferenceResult.Status
    }

    private let weights: Checkpoint
    private let screened: ScreenedHead
    private let tokenizer: SVGTokenizer
    private let suffix: [Int32]

    init(_ folder: URL, inventory: Checkpoint.Inventory) throws {
        defer { Memory.clearCache() }
        let tokenizer = try SVGTokenizer(folder: folder)
        let prompt = try tokenizer.encode("<image> SVG:", withBOS: true)
        guard prompt == [0, Int32(ModelConfiguration.imageID), 125430, 28] else {
            throw InferenceError.invalidCheckpoint
        }
        self.tokenizer = tokenizer
        suffix = Array(prompt.dropFirst(2))
        (weights, screened) = try MLX.withError { errors in
            let check = {
                try errors.check()
                try Task.checkCancellation()
            }
            let weights = try Checkpoint(folder, inventory: inventory, check: check)
            let head = try ScreenedHead(weights, checkCancelled: check)
            return (weights, head)
        }
    }

    func encodePrefix(
        pixels: [UInt8],
        observeStage: ((String, Tensor) throws -> Void)? = nil,
        checkCancelled: () throws -> Void
    ) throws -> Tensor {
        defer { Memory.clearCache() }
        let stream = Stream.defaultStream(.gpu)
        return try withoutActuallyEscaping(checkCancelled) { checkCancelled in
            try MLX.withError { errors in
                defer { stream.synchronize() }
                let check = {
                    try errors.check()
                    try checkCancelled()
                }
                try check()
                let prefix = try VisionEncoder(weights: weights, queryBlock: 256, checkCancelled: check)
                    .encode(pixels: pixels, suffix: suffix, observe: observeStage)
                try check()
                return prefix
            }
        }
    }

    func tokenizePartialSVG(_ svg: String) throws -> (tokens: [Int], bytes: [UInt8], byteEnds: [Int]) {
        let ids = try tokenizer.encode(svg, withBOS: false).map(Int.init)
        var bytes: [UInt8] = []
        var byteEnds = [0]
        byteEnds.reserveCapacity(ids.count + 1)
        for id in ids {
            tokenizer.appendBytes(for: id, to: &bytes)
            byteEnds.append(bytes.count)
        }
        return (ids, bytes, byteEnds)
    }

    func generate(
        image: Data, mode: GenerationMode = .fast, useScreenedHead: Bool = true,
        recovery: RecoveryPolicy? = nil, tokenLimit: Int? = nil,
        observeStage: ((String, Tensor) throws -> Void)? = nil,
        observeToken: ((Int) -> Void)? = nil,
        update: (InferenceUpdate) -> Void
    ) throws -> InferenceResult {
        try generate(pixels: { try Canvas.pixels(from: image) }, mode: mode, useScreenedHead: useScreenedHead,
                     recovery: recovery, tokenLimit: tokenLimit, observeStage: observeStage,
                     observeToken: observeToken, update: update)
    }

    func generate(
        pixels: () throws -> [UInt8], mode: GenerationMode,
        useScreenedHead: Bool = true, recovery: RecoveryPolicy? = nil, tokenLimit: Int? = nil,
        deadline: Double? = nil,
        observeStage: ((String, Tensor) throws -> Void)? = nil,
        observeToken: ((Int) -> Void)? = nil, update: (InferenceUpdate) -> Void
    ) throws -> InferenceResult {
        try withoutActuallyEscaping(pixels) { escapingPixels in
            try runGeneration(
                pixels: escapingPixels,
                options: GenerationOptions(mode: mode, maxOutputTokens: tokenLimit),
                useScreenedHead: useScreenedHead,
                recovery: recovery,
                tokenLimit: tokenLimit,
                deadline: deadline,
                saveSession: false,
                observeStage: observeStage,
                observeToken: observeToken,
                update: update
            ).result
        }
    }

    func runGeneration(
        pixels: (() throws -> [UInt8])? = nil,
        prefixOverride: Tensor? = nil,
        resumingSession: ContinuationState? = nil,
        partialSVG: (text: String, trimToCleanTag: Bool)? = nil,
        options: GenerationOptions = .init(mode: .fast),
        useScreenedHead: Bool = true,
        recovery: RecoveryPolicy? = nil,
        tokenLimit: Int? = nil,
        additionalTokenLimit: Int? = nil,
        breakLoopOrEOS: Bool = false,
        deadline: Double? = nil,
        usedVisualCache: Bool = false,
        resetPeakMemory: Bool = true,
        saveSession: Bool = true,
        observeStage: ((String, Tensor) throws -> Void)? = nil,
        observeToken: ((Int) -> Void)? = nil,
        update: (InferenceUpdate) -> Void
    ) throws -> (result: InferenceResult, session: ContinuationState?) {
        let stream = Stream.defaultStream(.gpu)
        let recovery = recovery ?? .standard(for: weights.precision)
        let contextLimit = options.effectiveContextLimit
        let requestedRope = Decoder.RoPEConfig.extended(contextLimit: contextLimit)
        let adaptive = options.mode != .fast
        let head = useScreenedHead ? screened : nil
        let baseSampler: RecoverySampling? = options.sampling.kind == .sampled
            ? RecoverySampling(
                temperature: max(0.01, options.sampling.temperature),
                topK: max(1, options.sampling.topK),
                topP: min(1, max(0.01, options.sampling.topP)),
                penalty: max(1.0, options.sampling.repetitionPenalty),
                tokens: 1
            )
            : nil
        var samplingSeed = options.sampling.seed == 0 ? UInt64.random(in: 1...UInt64.max) : options.sampling.seed

        let runStarted = ProcessInfo.processInfo.systemUptime
        var output = GenerationOutput(
            tokenBudget: tokenLimit ?? options.maxOutputTokens,
            usedVisualCache: usedVisualCache,
            started: runStarted
        )
        var stopped = false
        var hitTokenLimit = false
        var activeDecoder: Decoder?
        var activePrefixLength = 0
        var activePrefixHidden: Tensor?
        var branches: [Branch: Set<Int>] = [:]
        var lastBranch: Int?

        if resetPeakMemory {
            Memory.peakMemory = 0
        }
        defer { Memory.clearCache() }

        do {
            try MLX.withError { errors in
                defer { stream.synchronize() }
                let check = {
                    try errors.check()
                    try Task.checkCancellation()
                    if let deadline, ProcessInfo.processInfo.systemUptime >= deadline { throw WorkLimit() }
                }
                try check()

                var decoder: Decoder
                let prefixLength: Int
                let prefixHidden: Tensor
                let initialState: Tensor
                let lastStatus: InferenceResult.Status?
                let additionalBudget: Int
                let budget: Int

                if let session = resumingSession, session.rope == requestedRope {
                    decoder = session.decoder
                    prefixLength = session.prefixLength
                    prefixHidden = session.prefixHidden
                    initialState = session.lastHidden
                    output = session.output
                    branches = session.branches
                    lastBranch = session.lastBranch
                    lastStatus = session.lastStatus
                    let currentCount = output.tokens.count
                    let remainingContext = max(0, contextLimit - (prefixLength + currentCount))
                    let requestedAdditional = additionalTokenLimit ?? options.maxOutputTokens
                    additionalBudget = requestedAdditional.map { min(max(1, $0), remainingContext) } ?? remainingContext
                    budget = currentCount + additionalBudget
                    output.prepareForContinuation(tokenBudget: additionalBudget, usedVisualCache: true, started: runStarted)
                } else {
                    let prefix: Tensor
                    let visualCached: Bool
                    if let prefixOverride {
                        prefix = prefixOverride
                        visualCached = usedVisualCache
                    } else {
                        guard let pixels else { throw InferenceError.invalidImage }
                        let rawPixels = try pixels()
                        prefix = try VisionEncoder(weights: weights, queryBlock: 256, checkCancelled: check)
                            .encode(pixels: rawPixels, suffix: suffix, observe: observeStage)
                        try check()
                        Memory.clearCache()
                        visualCached = false
                    }
                    prefixLength = prefix.dim(1)
                    decoder = Decoder(weights, rope: requestedRope)
                    prefixHidden = try decoder.forward(prefix, checkCancelled: check)

                    if let session = resumingSession {
                        if !session.output.tokens.isEmpty {
                            initialState = try decoder.forwardPrefill(
                                tokens: session.output.tokens.map(Int32.init),
                                checkCancelled: check
                            )
                        } else {
                            initialState = prefixHidden
                        }
                        output = session.output
                        branches = session.branches
                        lastBranch = session.lastBranch
                        lastStatus = session.lastStatus
                        let currentCount = output.tokens.count
                        let remainingContext = max(0, contextLimit - (prefixLength + currentCount))
                        let requestedAdditional = additionalTokenLimit ?? options.maxOutputTokens
                        additionalBudget = requestedAdditional.map { min(max(1, $0), remainingContext) } ?? remainingContext
                        budget = currentCount + additionalBudget
                        output.prepareForContinuation(tokenBudget: additionalBudget, usedVisualCache: visualCached, started: runStarted)
                    } else if let partial = partialSVG {
                        let normalized = PartialSVGNormalizer.prepareForContinuation(
                            partial.text, trimToCleanTag: partial.trimToCleanTag
                        )
                        var (prefillTokens, prefillBytes, prefillEnds) = try tokenizePartialSVG(normalized)
                        let maxPrefill = max(0, contextLimit - prefixLength)
                        if prefillTokens.count > maxPrefill {
                            prefillTokens = Array(prefillTokens.prefix(maxPrefill))
                            prefillEnds = Array(prefillEnds.prefix(maxPrefill + 1))
                            prefillBytes = Array(prefillBytes.prefix(prefillEnds.last ?? 0))
                        }
                        if !prefillTokens.isEmpty {
                            initialState = try decoder.forwardPrefill(
                                tokens: prefillTokens.map(Int32.init),
                                checkCancelled: check
                            )
                        } else {
                            initialState = prefixHidden
                        }
                        lastStatus = nil
                        let currentCount = prefillTokens.count
                        let remainingContext = max(0, contextLimit - (prefixLength + currentCount))
                        let requestedAdditional = additionalTokenLimit ?? options.maxOutputTokens
                        additionalBudget = requestedAdditional.map { min(max(1, $0), remainingContext) } ?? remainingContext
                        budget = currentCount + additionalBudget
                        output = GenerationOutput(
                            prefilledTokens: prefillTokens,
                            bytes: prefillBytes,
                            byteEnds: prefillEnds,
                            tokenBudget: additionalBudget,
                            usedVisualCache: visualCached,
                            started: runStarted
                        )
                    } else {
                        try observeStage?("logits", decoder.logits(prefixHidden))
                        initialState = prefixHidden
                        lastStatus = nil
                        let remainingContext = max(0, contextLimit - prefixLength)
                        let requestedLimit = tokenLimit ?? options.maxOutputTokens
                        additionalBudget = requestedLimit.map { min(max(1, $0), remainingContext) } ?? remainingContext
                        budget = additionalBudget
                        output = GenerationOutput(tokenBudget: budget, usedVisualCache: visualCached, started: runStarted)
                    }
                }

                activePrefixLength = prefixLength
                activePrefixHidden = prefixHidden
                activeDecoder = decoder

                var position = output.tokens.count
                guard position < budget else {
                    hitTokenLimit = true
                    return
                }

                var sampling: RecoverySampling?
                var remaining = 0
                var seed: UInt64 = 0
                var next: Tensor
                let recoveryBase = output.recoveries

                let branchAtStart = Branch(position: position, tokens: output.tokens)
                let needsBreakForStatus: Bool = switch lastStatus {
                case .incomplete, .repetition: true
                case .stopped: output.loops > 0 || output.recoveries > 0 || !branches[branchAtStart, default: []].isEmpty
                default: false
                }
                let candidateFirst: Tensor?
                if breakLoopOrEOS, !needsBreakForStatus, baseSampler == nil {
                    let greedy = head?.greedy(initialState) ?? decoder.logits(initialState).argmax()
                    greedy.eval()
                    try errors.check()
                    candidateFirst = greedy
                } else {
                    candidateFirst = nil
                }

                if breakLoopOrEOS && (needsBreakForStatus || candidateFirst?.int == 1) {
                    let burst = recovery.strategy(for: 1)
                    sampling = burst
                    remaining = burst.tokens
                    seed = UInt64(position) ^ (UInt64(max(1, output.recoveries + 1)) << 32)
                    var excluded = tokenizer.recoveryExcludedIDs.union(branches[branchAtStart, default: []])
                    excluded.insert(1)
                    update(.phase(.recovering))
                    next = burst.choose(logits: decoder.logits(initialState), recent: output.tokens.suffix(48),
                                        excluding: excluded, seed: &seed)
                } else if let baseSampler {
                    if resumingSession != nil || partialSVG != nil {
                        update(.phase(.generating))
                    }
                    next = baseSampler.choose(logits: decoder.logits(initialState), recent: output.tokens.suffix(48),
                                              excluding: tokenizer.recoveryExcludedIDs, seed: &samplingSeed)
                } else {
                    if resumingSession != nil || partialSVG != nil {
                        update(.phase(.generating))
                    }
                    next = candidateFirst ?? (head?.greedy(initialState) ?? decoder.logits(initialState).argmax())
                }

                let hasExplicitLimit = tokenLimit != nil || additionalTokenLimit != nil || options.maxOutputTokens != nil
                let maxWork = additionalBudget + (!hasExplicitLimit && adaptive ? recovery.attempts * 1_536 : 0)
                var exitedByBreak = false

                defer { activeDecoder = decoder }

                generation: for _ in 0..<maxWork {
                    try check()
                    // Submit one look-ahead step before waiting for the current token.
                    // Cancellation and SVG completion drain it on the same stream.
                    let following: Tensor?
                    if sampling == nil, baseSampler == nil, position + 1 < budget {
                        let state = try decoder.forward(token: next, checkCancelled: check)
                        let token = head?.greedy(state) ?? decoder.logits(state).argmax()
                        token.asyncEval()
                        following = token
                    } else {
                        following = nil
                    }
                    next.eval()
                    try errors.check()
                    let id = next.int
                    let decision: GenerationOutput.Decision
                    if id == 1 {
                        let runRecoveries = output.recoveries - recoveryBase
                        guard adaptive, runRecoveries < recovery.attempts,
                              let checkpoint = output.checkpointAfterEOS(retryFrom: lastBranch) else {
                            exitedByBreak = true
                            break
                        }
                        decision = .rewind(checkpoint)
                    } else {
                        observeToken?(id)
                        tokenizer.appendBytes(for: id, to: &output.bytes)
                        position += 1
                        decision = output.record(id, adaptive: adaptive, update: update)
                    }
                    switch decision {
                    case .complete:
                        exitedByBreak = true
                        break generation
                    case .rewind(let start):
                        guard adaptive else {
                            exitedByBreak = true
                            break generation
                        }
                        let runRecoveries = output.recoveries - recoveryBase
                        let canRetry = runRecoveries < recovery.attempts
                        let branch = Branch(position: start, tokens: output.tokens)
                        let failed = start < output.tokens.count ? output.tokens[start] : id
                        branches[branch, default: []].insert(failed)
                        output.rewind(to: start, exhausted: !canRetry, keepCurrent: id == 1, update: update)
                        guard canRetry else {
                            exitedByBreak = true
                            break generation
                        }
                        update(.phase(.recovering))
                        stream.synchronize()
                        try check()
                        position = start
                        lastBranch = start
                        let state: Tensor
                        if start == 0 {
                            decoder.rewind(to: prefixLength)
                            state = prefixHidden
                        } else {
                            decoder.rewind(to: prefixLength + start - 1)
                            state = try decoder.forward(token: Tensor([Int32(output.tokens[start - 1])], [1]),
                                                        checkCancelled: check)
                        }
                        let strategy = recovery.strategy(for: max(1, output.recoveries - recoveryBase))
                        sampling = strategy
                        remaining = strategy.tokens
                        seed = UInt64(start) ^ (UInt64(output.recoveries) << 32)
                        var excluded = tokenizer.recoveryExcludedIDs.union(branches[branch, default: []])
                        excluded.insert(1)
                        next = strategy.choose(logits: decoder.logits(state), recent: output.tokens.suffix(48),
                                               excluding: excluded, seed: &seed)
                        continue generation
                    case .proceed:
                        break
                    }
                    guard position < budget else {
                        hitTokenLimit = true
                        exitedByBreak = true
                        break
                    }
                    if let following {
                        next = following
                    } else if let strategy = sampling {
                        let state = try decoder.forward(token: next, checkCancelled: check)
                        remaining -= 1
                        if remaining == 0 {
                            sampling = nil
                            update(.phase(.generating))
                            if let baseSampler {
                                next = baseSampler.choose(logits: decoder.logits(state), recent: output.tokens.suffix(48),
                                                          excluding: tokenizer.recoveryExcludedIDs, seed: &samplingSeed)
                            } else {
                                next = head?.greedy(state) ?? decoder.logits(state).argmax()
                            }
                        } else {
                            next = strategy.choose(logits: decoder.logits(state), recent: output.tokens.suffix(48),
                                                   excluding: tokenizer.recoveryExcludedIDs, seed: &seed)
                        }
                    } else if let baseSampler {
                        let state = try decoder.forward(token: next, checkCancelled: check)
                        next = baseSampler.choose(logits: decoder.logits(state), recent: output.tokens.suffix(48),
                                                  excluding: tokenizer.recoveryExcludedIDs, seed: &samplingSeed)
                    }
                }
                if !exitedByBreak {
                    hitTokenLimit = true
                }
            }
            stopped = Task.isCancelled
        } catch is CancellationError {
            stopped = true
        } catch is WorkLimit {
            // A budgeted crop can return its best partial result.
        }

        let kvBytes = activeDecoder?.estimatedKVCacheBytes
        let result = output.finish(stopped: stopped, hitTokenLimit: hitTokenLimit, kvCacheBytes: kvBytes)
        guard saveSession, result.status != .complete, var decoder = activeDecoder, let prefixHidden = activePrefixHidden else {
            return (result, nil)
        }
        if result.status == .repetition && !adaptive {
            output.rewindToRepetitionBoundary()
        }
        let targetCount = output.tokens.count
        stream.synchronize()
        let lastHidden: Tensor
        if targetCount == 0 {
            if decoder.offset > activePrefixLength {
                decoder.rewind(to: activePrefixLength)
            }
            lastHidden = prefixHidden
        } else {
            let rewindPosition = activePrefixLength + targetCount - 1
            if decoder.offset >= rewindPosition {
                decoder.rewind(to: rewindPosition)
                let lastToken = Int32(output.tokens[targetCount - 1])
                lastHidden = try MLX.withError { errors in
                    defer { stream.synchronize() }
                    let hidden = try decoder.forward(token: Tensor([lastToken], [1]), checkCancelled: { try errors.check() })
                    hidden.eval()
                    try errors.check()
                    return hidden
                }
            } else {
                return (result, nil)
            }
        }
        let session = ContinuationState(
            rope: requestedRope,
            prefixLength: activePrefixLength,
            decoder: decoder,
            prefixHidden: prefixHidden,
            lastHidden: lastHidden,
            output: output,
            branches: branches,
            lastBranch: lastBranch,
            lastStatus: result.status
        )
        return (result, session)
    }
}
