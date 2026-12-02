import Foundation
import MLX

struct ModelConfiguration {
    enum Precision: String {
        case q8, bf16
    }
    static let canvas = 2048
    static let imageID = 128815
    static let visualCount = 32 * 33 + 1
    static let context = 32768
    static let hidden = 1280
    static let vocabulary = 129280
    static let decoderDepth = 12
    static let samDepth = 12
    static let clipDepth = 24
    static let globalBlocks: Set<Int> = [2, 5, 8, 11]

    static func validate(_ folder: URL) throws -> Precision {
        let file = folder.appendingPathComponent("config.json")
        let object = try JSONSerialization.jsonObject(with: Data(contentsOf: file))
        guard let config = object as? [String: Any],
              let text = config["language_config"] as? [String: Any],
              let version = config["unlimited_svg_mlx"] as? [String: Any],
              let name = version["precision"] as? String,
              let precision = Precision(rawValue: name),
              let projector = config["projector_config"] as? [String: Any],
              let vision = config["vision_config"] as? [String: Any],
              let width = vision["width"] as? [String: [String: Any]],
              let sam = width["sam_vit_b"], let clip = width["clip-l-14-224"] else {
            throw NativeInferenceError("config.json is missing required model sections")
        }
        var mismatches: [String] = []
        func check(_ group: String, _ found: [String: Any], _ expected: [String: Any],
                   allowDefaults: Bool = false) {
            for (key, value) in expected.sorted(by: { $0.key < $1.key }) {
                if allowDefaults, found[key] == nil { continue }
                if !(value as! NSObject).isEqual(found[key]) {
                    mismatches.append("\(group).\(key) expected \(value), got \(found[key].map(String.init(describing:)) ?? "missing")")
                }
            }
        }
        check("model", config, [
            "model_type": "deepseek_vl_v2" as NSString, "tile_tag": "2D" as NSString,
            "global_view_pos": "head" as NSString, "torch_dtype": "bfloat16" as NSString,
        ])
        let decoder: [String: Any] = [
            "use_mla": NSNumber(value: false), "hidden_size": NSNumber(value: hidden),
            "vocab_size": NSNumber(value: vocabulary), "num_hidden_layers": NSNumber(value: decoderDepth),
            "num_attention_heads": 10, "num_key_value_heads": 10, "intermediate_size": 6848,
            "n_routed_experts": 64, "n_shared_experts": 2, "num_experts_per_tok": 6,
            "moe_intermediate_size": 896, "first_k_dense_replace": 1, "topk_method": "greedy" as NSString,
            "n_group": 1, "topk_group": 1, "qk_nope_head_dim": 0, "bos_token_id": 0, "eos_token_id": 1,
            "max_position_embeddings": NSNumber(value: context),
        ]
        check("language", text, decoder)
        check("model", config, decoder, allowDefaults: true)
        check("language", text, [
            "rope_theta": 10000, "rope_traditional": NSNumber(value: false),
            "rope_scaling": NSNull(), "attention_bias": NSNumber(value: false),
            "rms_norm_eps": 0.000001, "moe_layer_freq": 1, "routed_scaling_factor": 1,
            "scoring_func": "softmax" as NSString,
        ], allowDefaults: true)
        check("checkpoint", version, ["format_version": 1])
        if precision == .q8 {
            check("quantization", config["quantization"] as? [String: Any] ?? [:],
                  ["bits": 8, "group_size": 64, "mode": "affine" as NSString])
        } else if config["quantization"] != nil {
            mismatches.append("BF16 checkpoints must contain unquantized weights")
        }
        check("projector", projector, ["input_dim": 2048, "n_embed": 1280, "projector_type": "linear" as NSString])
        check("vision", vision, ["image_size": 1024, "model_name": "deeplip_b_l" as NSString])
        check("SAM", sam, ["width": 768, "heads": 12, "layers": 12,
                           "global_attn_indexes": globalBlocks.sorted() as NSArray,
                           "downsample_channels": [512, 1024] as NSArray])
        check("CLIP", clip, ["width": 1024, "heads": 16, "layers": 24, "patch_size": 14, "image_size": 224])
        guard mismatches.isEmpty else {
            throw NativeInferenceError("Unsupported checkpoint configuration\n" + mismatches.joined(separator: "\n"))
        }
        return precision
    }
}

struct TensorSpec: Equatable, CustomStringConvertible {
    let dtype: String
    let shape: [Int]
    var description: String { "\(dtype) \(shape)" }
}

