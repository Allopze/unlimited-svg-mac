import Darwin
import Foundation
import MLX

struct GenerationOutput {
    private let started = ProcessInfo.processInfo.systemUptime
    private var first: Double?
    private var last: Double = 0
    private var count = 0
    private var lastUpdate: Double = 0
    private var lastPreview: Double = -1
    private var guardrail = RepeatGuard()
    private var repetition: RepeatGuard.Hit?
    private var closingTag = ClosingTag()
    private var scannedBytes = 0
    var bytes: [UInt8] = []

    mutating func record(update: (InferenceUpdate) -> Void) -> Bool {
        last = ProcessInfo.processInfo.systemUptime
        if first == nil { first = last }
        count += 1
        let foundEnd = closingTag.feed(bytes[scannedBytes...])
        scannedBytes = bytes.count
        let elapsed = last - started
        let shouldStream = elapsed - lastUpdate >= 0.18
        guard foundEnd || shouldStream else { return false }
        let raw = String(decoding: bytes, as: UTF8.self)
        if foundEnd, SVGDocument(raw: raw).complete { return true }
        guard shouldStream else { return false }
        lastUpdate = elapsed
        repetition = guardrail.feed(raw)
        guard repetition == nil else { return true }
        let preview = elapsed - lastPreview >= 0.65 ? SVGDocument(raw: raw) : nil
        if preview != nil { lastPreview = elapsed }
        update(.streaming(raw, metrics(elapsed: elapsed, memory: false), preview))
        return false
    }

    func finish(stopped: Bool) -> InferenceResult {
        let stats = metrics(elapsed: first == nil && stopped ? 0 : ProcessInfo.processInfo.systemUptime - started,
                            memory: first != nil)
        if let repetition {
            let prefix = bytes.prefix(repetition.offset)
            let partial = prefix.lastIndex(of: 62).map { String(decoding: prefix[...$0], as: UTF8.self) } ?? ""
            return InferenceResult(status: .repetition, document: .init(raw: partial), metrics: stats)
        }
        let document = SVGDocument(raw: String(decoding: bytes, as: UTF8.self))
        let status: InferenceResult.Status = document.complete ? .complete : stopped ? .stopped : .incomplete
        return InferenceResult(status: status, document: document, metrics: stats)
    }

    private func metrics(elapsed: Double, memory: Bool) -> InferenceMetrics {
        var usage = rusage()
        let rss = memory && getrusage(RUSAGE_SELF, &usage) == 0 ? Int64(usage.ru_maxrss) : nil
        return InferenceMetrics(tokens: count, elapsed: elapsed,
                                tps: first.map { Double(count - 1) / max(last - $0, 0.01) } ?? 0,
                                firstToken: first.map { $0 - started },
                                peakBytes: memory ? Int64(Memory.peakMemory) : nil, rssBytes: rss)
    }
}

// Scan only new bytes so tags split across tokens also stop generation.
struct ClosingTag {
    private static let prefix = Array("</svg".utf8)
    private var matched = 0

    mutating func feed(_ bytes: ArraySlice<UInt8>) -> Bool {
        var found = false
        for byte in bytes {
            if matched == Self.prefix.count {
                if byte == 62 { found = true }
                if [9, 10, 13, 32].contains(byte) { continue }
            } else if Self.prefix[matched] == byte {
                matched += 1
                continue
            }
            matched = byte == Self.prefix[0] ? 1 : 0
        }
        return found
    }
}
