import Foundation
import MLX

struct Tensor {
    let value: MLXArray

    init(_ value: MLXArray) { self.value = value }
    init(_ values: [UInt8], _ dims: [Int]) { self.init(MLXArray(values, dims)) }
    init(_ values: [Int32], _ dims: [Int]) { self.init(MLXArray(values, dims)) }
    init(_ values: [Float], _ dims: [Int]) { self.init(MLXArray(values, dims)) }

    static func zeros(_ dims: [Int], _ dtype: DType) -> Tensor {
        Tensor(MLXArray.zeros(dims, dtype: dtype))
    }

    var shape: [Int] { value.shape }
    var dtype: DType { value.dtype }
    func dim(_ axis: Int) -> Int { value.dim(axis) }
    func eval() { value.eval() }
    func asyncEval() { MLX.asyncEval([value]) }
    var int: Int { value.item(Int.self) }
    func cast(_ dtype: DType) -> Tensor { Tensor(value.asType(dtype)) }
    func scalar(_ value: Float) -> Tensor { Tensor(MLXArray(value, dtype: dtype)) }
    func reshape(_ dims: Int...) -> Tensor { reshape(dims) }
    func reshape(_ dims: [Int]) -> Tensor { Tensor(value.reshaped(dims)) }
    func transpose(_ axes: Int...) -> Tensor { Tensor(value.transposed(axes: axes)) }
    func broadcast(_ dims: Int...) -> Tensor { Tensor(MLX.broadcast(value, to: dims)) }
    func slice(_ axis: Int, _ range: Range<Int>) -> Tensor {
        Tensor(value[indices(before: axis, range: range)])
    }
    func assign(_ axis: Int, _ start: Int, from source: Tensor) {
        value[indices(before: axis, range: start..<(start + source.dim(axis)))] = source.value
    }
    private func indices(before axis: Int, range: Range<Int>) -> [any MLXArrayIndex] {
        let resolved = axis < 0 ? value.ndim + axis : axis
        var indices: [any MLXArrayIndex] = (0..<resolved).map { 0..<dim($0) }
        indices.append(range)
        return indices
    }
    func pad(_ axis: Int, _ count: Int) -> Tensor {
        let widths = (0..<value.ndim).map { IntOrPair((0, $0 == axis ? count : 0)) }
        return Tensor(MLX.padded(value, widths: widths))
    }
    static func join(_ values: [Tensor], axis: Int) -> Tensor {
        Tensor(MLX.concatenated(values.map(\.value), axis: axis))
    }
    static func + (lhs: Tensor, rhs: Tensor) -> Tensor { Tensor(lhs.value + rhs.value) }
    static func - (lhs: Tensor, rhs: Tensor) -> Tensor { Tensor(lhs.value - rhs.value) }
    static func * (lhs: Tensor, rhs: Tensor) -> Tensor { Tensor(lhs.value * rhs.value) }
    func matmul(_ rhs: Tensor) -> Tensor { Tensor(MLX.matmul(value, rhs.value)) }
    func take(_ indices: Tensor, axis: Int = 0) -> Tensor { Tensor(value.take(indices.value, axis: axis)) }
    func takeAlong(_ indices: Tensor, axis: Int) -> Tensor { Tensor(MLX.takeAlong(value, indices.value, axis: axis)) }
    func sum(_ axis: Int) -> Tensor { Tensor(value.sum(axis: axis)) }
    func argmax() -> Tensor { Tensor(value.argMax(axis: -1)) }
    func argsort() -> Tensor { Tensor(MLX.argSort(value, axis: -1)) }
    func argpartition(_ k: Int) -> Tensor { Tensor(MLX.argPartition(value, kth: k, axis: -1)) }
    func softmax() -> Tensor { Tensor(MLX.softmax(value, axis: -1, precise: true)) }
    func sigmoid() -> Tensor { Tensor(MLX.sigmoid(value)) }
    func swiglu(_ up: Tensor) -> Tensor { Tensor(Self.swiglu(value, up.value)) }
    func gelu() -> Tensor { Tensor(Self.gelu(value)) }
    func rope(_ dims: Int, offset: Int, base: Float = 10000, scale: Float = 1) -> Tensor {
        Tensor(MLXFast.RoPE(value, dimensions: dims, traditional: false, base: base, scale: scale, offset: offset))
    }
    func einsum(_ equation: String, _ rhs: Tensor) -> Tensor { Tensor(MLX.einsum(equation, value, rhs.value)) }
    static func attention(_ q: Tensor, _ k: Tensor, _ v: Tensor, scale: Float,
                          mask: Tensor? = nil, causal: Bool = false) -> Tensor {
        let mode = mask.map { MLXFast.ScaledDotProductAttentionMaskMode.array($0.value) } ?? (causal ? .causal : .none)
        return Tensor(MLXFast.scaledDotProductAttention(queries: q.value, keys: k.value, values: v.value,
                                                      scale: scale, mask: mode))
    }
    private static let swiglu = MLX.compile(shapeless: true) { (gate: MLXArray, up: MLXArray) in
        gate * MLX.sigmoid(gate) * up
    }
    private static let gelu = MLX.compile(shapeless: true) { (x: MLXArray) in
        x * (1 + MLX.erf(x / sqrtf(2))) / 2
    }
    private static let normalize = MLX.compile(shapeless: true) { (x: MLXArray) in
        ((x.asType(.float32) / 255.0 - 0.5) * 2.0).asType(.bfloat16)
    }
    func normalizedPixels() -> Tensor { Tensor(Self.normalize(value)) }

