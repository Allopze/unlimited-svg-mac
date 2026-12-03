import Foundation
import Metal
import MLX

struct GenerationOutput {
    enum Decision {
        case proceed, complete, rewind(Int)
    }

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
    private var byteEnds = [0]
    private var closingStates = [ClosingTag()]
    private var bestPartial: SVGDocument?
    private var exhausted = false
    private(set) var tokens: [Int] = []
    private(set) var recoveries = 0
    private var loops = 0
    var bytes: [UInt8] = []

    mutating func record(_ token: Int, adaptive: Bool, update: (InferenceUpdate) -> Void) -> Decision {
        last = ProcessInfo.processInfo.systemUptime
        if first == nil { first = last }
        count += 1
        let foundEnd = closingTag.feed(bytes[scannedBytes...])
        scannedBytes = bytes.count
        if adaptive {
            tokens.append(token)
            byteEnds.append(bytes.count)
            closingStates.append(closingTag)
        }
        let elapsed = last - started
        let shouldStream = elapsed - lastUpdate >= 0.18
        if foundEnd, SVGDocument(raw: raw).complete { return .complete }
        if adaptive, let start = GenerationLoop.start(tokens: tokens, byteEnds: byteEnds, bytes: bytes) {
            loops += 1
            return .rewind(start)
        }
        guard shouldStream else { return .proceed }
        lastUpdate = elapsed
        let raw = raw
        if !adaptive, let hit = guardrail.feed(raw) {
            repetition = hit
            loops += 1
            return .rewind(0)
        }
        let preview = elapsed - lastPreview >= 0.65 ? SVGDocument(raw: raw) : nil
        if preview != nil { lastPreview = elapsed }
        update(.streaming(raw, metrics(elapsed: elapsed, memory: false), preview))
        return .proceed
    }

    private var raw: String { String(decoding: bytes, as: UTF8.self) }

    mutating func rewind(to position: Int, exhausted: Bool, keepCurrent: Bool = false,
                         update: (InferenceUpdate) -> Void) {
        if keepCurrent { retain(SVGDocument(raw: raw)) }
        tokens.removeSubrange(position...)
        bytes.removeSubrange(byteEnds[position]...)
        byteEnds.removeSubrange((position + 1)...)
        closingStates.removeSubrange((position + 1)...)
        closingTag = closingStates[position]
        scannedBytes = bytes.count
        let partial = SVGDocument(raw: raw)
        retain(partial)
        self.exhausted = exhausted
        if !exhausted { recoveries += 1 }
        let elapsed = ProcessInfo.processInfo.systemUptime - started
        lastUpdate = elapsed
        lastPreview = elapsed
        update(.streaming(raw, metrics(elapsed: elapsed, memory: false), partial))
    }

    func checkpointAfterEOS(retryFrom previous: Int?) -> Int? {
        let document = SVGDocument(raw: raw)
        guard !document.complete else { return nil }
        if let previous { return previous }
        return document.preview != nil && tokens.count >= GenerationLoop.interval ? tokens.count : nil
    }

    private mutating func retain(_ document: SVGDocument) {
        if document.preview != nil, document.drawingCount >= (bestPartial?.drawingCount ?? 0) {
            bestPartial = document
        }
    }

    func finish(stopped: Bool) -> InferenceResult {
        let stats = metrics(elapsed: first == nil && stopped ? 0 : ProcessInfo.processInfo.systemUptime - started,
                            memory: first != nil)
        if let repetition {
            let prefix = bytes.prefix(repetition.offset)
            let partial = prefix.lastIndex(of: 62).map { String(decoding: prefix[...$0], as: UTF8.self) } ?? ""
            return InferenceResult(status: .repetition, document: .init(raw: partial), metrics: stats)
        }
        let current = SVGDocument(raw: raw)
        let document = !current.complete && (bestPartial?.drawingCount ?? 0) > current.drawingCount
            ? bestPartial ?? current : current
        let status: InferenceResult.Status = document.complete ? .complete : stopped ? .stopped : exhausted ? .repetition : .incomplete
        return InferenceResult(status: status, document: document, metrics: stats)
    }

    private func metrics(elapsed: Double, memory: Bool) -> InferenceMetrics {
        let rss = memory ? InferenceMetrics.processPeakRSS : nil
        return InferenceMetrics(tokens: count, elapsed: elapsed,
                                tps: first.map { Double(count - 1) / max(last - $0, 0.01) } ?? 0,
                                firstToken: first.map { $0 - started },
                                peakBytes: memory && MTLCreateSystemDefaultDevice() != nil
                                    ? Int64(Memory.peakMemory) : nil, rssBytes: rss,
                                loops: loops, recoveries: recoveries, similarity: nil,
                                refinementAttempts: 0, refinements: 0)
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
