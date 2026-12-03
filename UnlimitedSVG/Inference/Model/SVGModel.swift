import Foundation
import MLX

struct SVGModel {
    private struct WorkLimit: Error {}
    private struct Branch: Hashable {
        let position: Int
        let prefix: UInt64

        init(position: Int, tokens: [Int]) {
            self.position = position
            prefix = tokens.prefix(position).reduce(0xcbf29ce484222325) { ($0 ^ UInt64($1)) &* 0x100000001b3 }
        }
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
        let stream = Stream.defaultStream(.gpu)
        let recovery = recovery ?? .standard(for: weights.precision)
        var output = GenerationOutput()
        var stopped = false
        Memory.peakMemory = 0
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
                let pixels = try pixels()
                let prefix = try VisionEncoder(weights: weights, queryBlock: 256, checkCancelled: check)
                    .encode(pixels: pixels, suffix: suffix, observe: observeStage)
                try check()
                Memory.clearCache()
                var decoder = Decoder(weights)
                let hidden = try decoder.forward(prefix, checkCancelled: check)
                try observeStage?("logits", decoder.logits(hidden))
                let prefixLength = prefix.dim(1)
                let budget = min(tokenLimit ?? Int.max, ModelConfiguration.context - prefixLength)
                let adaptive = mode != .fast
                let head = useScreenedHead ? screened : nil
                var next = head?.greedy(hidden) ?? decoder.logits(hidden).argmax()
                var sampling: RecoverySampling?
                var remaining = 0
                var position = 0
                var branches: [Branch: Set<Int>] = [:]
                var lastBranch: Int?
                var seed: UInt64 = 0
                let maxWork = budget + (tokenLimit == nil && adaptive ? recovery.attempts * 1_536 : 0)
                generation: for _ in 0..<maxWork {
                    try check()
                    // Submit one look-ahead step before waiting for the current token.
                    // Cancellation and SVG completion drain it on the same stream.
                    let following: Tensor?
                    if sampling == nil, position + 1 < budget {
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
                        guard adaptive, output.recoveries < recovery.attempts,
                              let checkpoint = output.checkpointAfterEOS(retryFrom: lastBranch) else { break }
                        decision = .rewind(checkpoint)
                    } else {
                        observeToken?(id)
                        tokenizer.appendBytes(for: id, to: &output.bytes)
                        position += 1
                        decision = output.record(id, adaptive: adaptive, update: update)
                    }
                    switch decision {
                    case .complete:
                        break generation
                    case .rewind(let start):
                        guard adaptive else { break generation }
                        let canRetry = output.recoveries < recovery.attempts
                        let branch = Branch(position: start, tokens: output.tokens)
                        let failed = start < output.tokens.count ? output.tokens[start] : id
                        branches[branch, default: []].insert(failed)
                        output.rewind(to: start, exhausted: !canRetry, keepCurrent: id == 1, update: update)
                        guard canRetry else { break generation }
                        update(.phase(.recovering))
                        stream.synchronize()
                        try check()
                        position = start
                        lastBranch = start
                        let state: Tensor
                        if start == 0 {
                            decoder.rewind(to: prefixLength)
                            state = hidden
                        } else {
                            decoder.rewind(to: prefixLength + start - 1)
                            state = try decoder.forward(token: Tensor([Int32(output.tokens[start - 1])], [1]),
                                                        checkCancelled: check)
                        }
                        let strategy = recovery.strategy(for: output.recoveries)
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
                    guard position < budget else { break }
                    if let following {
                        next = following
                    } else if let strategy = sampling {
                        let state = try decoder.forward(token: next, checkCancelled: check)
                        remaining -= 1
                        if remaining == 0 {
                            sampling = nil
                            update(.phase(.generating))
                            next = head?.greedy(state) ?? decoder.logits(state).argmax()
                        } else {
                            next = strategy.choose(logits: decoder.logits(state), recent: output.tokens.suffix(48),
                                                   excluding: tokenizer.recoveryExcludedIDs, seed: &seed)
                        }
                    }
                }
            }
            stopped = Task.isCancelled
        } catch is CancellationError {
            stopped = true
        } catch is WorkLimit {
            // A budgeted crop can return its best partial result.
        }
        return output.finish(stopped: stopped)
    }
}