    // Same half-pixel taps and boundary renormalization as MLX-VLM for the
    // exact 2x expansion of the SAM and CLIP position tables.
    func bicubic2x() -> Tensor {
        let side = dim(1), channels = dim(3), target = side * 2
        let result = Self.bicubicKernel(
            [value.asType(.float32), MLXArray([Int32(side), Int32(channels)])],
            grid: (target * target * channels, 1, 1), threadGroup: (256, 1, 1),
            outputShapes: [[1, target, target, channels]], outputDTypes: [.float32]
        )
        return Tensor(result[0].asType(dtype))
    }

    private static let bicubicKernel = MLXFast.metalKernel(
        name: "svg_bicubic2x", inputNames: ["input", "size"], outputNames: ["output"], source: """
        const uint i = thread_position_in_grid.x;
        const int src = size[0], channels = size[1], dst = src * 2;
        if (i >= uint(dst * dst * channels)) return;
        const int channel = i % channels;
        const int xo = (i / channels) % dst, yo = i / (channels * dst);
        const float x = ((float(xo) + 0.5f) / dst) * src - 0.5f;
        const float y = ((float(yo) + 0.5f) / dst) * src - 0.5f;
        float result = 0.0f, sum = 0.0f;
        for (int sy = max(0, int(floor(y - 2)) + 1); sy < min(src, int(floor(y + 2)) + 1); ++sy) {
            for (int sx = max(0, int(floor(x - 2)) + 1); sx < min(src, int(floor(x + 2)) + 1); ++sx) {
                const float weight = cubic(float(sy) - y) * cubic(float(sx) - x);
                result += input[(sy * src + sx) * channels + channel] * weight;
                sum += weight;
            }
        }
        output[i] = sum > 1e-8f ? result / sum : result;
        """, header: """
        float cubic(float t) {
            const float a = -0.5f;
            const float x = fabs(t), x2 = x * x, x3 = x2 * x;
            if (x <= 1.0f) return (a + 2.0f) * x3 - (a + 3.0f) * x2 + 1.0f;
            if (x < 2.0f) return a * x3 - 5.0f * a * x2 + 8.0f * a * x - 4.0f * a;
            return 0.0f;
        }
        """)
}

struct NativeInferenceError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}
