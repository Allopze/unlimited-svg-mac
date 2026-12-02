import Foundation
import MLX

struct SVGModel {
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
        image: Data, useScreenedHead: Bool = true,
        observeStage: ((String, Tensor) throws -> Void)? = nil,
        observeToken: ((Int) -> Void)? = nil,
        update: (InferenceUpdate) -> Void
    ) throws -> InferenceResult {
        let stream = Stream.defaultStream(.gpu)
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
                }
                try check()
                let pixels = try Canvas.pixels(from: image)
                let prefix = try VisionEncoder(weights: weights, queryBlock: 256, checkCancelled: check)
                    .encode(pixels: pixels, suffix: suffix, observe: observeStage)
                try check()
                Memory.clearCache()
                var decoder = Decoder(weights)
                let hidden = try decoder.forward(prefix, checkCancelled: check)
                try observeStage?("logits", decoder.logits(hidden))
                let budget = ModelConfiguration.context - prefix.dim(1)
                let head = useScreenedHead ? screened : nil
                var next = head?.greedy(hidden) ?? decoder.logits(hidden).argmax()
                for index in 0..<budget {
                    try check()
                    // Submit one look-ahead step before waiting for the current token.
                    // Cancellation and SVG completion drain it on the same stream.
                    let following: Tensor?
                    if index + 1 < budget {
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
                    if id == 1 { break }
                    observeToken?(id)
                    tokenizer.appendBytes(for: id, to: &output.bytes)
                    if output.record(update: update) { break }
                    guard let following else { break }
                    next = following
                }
            }
            stopped = Task.isCancelled
        } catch is CancellationError {
            stopped = true
        }
        return output.finish(stopped: stopped)
    }
}
