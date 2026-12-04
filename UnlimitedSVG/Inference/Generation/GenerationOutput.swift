import Foundation
import Metal
import MLX

struct GenerationOutput {
    enum Decision {
        case proceed, complete, rewind(Int)
    }

    private var started = ProcessInfo.processInfo.systemUptime
    private var first: Double?
    private var last: Double = 0
    private var count = 0
    private var runCount = 0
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
    private var resumedFromTokens = 0
    private var tokenBudget: Int?
    private var usedVisualCache = false
    private(set) var tokens: [Int] = []
    private(set) var recoveries = 0
    private(set) var loops = 0
    var bytes: [UInt8] = []

    init(tokenBudget: Int? = nil, usedVisualCache: Bool = false, started: Double = ProcessInfo.processInfo.systemUptime) {
        self.started = started
        self.tokenBudget = tokenBudget
        self.usedVisualCache = usedVisualCache
    }

    init(prefilledTokens: [Int], bytes: [UInt8], byteEnds: [Int], tokenBudget: Int, usedVisualCache: Bool,
         started: Double = ProcessInfo.processInfo.systemUptime) {
        precondition(byteEnds.count == prefilledTokens.count + 1)
        precondition(byteEnds.first == 0 && byteEnds.last == bytes.count)
        self.started = started
        self.tokens = prefilledTokens
        self.bytes = bytes
        self.byteEnds = byteEnds
        self.scannedBytes = bytes.count
        self.resumedFromTokens = prefilledTokens.count
        self.count = prefilledTokens.count
        self.tokenBudget = tokenBudget
        self.usedVisualCache = usedVisualCache
        var states = [ClosingTag()]
        states.reserveCapacity(prefilledTokens.count + 1)
        var scanner = ClosingTag()
        for index in prefilledTokens.indices {
            _ = scanner.feed(bytes[byteEnds[index]..<byteEnds[index + 1]])
            states.append(scanner)
        }
        self.closingTag = scanner
        self.closingStates = states
        retain(SVGDocument(raw: String(decoding: bytes, as: UTF8.self)))
    }

    mutating func prepareForContinuation(tokenBudget: Int, usedVisualCache: Bool,
                                         started: Double = ProcessInfo.processInfo.systemUptime) {
        self.started = started
        first = nil
        last = 0
        runCount = 0
        lastUpdate = 0
        lastPreview = -1
        guardrail = RepeatGuard()
        exhausted = false
        repetition = nil
        resumedFromTokens = tokens.count
        count = tokens.count
        self.tokenBudget = tokenBudget
        self.usedVisualCache = usedVisualCache
    }

    mutating func record(_ token: Int, adaptive: Bool, update: (InferenceUpdate) -> Void) -> Decision {
        last = ProcessInfo.processInfo.systemUptime
        if first == nil { first = last }
        count += 1
        runCount += 1
        let foundEnd = closingTag.feed(bytes[scannedBytes...])
        scannedBytes = bytes.count
        tokens.append(token)
        byteEnds.append(bytes.count)
        closingStates.append(closingTag)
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
        update(.streaming(raw, metrics(elapsed: elapsed, memory: false, document: preview), preview))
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
        update(.streaming(raw, metrics(elapsed: elapsed, memory: false, document: partial), partial))
    }

    mutating func rewindToRepetitionBoundary() {
        guard let repetition else { return }
        let prefix = bytes.prefix(repetition.offset)
        let pos: Int
        if let lastGT = prefix.lastIndex(of: 62) {
            let byteLimit = lastGT + 1
            var boundary = 0
            while boundary + 1 < byteEnds.count, byteEnds[boundary + 1] <= byteLimit {
                boundary += 1
            }
            pos = boundary
        } else {
            pos = 0
        }
        tokens.removeSubrange(pos...)
        bytes.removeSubrange(byteEnds[pos]...)
        byteEnds.removeSubrange((pos + 1)...)
        closingStates.removeSubrange((pos + 1)...)
        closingTag = closingStates[pos]
        scannedBytes = bytes.count
        self.repetition = nil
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

    func finish(stopped: Bool, hitTokenLimit: Bool = false, kvCacheBytes: Int64? = nil) -> InferenceResult {
        let elapsed = first == nil && stopped ? 0 : ProcessInfo.processInfo.systemUptime - started
        if let repetition {
            let prefix = bytes.prefix(repetition.offset)
            let partial = prefix.lastIndex(of: 62).map { String(decoding: prefix[...$0], as: UTF8.self) } ?? ""
            let document = SVGDocument(raw: partial)
            let stats = metrics(elapsed: elapsed, memory: first != nil, document: document, kvCacheBytes: kvCacheBytes)
            return InferenceResult(status: .repetition, document: document, metrics: stats)
        }
        let current = SVGDocument(raw: raw)
        let document = !current.complete && (bestPartial?.drawingCount ?? 0) > current.drawingCount
            ? bestPartial ?? current : current
        let status: InferenceResult.Status = document.complete ? .complete
            : stopped ? .stopped
            : exhausted ? .repetition
            : hitTokenLimit ? .tokenLimitReached
            : .incomplete
        let stats = metrics(elapsed: elapsed, memory: first != nil, document: document, kvCacheBytes: kvCacheBytes)
        return InferenceResult(status: status, document: document, metrics: stats)
    }

    private func metrics(elapsed: Double, memory: Bool, document: SVGDocument?, kvCacheBytes: Int64? = nil) -> InferenceMetrics {
        let rss = memory ? InferenceMetrics.processPeakRSS : nil
        return InferenceMetrics(
            tokens: count,
            elapsed: elapsed,
            tps: first.map { Double(max(0, runCount - 1)) / max(last - $0, 0.01) } ?? 0,
            firstToken: first.map { $0 - started },
            peakBytes: memory && MTLCreateSystemDefaultDevice() != nil
                ? Int64(Memory.peakMemory) : nil,
            rssBytes: rss,
            loops: loops,
            recoveries: recoveries,
            similarity: nil,
            refinementAttempts: 0,
            refinements: 0,
            tokenBudget: tokenBudget,
            resumedFromTokens: resumedFromTokens,
            usedVisualCache: usedVisualCache,
            kvCacheBytes: kvCacheBytes,
            elementCount: document?.elementCount ?? 0,
            drawingCount: document?.drawingCount ?? 0
        )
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
