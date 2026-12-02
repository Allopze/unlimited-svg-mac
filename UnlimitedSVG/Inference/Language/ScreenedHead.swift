import MLX

// Swift port of the MIT-licensed greedy head from Anionex Unlimited-SVG-MLX.
struct ScreenedHead {
    private let source: [MLXArray]
    private let packed: MLXArray
    private let scales: MLXArray
    private let biases: MLXArray
    private let errors: MLXArray
    private let groupSize: Int
    private let kernels: (threshold: MLXFast.MLXFastKernel, rescore: MLXFast.MLXFastKernel)

    init(_ checkpoint: Checkpoint, checkCancelled: () throws -> Void) throws {
        let key = "language_model.lm_head"
        let weight = checkpoint[key + ".weight"].value
        let quantized = checkpoint.precision == .q8
        source = quantized ? [weight, checkpoint[key + ".scales"].value, checkpoint[key + ".biases"].value] : [weight]
        groupSize = quantized ? 32 : 64
        kernels = quantized ? Self.q8 : Self.bf16
        // Restrict temporary FP32 dequantization to one vocabulary block.
        // Quantization and residual norms operate independently on each row.
        var packedBlocks: [MLXArray] = []
        var scaleBlocks: [MLXArray] = []
        var biasBlocks: [MLXArray] = []
        var errorBlocks: [MLXArray] = []
        let count = ModelConfiguration.vocabulary
        for offset in stride(from: 0, to: count, by: 8192) {
            try checkCancelled()
            let rows = offset..<min(offset + 8192, count)
            let full: MLXArray
            if quantized {
                full = MLX.dequantized(weight[rows], scales: source[1][rows], biases: source[2][rows],
                                       groupSize: 64, bits: 8, dtype: .float32)
            } else {
                full = weight[rows].asType(.float32)
            }
            let proxy = MLX.quantized(full.asType(.bfloat16), groupSize: groupSize, bits: 4)
            guard let proxyBiases = proxy.biases else { throw NativeInferenceError("Screened head requires affine Q4 biases") }
            let approximation = MLX.dequantized(proxy.wq, scales: proxy.scales, biases: proxyBiases,
                                                groupSize: groupSize, bits: 4, dtype: .float32)
            let error = MLX.norm(full - approximation, axis: -1)
                + 0.03 * (MLX.norm(full, axis: -1) + MLX.norm(approximation, axis: -1))
            MLX.eval(proxy.wq, proxy.scales, proxyBiases, error)
            packedBlocks.append(proxy.wq)
            scaleBlocks.append(proxy.scales)
            biasBlocks.append(proxyBiases)
            errorBlocks.append(error)
        }
        packed = MLX.concatenated(packedBlocks)
        scales = MLX.concatenated(scaleBlocks)
        biases = MLX.concatenated(biasBlocks)
        errors = MLX.concatenated(errorBlocks)
        MLX.eval(packed, scales, biases, errors)
    }

    func greedy(_ hidden: Tensor) -> Tensor {
        let h = hidden.value.reshaped(1280)
        let estimate = MLX.quantizedMM(h.reshaped(1, 1280), packed, scales: scales, biases: biases,
                                        groupSize: groupSize, bits: 4).reshaped(-1).asType(.float32)
        let winner = estimate.argMax().reshaped(1)
        // Bound the residual dot product by ||h|| * ||original - proxy|| and retain
        // the reference's margin for affine arithmetic and BF16 rounding.
        let upper = estimate + MLX.norm(h.asType(.float32), axis: -1) * errors + 0.01 * MLX.abs(estimate) + 0.01
        let threshold = kernels.threshold(
            [h, winner] + source, grid: (32, 1, 1), threadGroup: (32, 1, 1),
            outputShapes: [[1]], outputDTypes: [.float32]
        )[0]
        let n = ModelConfiguration.vocabulary
        let scores = kernels.rescore(
            [h, upper, threshold] + source, grid: (n, 1, 1), threadGroup: (256, 1, 1),
            outputShapes: [[n]], outputDTypes: [.float32]
        )[0]
        return Tensor(scores.argMax().reshaped(1))
    }

    private static let q8 = makeKernels(suffix: "q8", names: ["weights", "scales", "biases"], weight: """
        float((weights[row * 320 + i / 4] >> (8 * (i % 4))) & 255)
        * float(scales[row * 20 + i / 64]) + float(biases[row * 20 + i / 64])
        """)
    private static let bf16 = makeKernels(suffix: "bf16", names: ["weights"], weight: "float(weights[row * 1280 + i])")

    private static func makeKernels(suffix: String, names: [String], weight: String)
        -> (threshold: MLXFast.MLXFastKernel, rescore: MLXFast.MLXFastKernel) {
        let score = """
            float accum = 0.0f;
            for (uint i = lane; i < 1280; i += 32) {
                float w = \(weight);
                accum = fma(w, float(hidden[i]), accum);
            }
            float logit = float(bfloat(simd_sum(accum)));
            """

        let threshold = MLXFast.metalKernel(
            name: "svg_screened_threshold_\(suffix)",
            inputNames: ["hidden", "index"] + names, outputNames: ["result"],
            source: """
                uint lane = thread_position_in_grid.x, row = index[0];
                \(score)
                if (lane == 0) result[0] = logit;
                """
        )
        let rescore = MLXFast.metalKernel(
            name: "svg_screened_rescore_\(suffix)",
            inputNames: ["hidden", "upper", "threshold"] + names, outputNames: ["result"],
            source: """
                uint id = thread_position_in_grid.x, lane = id % 32;
                bool candidate = upper[id] >= threshold[0];
                float value = -INFINITY;
                // Each SIMD group cooperates on one surviving vocabulary row at a time.
                for (uint next = simd_min(candidate ? lane : 32u); next < 32;
                          next = simd_min(candidate ? lane : 32u)) {
                    uint row = id - lane + next;
                    \(score)
                    if (lane == next) {
                        value = logit;
                        candidate = false;
                    }
                }
                result[id] = value;
                """
        )
        return (threshold, rescore)
    }
}