struct Checkpoint {
    struct Index: Decodable { let weight_map: [String: String] }
    struct Header: Decodable {
        let dtype: String
        let shape: [Int]
        let data_offsets: [Int]
        var spec: TensorSpec { TensorSpec(dtype: dtype, shape: shape) }
    }
    struct Inventory {
        let precision: ModelConfiguration.Precision
        let assignments: [String: [String]]
        let specs: [String: TensorSpec]
        let bytes: UInt64
    }
    static let dormantWeight = "vision_model.embeddings.patch_embedding.weight"

    static func schema(_ precision: ModelConfiguration.Precision) -> [String: TensorSpec] {
        var specs: [String: TensorSpec] = [:]
        func add(_ key: String, _ shape: [Int], _ dtype: String = "BF16") {
            specs[key] = TensorSpec(dtype: dtype, shape: shape)
        }
        func linear(_ key: String, _ input: Int, _ output: Int, bias: Bool = false, experts: Int? = nil) {
            let axes = (experts.map { [$0] } ?? []) + [output]
            if precision == .q8 {
                add(key + ".weight", axes + [input / 4], "U32")
                add(key + ".scales", axes + [input / 64])
                add(key + ".biases", axes + [input / 64])
            } else {
                add(key + ".weight", axes + [input])
            }
            if bias { add(key + ".bias", axes) }
        }
        func norm(_ key: String, _ width: Int, bias: Bool = true) {
            add(key + ".weight", [width])
            if bias { add(key + ".bias", [width]) }
        }
        func mlp(_ key: String, _ width: Int, experts: Int? = nil) {
            linear(key + ".gate_proj", 1280, width, experts: experts)
            linear(key + ".up_proj", 1280, width, experts: experts)
            linear(key + ".down_proj", width, 1280, experts: experts)
        }

        linear("language_model.lm_head", 1280, 129280)
        linear("language_model.model.embed_tokens", 1280, 129280)
        norm("language_model.model.norm", 1280, bias: false)
        for layer in 0..<ModelConfiguration.decoderDepth {
            let key = "language_model.model.layers.\(layer)"
            norm(key + ".input_layernorm", 1280, bias: false)
            norm(key + ".post_attention_layernorm", 1280, bias: false)
            for projection in ["q_proj", "k_proj", "v_proj", "o_proj"] {
                linear(key + ".self_attn." + projection, 1280, 1280)
            }
            if layer == 0 { mlp(key + ".mlp", 6848) }
            else {
                add(key + ".mlp.gate.weight", [64, 1280])
                mlp(key + ".mlp.shared_experts", 1792)
                mlp(key + ".mlp.switch_mlp", 896, experts: 64)
            }
        }
        add("sam_model.pos_embed", [1, 64, 64, 768])
        add("sam_model.patch_embed.proj.weight", [768, 16, 16, 3])
        add("sam_model.patch_embed.proj.bias", [768])
        add("sam_model.neck.0.weight", [256, 1, 1, 768])
        norm("sam_model.neck.1", 256)
        add("sam_model.neck.2.weight", [256, 3, 3, 256])
        norm("sam_model.neck.3", 256)
        add("sam_model.net_2.weight", [512, 3, 3, 256])
        add("sam_model.net_3.weight", [1024, 3, 3, 512])
        for layer in 0..<ModelConfiguration.samDepth {
            let key = "sam_model.blocks.\(layer)"
            norm(key + ".norm1", 768)
            norm(key + ".norm2", 768)
            linear(key + ".attn.qkv", 768, 2304, bias: true)
            linear(key + ".attn.proj", 768, 768, bias: true)
            let count = ModelConfiguration.globalBlocks.contains(layer) ? 127 : 27
            add(key + ".attn.rel_pos_h", [count, 64])
            add(key + ".attn.rel_pos_w", [count, 64])
            linear(key + ".mlp.lin1", 768, 3072, bias: true)
            linear(key + ".mlp.lin2", 3072, 768, bias: true)
        }
        add("vision_model.embeddings.class_embedding", [1024])
        add(dormantWeight, [1024, 14, 14, 3])
        add("vision_model.embeddings.position_embedding.weight", [257, 1024])
        norm("vision_model.pre_layrnorm", 1024)
        for layer in 0..<ModelConfiguration.clipDepth {
            let key = "vision_model.transformer.layers.\(layer)"
            norm(key + ".layer_norm1", 1024)
            norm(key + ".layer_norm2", 1024)
            linear(key + ".self_attn.qkv_proj", 1024, 3072, bias: true)
            linear(key + ".self_attn.out_proj", 1024, 1024, bias: true)
            linear(key + ".mlp.fc1", 1024, 4096, bias: true)
            linear(key + ".mlp.fc2", 4096, 1024, bias: true)
        }
        linear("projector.layers", 2048, 1280, bias: true)
        add("image_newline", [1280])
        add("view_separator", [1280])
        return specs
    }

