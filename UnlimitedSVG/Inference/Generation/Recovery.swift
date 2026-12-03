import Foundation
import MLX

/// Scans bounded suffixes on token cadence, independently of UI updates.
struct GenerationLoop {
    static let interval = 16
    private static let window = 1_536

    // byteEnds[0] is zero. byteEnds[n] is the end of the first n tokens.
    static func start(tokens: [Int], byteEnds: [Int], bytes: [UInt8]) -> Int? {
        guard tokens.count >= interval, tokens.count.isMultiple(of: interval) else { return nil }
        let tail = Array(tokens.suffix(window).reversed())
        let matches = reversedMatches(tail, maxPeriod: min(256, tail.count / 6))
        for period in matches.indices.dropFirst() {
            let repeated = matches[period]
            guard repeated >= period * (period < 5 ? 15 : 7) else { continue }
            let end = tokens.count
            let start = end - period - repeated
            if byteEnds[end] == byteEnds[start] { return start }
            let block = String(decoding: bytes[byteEnds[end - 2 * period]..<byteEnds[end]], as: UTF8.self)
            if block.contains(/<(?:path|use|rect|circle|ellipse|line|polyline|polygon|text)\b/) {
                return start
            }
            // Short attribute/token cycles can occur inside an unfinished drawing element.
            let evidence = bytes[byteEnds[start]..<byteEnds[end]]
            if evidence.count >= 64, !evidence.contains(62), block.contains(/[0-9]/),
               let open = bytes[..<byteEnds[start]].lastIndex(where: { $0 == 60 || $0 == 62 }),
               bytes[open..<min(open + 6, bytes.count)].starts(with: "<path ".utf8) {
                return start
            }
        }

        // Compare emitted elements even if whitespace, attribute ordering or tokenization vary.
        // Retain coordinates, transforms, paint and references in the comparison.
        guard bytes.count >= 192, tokens.count.isMultiple(of: 64) else { return nil }
        var base = max(0, bytes.count - 8_192)
        while base < bytes.count, bytes[base] & 0xc0 == 0x80 { base += 1 }
        let source = String(decoding: bytes[base...], as: UTF8.self)
        guard source.utf8.count == bytes.count - base else { return nil }
        let elements = source.matches(of: /<(?:path|use|rect|circle|ellipse|line|polyline|polygon)\b[^<>]*\/\s*>/)
        guard elements.count >= 12, let last = elements.last,
              !source[last.range.upperBound...].contains(">") else { return nil }
        let signatures = elements.map { element in
            let tag = element.output.prefix { !$0.isWhitespace && $0 != "/" }
            let attrs = element.output.matches(of: /([\w:-]+)\s*=\s*(?:"([^"]*)"|'([^']*)')/)
            return [String(tag)] + attrs.map { match in
                let key = String(match.1)
                let value = match.2 ?? match.3 ?? ""
                return key + "=" + value.split(whereSeparator: \.isWhitespace).joined(separator: " ")
            }.sorted()
        }
        let reversed = Array(signatures.reversed())
        let elementMatches = reversedMatches(reversed, maxPeriod: min(4, reversed.count / 12))
        for period in elementMatches.indices.dropFirst() where elementMatches[period] >= period * 11 {
            let count = period + elementMatches[period]
            let first = elements[elements.endIndex - count]
            let span = source[first.range.lowerBound..<last.range.upperBound]
            // Intervening groups can position otherwise identical leaf elements.
            guard span.filter({ $0 == "<" }).count == count else { continue }
            let offset = base + source[..<first.range.lowerBound].utf8.count
            return tokenBoundary(at: offset, in: byteEnds)
        }
        return nil
    }

    private static func reversedMatches<T: Equatable>(_ tail: [T], maxPeriod: Int) -> [Int] {
        guard maxPeriod > 0 else { return [] }
        var z = Array(repeating: 0, count: maxPeriod + 1)
        var left = 0
        var right = 0
        for i in 1...maxPeriod {
            if i < right { z[i] = min(right - i, z[i - left]) }
            while i + z[i] < tail.count, tail[z[i]] == tail[i + z[i]] { z[i] += 1 }
            if i + z[i] > right {
                left = i
                right = i + z[i]
            }
        }
        return z
    }

    private static func tokenBoundary(at offset: Int, in ends: [Int]) -> Int {
        var lower = 0
        var upper = ends.count - 1
        while lower < upper {
            let middle = (lower + upper + 1) / 2
            if ends[middle] <= offset { lower = middle } else { upper = middle - 1 }
        }
        return lower
    }
}

struct RecoveryPolicy: Sendable {
    let attempts: Int
    let strategies: [RecoverySampling]

    static let short = Self(attempts: 3, strategies: [
        .init(temperature: 0.15, topK: 8, topP: 0.85, penalty: 1.02, tokens: 16),
        .init(temperature: 0.30, topK: 12, topP: 0.90, penalty: 1.04, tokens: 24),
        .init(temperature: 0.45, topK: 24, topP: 0.93, penalty: 1.07, tokens: 32),
    ])

    static let wide = Self(attempts: 3, strategies: [
        .init(temperature: 0.55, topK: 32, topP: 0.94, penalty: 1.07, tokens: 48),
        .init(temperature: 0.65, topK: 40, topP: 0.95, penalty: 1.10, tokens: 80),
    ])

    static func standard(for precision: ModelConfiguration.Precision) -> Self {
        precision == .bf16 ? .wide : .short
    }

    func strategy(for attempt: Int) -> RecoverySampling {
        strategies[min(attempt - 1, strategies.count - 1)]
    }
}

struct RecoverySampling: Sendable {
    let temperature: Double
    let topK: Int
    let topP: Double
    let penalty: Float
    let tokens: Int

    func choose(logits: Tensor, recent: ArraySlice<Int>, excluding: Set<Int>, seed: inout UInt64) -> Tensor {
        let values = logits.cast(.float32).value.asArray(Float.self)
        let token = choose(values, recent: Set(recent), excluding: excluding, seed: &seed)
        return Tensor([Int32(token)], [1])
    }

    func choose(_ values: [Float], recent: Set<Int>, excluding: Set<Int>, seed: inout UInt64) -> Int {
        var best: [(id: Int, score: Float)] = []
        best.reserveCapacity(topK)
        for (id, logit) in values.enumerated() where logit.isFinite && !excluding.contains(id) {
            let score = recent.contains(id) ? (logit >= 0 ? logit / penalty : logit * penalty) : logit
            if best.count == topK, score <= best.last!.score { continue }
            let index = best.firstIndex { score > $0.score } ?? best.count
            if best.count == topK { best.removeLast() }
            best.insert((id, score), at: index)
        }
        guard let first = best.first else { return 1 }
        let weights = best.map { exp((Double($0.score) - Double(first.score)) / temperature) }
        let target = weights.reduce(0, +) * topP
        var mass = 0.0
        var count = 0
        while count < weights.count, mass < target {
            mass += weights[count]
            count += 1
        }
        seed &+= 0x9e3779b97f4a7c15
        var bits = seed
        bits = (bits ^ (bits >> 30)) &* 0xbf58476d1ce4e5b9
        bits = (bits ^ (bits >> 27)) &* 0x94d049bb133111eb
        var sample = Double((bits ^ (bits >> 31)) >> 11) * 0x1p-53 * mass
        for index in 0..<count {
            sample -= weights[index]
            if sample < 0 { return best[index].id }
        }
        return first.id
    }
}
