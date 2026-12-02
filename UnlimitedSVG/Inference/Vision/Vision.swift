import Foundation
import MLX

struct VisionEncoder {
    let weights: Checkpoint
    let queryBlock: Int
    let checkCancelled: () throws -> Void

    func encode(pixels: [UInt8], suffix: [Int32], observe: ((String, Tensor) throws -> Void)? = nil) throws -> Tensor {
        let input = Tensor(pixels, [1, 2048, 2048, 3])
        let normalized = input.normalizedPixels()
        try observe?("normalized", normalized)
        let sam = try samEncode(normalized)
        try observe?("sam", sam)
        let clip = try clipEncode(sam)
        try observe?("clip", clip)
        let projected = weights.linear(
            Tensor.join([clip.slice(1, 1..<1025), sam.reshape(1, 1024, 1024)], axis: -1),
            "projector.layers", bias: true
        )
        try observe?("projected", projected)
        let rows = Tensor.join([
            projected.reshape(32, 32, 1280),
            weights["image_newline"].broadcast(32, 1, 1280),
        ], axis: 1).reshape(1, 1056, 1280)
        let prefix = Tensor.join([
            weights.embed(Tensor([Int32(0)], [1, 1])),
            rows,
            weights["view_separator"].reshape(1, 1, 1280),
            weights.embed(Tensor(suffix, [1, suffix.count])),
        ], axis: 1)
        prefix.eval()
        try observe?("prefix", prefix)
        return prefix
    }

    private func samEncode(_ image: Tensor) throws -> Tensor {
        let positions = weights["sam_model.pos_embed"].bicubic2x()
        var hidden = weights.conv(image, "sam_model.patch_embed.proj", stride: 16, bias: true) + positions
        for layer in 0..<ModelConfiguration.samDepth {
            try checkCancelled()
            let key = "sam_model.blocks.\(layer)"
            let normalized = weights.layerNorm(hidden, key + ".norm1", eps: 1e-6)
            let attended: Tensor
            if ModelConfiguration.globalBlocks.contains(layer) {
                attended = try samAttention(normalized, key + ".attn", chunk: queryBlock)
            } else {
                let size = 14, grid = 128, padded = 140, tiles = 10
                let windows = normalized.pad(1, padded - grid).pad(2, padded - grid)
                    .reshape(1, tiles, size, tiles, size, 768)
                    .transpose(0, 1, 3, 2, 4, 5).reshape(tiles * tiles, size, size, 768)
                attended = try samAttention(windows, key + ".attn", chunk: size * size)
                    .reshape(1, tiles, tiles, size, size, 768).transpose(0, 1, 3, 2, 4, 5)
                    .reshape(1, padded, padded, 768).slice(1, 0..<grid).slice(2, 0..<grid)
            }
            hidden = hidden + attended
            let up = weights.linear(weights.layerNorm(hidden, key + ".norm2", eps: 1e-6), key + ".mlp.lin1", bias: true)
            hidden = hidden + weights.linear(up.gelu(), key + ".mlp.lin2", bias: true)
            hidden.eval()
        }
        hidden = weights.conv(hidden, "sam_model.neck.0")
        hidden = weights.layerNorm(hidden, "sam_model.neck.1", eps: 1e-6)
        hidden = weights.conv(hidden, "sam_model.neck.2", pad: 1)
        hidden = weights.layerNorm(hidden, "sam_model.neck.3", eps: 1e-6)
        hidden = weights.conv(hidden, "sam_model.net_2", stride: 2, pad: 1)
        hidden = weights.conv(hidden, "sam_model.net_3", stride: 2, pad: 1)
        hidden.eval()
        return hidden
    }

