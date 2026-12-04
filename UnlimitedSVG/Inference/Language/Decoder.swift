import Foundation
import MLX

struct KVCache {
    private let step = 1024
    private var keys: Tensor?
    private var values: Tensor?

    mutating func append(_ k: Tensor, _ v: Tensor, at offset: Int) -> (Tensor, Tensor) {
        let length = k.dim(2)
        let end = offset + length
        if end > (keys?.dim(2) ?? 0) {
            let growth = ((length + step - 1) / step) * step
            let tailK = Tensor.zeros([1, k.dim(1), growth, k.dim(3)], k.dtype)
            let tailV = Tensor.zeros([1, v.dim(1), growth, v.dim(3)], v.dtype)
            if let keys, let values {
                self.keys = Tensor.join([keys.slice(2, 0..<offset), tailK], axis: 2)
                self.values = Tensor.join([values.slice(2, 0..<offset), tailV], axis: 2)
            } else {
                keys = tailK
                values = tailV
            }
        }
        let updatedK = keys!
        let updatedV = values!
        updatedK.assign(2, offset, from: k)
        updatedV.assign(2, offset, from: v)
        return (updatedK.slice(2, 0..<end), updatedV.slice(2, 0..<end))
    }
}

struct Decoder {
    struct RoPEConfig: Equatable, Sendable {
        let base: Float
        let scale: Float

        static let native = Self(base: 10000, scale: 1)

        static func extended(contextLimit: Int) -> Self {
            guard contextLimit > ModelConfiguration.context else { return .native }
            let ratio = Float(contextLimit) / Float(ModelConfiguration.context)
            let base = 10000 * pow(ratio, 128.0 / 126.0)
            return Self(base: base, scale: 1)
        }
    }

    let weights: Checkpoint
    let rope: RoPEConfig
    private var caches = Array(repeating: KVCache(), count: ModelConfiguration.decoderDepth)
    private(set) var offset = 0

    var estimatedKVCacheBytes: Int64 {
        Int64(offset) * Int64(ModelConfiguration.decoderDepth) * 10 * 128 * 2 * 2
    }

    init(_ weights: Checkpoint, rope: RoPEConfig = .native) {
        self.weights = weights
        self.rope = rope
    }

    // The caller drains the stream before reusing slots. Each layer exposes only
    // the range through the new end on its next append.
    mutating func rewind(to position: Int) {
        precondition((0...offset).contains(position))
        offset = position
    }

    mutating func forward(_ prefix: Tensor, checkCancelled: () throws -> Void) throws -> Tensor {
        var hidden = prefix
        let length = prefix.dim(1)
        for layer in 0..<ModelConfiguration.decoderDepth {
            try checkCancelled()
            let key = "language_model.model.layers.\(layer)"
            let attnKey = key + ".self_attn"
            let x = weights.rmsNorm(hidden, key + ".input_layernorm")
            let q = heads(x, attnKey + ".q_proj").rope(128, offset: offset, base: rope.base, scale: rope.scale)
            let k = heads(x, attnKey + ".k_proj").rope(128, offset: offset, base: rope.base, scale: rope.scale)
            let v = heads(x, attnKey + ".v_proj")
            let (keys, values) = caches[layer].append(k, v, at: offset)
            let out = Tensor.attention(q, keys, values, scale: 1 / sqrtf(128), causal: length > 1)
                .transpose(0, 2, 1, 3).reshape(1, length, 1280)
            hidden = hidden + weights.linear(out, attnKey + ".o_proj")
            let h = weights.rmsNorm(hidden, key + ".post_attention_layernorm")
            let mlp = key + ".mlp"
            hidden = hidden + (layer == 0 ? dense(h, mlp) : moe(h, mlp, router: weights.routers[layer - 1]))
            // Prefill can submit a much larger graph than a single-token step.
            // Materialize layer outputs so cancellation can drain one layer at a time.
            if length > 1 { hidden.eval() }
        }
        offset += length
        return weights.rmsNorm(hidden, "language_model.model.norm").slice(1, (length - 1)..<length)
            .reshape(1, 1280)
    }

    mutating func forward(token: Tensor, checkCancelled: () throws -> Void) throws -> Tensor {
        try forward(weights.embed(token.reshape(1, 1)), checkCancelled: checkCancelled)
    }

    mutating func forwardPrefill(tokens: [Int32], chunkSize: Int = 512,
                                 checkCancelled: () throws -> Void) throws -> Tensor {
        precondition(!tokens.isEmpty)
        precondition(chunkSize > 0)
        var result: Tensor?
        var start = 0
        while start < tokens.count {
            try checkCancelled()
            let end = min(start + chunkSize, tokens.count)
            let chunk = Array(tokens[start..<end])
            let embedded = weights.embed(Tensor(chunk, [1, chunk.count]))
            let hidden = try forward(embedded, checkCancelled: checkCancelled)
            if end < tokens.count {
                hidden.eval()
            }
            result = hidden
            start = end
        }
        return result!
    }

    func logits(_ hidden: Tensor) -> Tensor { weights.linear(hidden, "language_model.lm_head") }

    private func heads(_ x: Tensor, _ key: String) -> Tensor {
        weights.linear(x, key).reshape(1, x.dim(1), 10, 128).transpose(0, 2, 1, 3)
    }

    private func dense(_ x: Tensor, _ key: String) -> Tensor {
        let gate = weights.linear(x, key + ".gate_proj")
        let up = weights.linear(x, key + ".up_proj")
        return weights.linear(gate.swiglu(up), key + ".down_proj")
    }

    private func moe(_ x: Tensor, _ key: String, router: Tensor) -> Tensor {
        let width = x.dim(2)
        let length = x.dim(1)
        let count = 6
        let scores = x.cast(.float32).matmul(router).softmax()
        let negative = scores.scalar(0) - scores
        let routes = negative.argpartition(count - 1).slice(-1, 0..<count)
        let selection = scores.takeAlong(routes, axis: -1).reshape(1, length, count, 1)

        let values: Tensor
        let indices: Tensor
        let inverse: Tensor?
        if length * count >= 64 {
            let flat = routes.reshape(-1)
            let order = flat.argsort()
            let rows = Tensor((0..<(length * count)).map { Int32($0 / count) }, [length * count])
            values = x.reshape(length, 1, width).take(rows.take(order))
            indices = flat.take(order)
            inverse = order.argsort()
        } else {
            values = x.reshape(1, length, 1, 1, width)
            indices = routes
            inverse = nil
        }
        let experts = key + ".switch_mlp"
        let sorted = inverse != nil
        let up = weights.experts(values, experts + ".up_proj", routes: indices, sorted: sorted)
        let gate = weights.experts(values, experts + ".gate_proj", routes: indices, sorted: sorted)
        let result = weights.experts(gate.swiglu(up), experts + ".down_proj", routes: indices, sorted: sorted)
        let ordered = inverse.map { result.take($0) } ?? result
        let mix = (ordered.reshape(1, length, count, width) * selection).sum(-2).cast(x.dtype)
        return mix + dense(x, key + ".shared_experts")
    }
}
