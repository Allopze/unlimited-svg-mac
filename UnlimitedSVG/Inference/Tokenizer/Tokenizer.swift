import Foundation

// Local byte-level BPE for the exact tokenizer family used by this checkpoint.
struct SVGTokenizer {
    private struct Added: Decodable {
        let id: Int
        let content: String
        let special: Bool
        let single_word: Bool
        let lstrip: Bool
        let rstrip: Bool
        let normalized: Bool
    }

    private struct Pair: Hashable {
        let left: String
        let right: String
    }

    private let encoding: [Unicode.Scalar]
    private let decoding: [Unicode.Scalar: UInt8]
    private let vocab: [String: Int]
    private let inverse: [Int: String]
    private let added: [String: Int]
    private let special: Set<Int>
    let recoveryExcludedIDs: Set<Int>
    private let splits: [NSRegularExpression]
    private let addedPattern: NSRegularExpression
    private let ranks: [Pair: Int]

    init(folder: URL) throws {
        let data = try Data(contentsOf: folder.appendingPathComponent("tokenizer.json"))
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let model = root["model"] as? [String: Any], model["type"] as? String == "BPE",
              model["byte_fallback"] as? Bool == false, model["dropout"] is NSNull,
              let vocab = model["vocab"] as? [String: Int],
              let pre = root["pre_tokenizer"] as? [String: Any],
              let steps = pre["pretokenizers"] as? [[String: Any]], steps.count == 4,
              steps.last?["type"] as? String == "ByteLevel",
              steps.last?["add_prefix_space"] as? Bool == false, steps.last?["use_regex"] as? Bool == false,
              let normalizer = root["normalizer"] as? [String: Any],
              let normalizers = normalizer["normalizers"] as? [Any], normalizers.isEmpty,
              let decoder = root["decoder"] as? [String: Any], decoder["type"] as? String == "ByteLevel",
              let post = root["post_processor"] as? [String: Any],
              let single = post["single"] as? [[String: Any]], single.count == 2,
              let start = single[0]["SpecialToken"] as? [String: Any],
              start["id"] as? String == "<｜begin▁of▁sentence｜>", single[1]["Sequence"] != nil,
              let addedData = root["added_tokens"] else {
            throw NativeInferenceError("Unsupported tokenizer.json pipeline")
        }
        let specialTokens = try JSONDecoder().decode([Added].self, from: JSONSerialization.data(withJSONObject: addedData))
        guard !specialTokens.isEmpty, specialTokens.allSatisfy({ !$0.lstrip && !$0.rstrip && !$0.single_word }) else {
            throw NativeInferenceError("Unsupported added-token matching flags")
        }
        var added = [String: Int]()
        var byID = [Int: String]()
        for (token, id) in vocab {
            guard byID.updateValue(token, forKey: id) == nil else {
                throw NativeInferenceError("Duplicate tokenizer vocabulary ID \(id)")
            }
        }
        for token in specialTokens {
            added[token.content] = token.id
            byID[token.id] = token.content
        }
        guard added["<image>"] == ModelConfiguration.imageID,
              added["<｜begin▁of▁sentence｜>"] == 0, added["<｜end▁of▁sentence｜>"] == 1 else {
            throw NativeInferenceError("Unexpected BOS, EOS, or image token ID")
        }
        self.vocab = vocab
        self.added = added
        inverse = byID
        special = Set(specialTokens.filter(\.special).map(\.id))
        recoveryExcludedIDs = special.subtracting([1]).union([0, ModelConfiguration.imageID])
            .union((0..<ModelConfiguration.vocabulary).filter { byID[$0] == nil })
        let alternatives = added.keys.sorted { $0.utf8.count > $1.utf8.count }
            .map(NSRegularExpression.escapedPattern(for:))
        addedPattern = try NSRegularExpression(pattern: alternatives.joined(separator: "|"))
        splits = try steps.dropLast().map { step in
            guard step["type"] as? String == "Split", step["behavior"] as? String == "Isolated",
                  step["invert"] as? Bool == false,
                  let pattern = step["pattern"] as? [String: String], let regex = pattern["Regex"] else {
                throw NativeInferenceError("Unsupported tokenizer split rule")
            }
            return try NSRegularExpression(pattern: regex)
        }

        let merges: [[String]]
        if let rows = model["merges"] as? [[String]] { merges = rows }
        else if let rows = model["merges"] as? [String] {
            merges = rows.map { $0.split(separator: " ", omittingEmptySubsequences: false).map(String.init) }
        } else {
            throw NativeInferenceError("Missing tokenizer BPE merge table")
        }
        var ranks = [Pair: Int](minimumCapacity: merges.count)
        for (rank, pair) in merges.enumerated() {
            guard pair.count == 2 else { throw NativeInferenceError("Invalid BPE merge \(rank)") }
            ranks[Pair(left: pair[0], right: pair[1])] = rank
        }
        self.ranks = ranks

        let visible = Set(Array(33...126) + Array(161...172) + Array(174...255))
        var extra = 256
        var encoding: [Unicode.Scalar] = []
        for i in 0...255 {
            encoding.append(Unicode.Scalar(visible.contains(i) ? i : extra)!)
            if !visible.contains(i) { extra += 1 }
        }
        self.encoding = encoding
        decoding = Dictionary(uniqueKeysWithValues: encoding.enumerated().map { ($0.element, UInt8($0.offset)) })
    }