    static func inspect(_ folder: URL) throws -> Inventory {
        let precision = try ModelConfiguration.validate(folder)
        let indexFile = folder.appendingPathComponent("model.safetensors.index.json")
        let index = try JSONDecoder().decode(Index.self, from: Data(contentsOf: indexFile)).weight_map
        var shards: [String: [String]] = [:]
        for (key, file) in index {
            guard file.range(of: #"^model-[0-9]{5}-of-[0-9]{5}\.safetensors$"#, options: .regularExpression) != nil else {
                throw NativeInferenceError("Invalid shard file name for \(key): \(file)")
            }
            shards[file, default: []].append(key)
        }
        let actualFiles = try FileManager.default.contentsOfDirectory(atPath: folder.path)
            .filter { $0.hasSuffix(".safetensors") }
        var problems: [String] = []
        var specs: [String: TensorSpec] = [:]
        var bytes: UInt64 = 0
        for extra in Set(actualFiles).subtracting(shards.keys).sorted() {
            problems.append("Unused shard: \(extra)")
        }
        for (file, expectedKeys) in shards.sorted(by: { $0.key < $1.key }) {
            try Task.checkCancellation()
            guard actualFiles.contains(file) else {
                problems.append("Missing shard: \(file)")
                continue
            }
            let (headers, size) = try readShard(folder.appendingPathComponent(file))
            bytes += size
            for key in Set(expectedKeys).subtracting(headers.keys).sorted() {
                problems.append("Missing from \(file): \(key)")
            }
            for (key, header) in headers {
                if index[key] != file { problems.append("Unindexed or misplaced in \(file): \(key)") }
                if specs.updateValue(header.spec, forKey: key) != nil { problems.append("Duplicate tensor: \(key)") }
            }
        }
        let expected = schema(precision)
        for (key, spec) in expected {
            guard let actual = specs[key] else {
                problems.append("Missing required tensor: \(key)")
                continue
            }
            if actual != spec { problems.append("Mismatch: \(key), expected \(spec), got \(actual)") }
        }
        for key in Set(specs.keys).subtracting(expected.keys) { problems.append("Unused tensor: \(key)") }
        guard problems.isEmpty else { throw NativeInferenceError(problems.sorted().joined(separator: "\n")) }
        return Inventory(precision: precision, assignments: shards, specs: specs, bytes: bytes)
    }

    static func readShard(_ file: URL) throws -> ([String: Header], UInt64) {
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        let fileSize = try handle.seekToEnd()
        try handle.seek(toOffset: 0)
        guard let prefix = try handle.read(upToCount: 8), prefix.count == 8 else {
            throw NativeInferenceError("Truncated shard: \(file.lastPathComponent)")
        }
        let length = prefix.withUnsafeBytes { UInt64(littleEndian: $0.loadUnaligned(as: UInt64.self)) }
        guard length <= 100_000_000, length <= fileSize - 8,
              let json = try handle.read(upToCount: Int(length)), json.count == Int(length) else {
            throw NativeInferenceError("Invalid shard header size: \(file.lastPathComponent)")
        }
        guard var object = try JSONSerialization.jsonObject(with: json) as? [String: Any] else {
            throw NativeInferenceError("Invalid shard header: \(file.lastPathComponent)")
        }
        object.removeValue(forKey: "__metadata__")
        let headers = try JSONDecoder().decode([String: Header].self, from: JSONSerialization.data(withJSONObject: object))
        let payload = fileSize - length - 8
        var offsets: [(Range<Int>, String)] = []
        for (key, header) in headers {
            let elementBytes: Int = switch header.dtype {
            case "BF16": 2
            case "U32": 4
            default: 0
            }
            var total = elementBytes
            for dimension in header.shape {
                let (product, overflow) = total.multipliedReportingOverflow(by: dimension)
                guard dimension > 0, !overflow else { throw NativeInferenceError("Invalid shape for \(key)") }
                total = product
            }
            let bounds = header.data_offsets
            guard elementBytes > 0, bounds.count == 2, bounds[0] >= 0, bounds[1] >= bounds[0],
                  UInt64(bounds[1]) <= payload, bounds[1] - bounds[0] == total else {
                throw NativeInferenceError("Invalid \(header.dtype) data range for \(key) in \(file.lastPathComponent)")
            }
            offsets.append((bounds[0]..<bounds[1], key))
        }
        var end = 0
        for (range, key) in offsets.sorted(by: { $0.0.lowerBound < $1.0.lowerBound }) {
            guard range.lowerBound == end else { throw NativeInferenceError("Gap or overlap at \(key)") }
            end = range.upperBound
        }
        guard UInt64(end) == payload else { throw NativeInferenceError("Unexpected trailing shard data in \(file.lastPathComponent)") }
        return (headers, fileSize)
    }

