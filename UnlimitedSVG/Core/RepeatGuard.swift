import Foundation

public struct RepeatGuard: Sendable {
    public struct Hit: Equatable, Sendable {
        public enum Rule: Sendable { case lines, exact, numeric }
        public let offset: Int
        public let rule: Rule
    }

    private var checked = 0
    private var pending: Hit?
    public init() {}

    public mutating func feed(_ source: String) -> Hit? {
        let size = source.utf8.count
        if size < checked { self = .init() }
        guard size >= 1_500, size - checked >= 256 else { return nil }
        checked = size
        let tail = Array(source.utf8.suffix(8_192))
        let base = size - tail.count
        let normalized = tail.map { (48...57).contains($0) ? UInt8(48) : $0 }
        let detection: (Int, Hit.Rule)?
        if let start = Self.lineLoop(normalized) {
            detection = (start, .lines)
        } else if let start = Self.loop(tail, minPeriod: 64, repetitions: 4) {
            detection = (start, .exact)
        } else if let start = Self.loop(normalized, minPeriod: 48, repetitions: 40) {
            detection = (start, .numeric)
        } else {
            detection = nil
        }
        guard let (offset, rule) = detection else { pending = nil; return nil }
        let previous = pending
        let hit = Hit(offset: base + offset, rule: rule)
        pending = hit
        guard let previous, previous.rule == rule, abs(previous.offset - hit.offset) <= 2_048 else { return nil }
        pending = nil
        return Hit(offset: min(previous.offset, hit.offset), rule: rule)
    }

    // Z-matches on the reversed tail find repeated suffixes in linear time.
    private static func loop(_ bytes: [UInt8], minPeriod: Int, repetitions: Int) -> Int? {
        let count = bytes.count
        let maximum = min(2_048, count / repetitions)
        guard maximum >= minPeriod else { return nil }
        let reversed = Array(bytes.reversed())
        var z = Array(repeating: 0, count: count)
        var left = 0
        var right = 0
        for i in 1...maximum {
            if i < right { z[i] = min(right - i, z[i - left]) }
            while i + z[i] < count, reversed[z[i]] == reversed[i + z[i]] { z[i] += 1 }
            if i + z[i] > right { left = i; right = i + z[i] }
            guard i >= minPeriod, z[i] >= i * (repetitions - 1) else { continue }
            let block = String(decoding: reversed[..<i].reversed(), as: UTF8.self)
            if block.contains(/<(?:path|use|rect|circle|ellipse|line|polyline|polygon|text)\b/) ||
                block.wholeMatch(of: /[MmZzLlHhVvCcSsQqTtAa0-9eE+.,\-\s]+/) != nil {
                return count - i * (1 + z[i] / i)
            }
        }
        return nil
    }

    private static func lineLoop(_ bytes: [UInt8]) -> Int? {
        let lines = bytes.split(separator: 10, omittingEmptySubsequences: false)
        guard lines.count >= 40 else { return nil }
        let signatures = lines.map {
            String(decoding: $0, as: UTF8.self).split(whereSeparator: \.isWhitespace).joined(separator: " ")
        }
        let drawing = signatures.filter {
            $0.utf8.count >= 24 && $0.prefixMatch(of: /<(?:path|use|rect|circle|ellipse|line|polyline|polygon|text)\b/) != nil
        }
        let counts = Dictionary(drawing.map { ($0, 1) }, uniquingKeysWith: +)
        let dominant = Set(counts.filter { $0.value >= 40 }.keys)
        guard !dominant.isEmpty else { return nil }
        var start = signatures.count
        var votes = 0
        var gap = 0
        for index in signatures.indices.reversed() {
            if dominant.contains(signatures[index]) {
                votes += 1
                gap = 0
                start = index
            } else {
                gap += 1
                if gap > 2 { break }
            }
        }
        guard votes >= 40, Double(votes) / Double(signatures.count - start) >= 0.6 else { return nil }
        return lines[start].startIndex
    }
}