    func encode(_ text: String, withBOS: Bool = false) throws -> [Int32] {
        var ids: [Int32] = withBOS ? [0] : []
        for (part, isAdded) in split(text, at: addedPattern) {
            if isAdded, let id = added[part] { ids.append(Int32(id)); continue }
            var pieces = [part]
            for regex in splits {
                pieces = pieces.flatMap { split($0, at: regex).map(\.0) }
            }
            for piece in pieces {
                var symbols = piece.utf8.map { String(encoding[Int($0)]) }
                while symbols.count > 1 {
                    let neighbors = zip(symbols, symbols.dropFirst()).map(Pair.init)
                    guard let best = neighbors.enumerated().compactMap({ index, key in
                        ranks[key].map { (index, $0) }
                    }).min(by: { $0.1 < $1.1 })?.0 else { break }
                    let pair = neighbors[best]
                    var result: [String] = []
                    var i = 0
                    while i < symbols.count {
                        if i < neighbors.count, neighbors[i] == pair {
                            result.append(pair.left + pair.right)
                            i += 2
                        } else {
                            result.append(symbols[i])
                            i += 1
                        }
                    }
                    symbols = result
                }
                for s in symbols {
                    guard let id = vocab[s] else { throw NativeInferenceError("Missing byte BPE vocabulary entry") }
                    ids.append(Int32(id))
                }
            }
        }
        return ids
    }

    func decode(_ ids: [Int], skipSpecial: Bool = true) -> String {
        var bytes: [UInt8] = []
        for id in ids { appendBytes(for: id, skipSpecial: skipSpecial, to: &bytes) }
        return String(decoding: bytes, as: UTF8.self)
    }

    func appendBytes(for id: Int, skipSpecial: Bool = true, to bytes: inout [UInt8]) {
        guard (!skipSpecial || !special.contains(id)), let token = inverse[id] else { return }
        let mapped = token.unicodeScalars.compactMap { decoding[$0] }
        bytes.append(contentsOf: mapped.count == token.unicodeScalars.count ? mapped : Array(token.utf8))
    }

    private func split(_ text: String, at regex: NSRegularExpression) -> [(String, Bool)] {
        let source = text as NSString
        var pieces: [(String, Bool)] = []
        var end = 0
        for match in regex.matches(in: text, range: NSRange(location: 0, length: source.length)) {
            let range = match.range
            if range.location > end {
                pieces.append((source.substring(with: NSRange(location: end, length: range.location - end)), false))
            }
            pieces.append((source.substring(with: range), true))
            end = NSMaxRange(range)
        }
        if end < source.length { pieces.append((source.substring(from: end), false)) }
        return pieces
    }
}