    let weights: [String: Tensor]
    let routers: [Tensor]
    let precision: ModelConfiguration.Precision

    init(_ folder: URL, inventory: Inventory, check: () throws -> Void) throws {
        precision = inventory.precision
        var weights: [String: Tensor] = [:]
        for (file, keys) in inventory.assignments.sorted(by: { $0.key < $1.key }) {
            try check()
            let shard = try MLX.loadArrays(url: folder.appendingPathComponent(file))
            guard shard.count == keys.count else { throw NativeInferenceError("Loaded count differs for \(file)") }
            for key in keys {
                try check()
                guard let loaded = shard[key], let spec = inventory.specs[key] else {
                    throw NativeInferenceError("Missing loaded tensor: \(key)")
                }
                let value = Tensor(loaded)
                guard value.shape == spec.shape, value.dtype == (spec.dtype == "U32" ? .uint32 : .bfloat16) else {
                    throw NativeInferenceError("Loaded shape or dtype differs for \(key)")
                }
                value.eval()
                try check()
                weights[key] = value
            }
        }
        self.weights = weights
        routers = try (1..<ModelConfiguration.decoderDepth).map { layer in
            let name = "language_model.model.layers.\(layer).mlp.gate.weight"
            guard let weight = weights[name] else { throw NativeInferenceError("Missing \(name)") }
            let router = weight.cast(.float32).transpose(1, 0)
            router.eval()
            return router
        }
    }

    subscript(_ name: String) -> Tensor {
        // Every consumer uses names derived from the validated architecture.
        guard let weight = weights[name] else { preconditionFailure("Unregistered tensor: \(name)") }
        return weight
    }

    func layerNorm(_ x: Tensor, _ key: String, eps: Float = 1e-5) -> Tensor {
        Tensor(MLXFast.layerNorm(x.value, weight: self[key + ".weight"].value,
                                 bias: self[key + ".bias"].value, eps: eps))
    }

    func rmsNorm(_ x: Tensor, _ key: String) -> Tensor {
        Tensor(MLXFast.rmsNorm(x.value, weight: self[key + ".weight"].value, eps: 1e-6))
    }

    func conv(_ x: Tensor, _ key: String, stride: Int = 1, pad: Int = 0, bias: Bool = false) -> Tensor {
        let result = Tensor(MLX.conv2d(x.value, self[key + ".weight"].value,
                                       stride: IntOrPair(stride), padding: IntOrPair(pad)))
        return bias ? result + self[key + ".bias"] : result
    }

    func linear(_ x: Tensor, _ key: String, bias: Bool = false) -> Tensor {
        let weight = self[key + ".weight"]
        let result: Tensor
        if precision == .q8 {
            result = Tensor(MLX.quantizedMM(x.value, weight.value, scales: self[key + ".scales"].value,
                                           biases: self[key + ".biases"].value, groupSize: 64, bits: 8))
        } else {
            let transposed = weight.transpose(1, 0)
            // Match the reference affine projection's fused BF16 bias addition.
            if bias { return Tensor(MLX.addMM(self[key + ".bias"].value, x.value, transposed.value)) }
            result = x.matmul(transposed)
        }
        return bias ? result + self[key + ".bias"] : result
    }

    func experts(_ x: Tensor, _ key: String, routes: Tensor, sorted: Bool) -> Tensor {
        let weight = self[key + ".weight"]
        if precision == .q8 {
            return Tensor(MLX.gatherQuantizedMM(x.value, weight.value, scales: self[key + ".scales"].value,
                                                biases: self[key + ".biases"].value, rhsIndices: routes.value,
                                                groupSize: 64, bits: 8, sortedIndices: sorted))
        }
        return Tensor(MLX.gatherMM(x.value, weight.transpose(0, 2, 1).value,
                                   rhsIndices: routes.value, sortedIndices: sorted))
    }

    func embed(_ ids: Tensor) -> Tensor {
        let key = "language_model.model.embed_tokens"
        let weight = self[key + ".weight"].take(ids)
        if precision == .bf16 { return weight }
        let scales = self[key + ".scales"].take(ids)
        let biases = self[key + ".biases"].take(ids)
        return Tensor(MLX.dequantized(weight.value, scales: scales.value, biases: biases.value,
                                      groupSize: 64, bits: 8))
    }
}