    private func samAttention(_ x: Tensor, _ key: String, chunk: Int) throws -> Tensor {
        let batch = x.dim(0), side = x.dim(1), heads = 12, depth = 64, length = side * side
        let packed = weights.linear(x, key + ".qkv", bias: true)
            .reshape(batch, length, 3, heads, depth).transpose(2, 0, 3, 1, 4)
        let q = packed.slice(0, 0..<1).reshape(batch, heads, length, depth)
        let k = packed.slice(0, 1..<2).reshape(batch, heads, length, depth)
        let v = packed.slice(0, 2..<3).reshape(batch, heads, length, depth)
        let spatial = q.reshape(batch * heads, side, side, depth)
        let h = spatial.einsum("bhwc,hkc->bhwk", relativePosition(weights[key + ".rel_pos_h"], side: side))
            .reshape(batch * heads, length, side, 1)
        let w = spatial.einsum("bhwc,wkc->bhwk", relativePosition(weights[key + ".rel_pos_w"], side: side))
            .reshape(batch * heads, length, 1, side)
        var pieces: [Tensor] = []
        for start in stride(from: 0, to: length, by: chunk) {
            try checkCancelled()
            let end = min(start + chunk, length)
            let range = start..<end
            let bias = (h.slice(1, range) + w.slice(1, range)).reshape(batch, heads, range.count, length)
            let result = Tensor.attention(q.slice(2, range), k, v, scale: 0.125, mask: bias)
            // Free each query block's expanded relative mask before building the next.
            result.eval()
            pieces.append(result)
        }
        let attended = Tensor.join(pieces, axis: 2).transpose(0, 2, 1, 3).reshape(batch, side, side, heads * depth)
        return weights.linear(attended, key + ".proj", bias: true)
    }

    private func relativePosition(_ table: Tensor, side: Int) -> Tensor {
        let target = 2 * side - 1
        let source = table.dim(0)
        let adjusted: Tensor
        if source == target {
            adjusted = table
        } else {
            let ratio = Float(source) / Float(target)
            let samples = (0..<target).map { max(0, (Float($0) + 0.5) * ratio - 0.5) }
            let lower = samples.map { Int32($0) }
            let upper = lower.map { min($0 + 1, Int32(source - 1)) }
            let high = Tensor(zip(samples, lower).map { $0 - Float($1) }, [target, 1])
            let value = table.cast(.float32)
            adjusted = (value.take(Tensor(lower, [target])) * (high.scalar(1) - high)
                        + value.take(Tensor(upper, [target])) * high).cast(table.dtype)
        }
        let offsets = (0..<side).flatMap { q in (0..<side).map { k in Int32(q - k + side - 1) } }
        return adjusted.take(Tensor(offsets, [side, side]))
    }

    private func clipEncode(_ sam: Tensor) throws -> Tensor {
        let table = weights["vision_model.embeddings.position_embedding.weight"]
        let clsPosition = table.slice(0, 0..<1).reshape(1, 1, 1024)
        let grid = table.slice(0, 1..<257).reshape(1, 16, 16, 1024)
        let gridPositions = grid.bicubic2x()
            .reshape(1, 1024, 1024)
        let cls = weights["vision_model.embeddings.class_embedding"].reshape(1, 1, 1024)
        let values = Tensor.join([cls, sam.reshape(1, 1024, 1024)], axis: 1)
        let positions = Tensor.join([clsPosition, gridPositions], axis: 1)
        var hidden = weights.layerNorm(values + positions, "vision_model.pre_layrnorm")
        for layer in 0..<ModelConfiguration.clipDepth {
            try checkCancelled()
            let key = "vision_model.transformer.layers.\(layer)"
            let x = weights.layerNorm(hidden, key + ".layer_norm1")
            let packed = weights.linear(x, key + ".self_attn.qkv_proj", bias: true)
            let q = clipHeads(packed, 0)
            let k = clipHeads(packed, 1)
            let v = clipHeads(packed, 2)
            let attention = Tensor.attention(q, k, v, scale: 0.125).transpose(0, 2, 1, 3).reshape(1, 1025, 1024)
            hidden = hidden + weights.linear(attention, key + ".self_attn.out_proj", bias: true)
            let up = weights.linear(weights.layerNorm(hidden, key + ".layer_norm2"), key + ".mlp.fc1", bias: true)
            let activated = up * (up.scalar(1.702) * up).sigmoid()
            hidden = hidden + weights.linear(activated, key + ".mlp.fc2", bias: true)
            hidden.eval()
        }
        return hidden
    }

    private func clipHeads(_ packed: Tensor, _ index: Int) -> Tensor {
        packed.slice(2, (index * 1024)..<((index + 1) * 1024))
            .reshape(1, 1025, 16, 64).transpose(0, 2, 1, 3)
    }
}
