import Foundation
import CoreGraphics

enum Refinement {
    private static let side = 256
    private static let maxRegions = 2
    private static let cropTokenLimit = 1_536
    private static let seconds = 35.0

    struct Evaluation {
        let viewport: CGRect
        let reference: VisualRaster
        let raster: VisualRaster
        let quality: VisualQuality

        func canvasRect(_ rect: CGRect) -> CGRect {
            let sx = viewport.width / Double(reference.width)
            let sy = viewport.height / Double(reference.height)
            return CGRect(x: viewport.minX + rect.minX * sx, y: viewport.minY + rect.minY * sy,
                          width: rect.width * sx, height: rect.height * sy).integral
        }

        func rasterRect(_ rect: CGRect) -> CGRect {
            let sx = Double(reference.width) / viewport.width
            let sy = Double(reference.height) / viewport.height
            return CGRect(x: (rect.minX - viewport.minX) * sx, y: (rect.minY - viewport.minY) * sy,
                          width: rect.width * sx, height: rect.height * sy)
        }
    }

    static func evaluate(_ document: SVGDocument, prepared: Canvas.Prepared) throws -> Evaluation? {
        guard document.drawingCount > 0, let aspect = SVGComposition.aspect(of: document), aspect.isFinite else { return nil }
        let edge = Canvas.edge
        let canvas = CGRect(x: 0, y: 0, width: edge, height: edge)
        let content = prepared.content
        let sourceAspect = content.width / content.height
        let viewport: CGRect
        if abs(aspect - 1) <= 0.025 {
            viewport = canvas
        } else if abs(aspect / sourceAspect - 1) <= 0.025 {
            viewport = content
        } else {
            return nil
        }
        let scale = Double(side) / max(viewport.width, viewport.height)
        let width = max(1, Int((viewport.width * scale).rounded()))
        let height = max(1, Int((viewport.height * scale).rounded()))
        guard let raster = VisualRaster.render(document, width: width, height: height) else { return nil }
        let reference = try VisualRaster.source(prepared, viewport: viewport, width: width, height: height)
        let quality = try VisualQuality(reference: reference, output: raster)
        return Evaluation(viewport: viewport, reference: reference, raster: raster, quality: quality)
    }

    static func run(
        _ base: InferenceResult, prepared: Canvas.Prepared,
        generate: (_ crop: CGRect, _ tokens: Int, _ deadline: Double) -> InferenceResult?,
        update: (InferenceUpdate) -> Void
    ) -> InferenceResult {
        guard base.status == .complete else { return base }
        let started = ProcessInfo.processInfo.systemUptime
        let deadline = started + seconds
        var document = base.document
        var tokens = base.metrics.tokens
        var loops = base.metrics.loops
        var recovering = base.metrics.recoveries
        var peak = base.metrics.peakBytes
        var decodeTokens = max(0, base.metrics.tokens - 1)
        var decodeTime = base.metrics.tps > 0 ? Double(decodeTokens) / base.metrics.tps : 0
        var attempts = 0
        var accepted = 0
        var similarity: Double?
        var examined: [CGRect] = []
        do {
            update(.streaming(document.source, base.metrics, document))
            update(.phase(.evaluating))
            try Task.checkCancellation()
            if var current = try evaluate(document, prepared: prepared) {
                similarity = current.quality.similarity
                for _ in 0..<maxRegions {
                    try Task.checkCancellation()
                    guard ProcessInfo.processInfo.systemUptime < deadline else { break }
                    let allowed = current.rasterRect(prepared.content.intersection(current.viewport))
                    guard let region = current.quality.regions(in: allowed).first(where: { candidate in
                        !examined.contains(where: { $0.intersects(candidate) })
                    }) else { break }
                    examined.append(region)
                    let patch = current.canvasRect(region).intersection(prepared.content).intersection(current.viewport)
                    let crop = square(covering: patch)
                    guard crop.contains(patch) else { continue }
                    update(.phase(.refining))
                    attempts += 1
                    guard let local = generate(crop, cropTokenLimit, deadline) else { break }
                    tokens += local.metrics.tokens
                    loops += local.metrics.loops
                    recovering += local.metrics.recoveries
                    peak = max(peak ?? 0, local.metrics.peakBytes ?? 0)
                    if local.metrics.tps > 0 {
                        let emitted = max(0, local.metrics.tokens - 1)
                        decodeTokens += emitted
                        decodeTime += Double(emitted) / local.metrics.tps
                    }
                    try Task.checkCancellation()
                    guard local.status == .complete, local.document.drawingCount > 0,
                          let aspect = SVGComposition.aspect(of: local.document), abs(aspect - 1) <= 0.025 else { continue }
                    update(.phase(.merging))
                    guard let candidate = SVGComposition.replace(in: document, with: local.document,
                                                                 viewport: current.viewport, crop: crop, patch: patch),
                          let raster = VisualRaster.render(candidate, width: current.raster.width,
                                                          height: current.raster.height) else { continue }
                    update(.phase(.evaluating))
                    let quality = try VisualQuality(reference: current.reference, output: raster)
                    try Task.checkCancellation()
                    guard quality.improves(current.quality, inside: current.rasterRect(patch),
                                           before: current.raster, after: raster) else { continue }
                    document = candidate
                    similarity = quality.similarity
                    accepted += 1
                    current = Evaluation(viewport: current.viewport, reference: current.reference,
                                         raster: raster, quality: quality)
                    update(.streaming(document.source, base.metrics, document))
                }
            }
        } catch {
            // The last accepted document is already valid and fully rendered.
        }
        let elapsed = base.metrics.elapsed + ProcessInfo.processInfo.systemUptime - started
        let metrics = InferenceMetrics(tokens: tokens, elapsed: elapsed,
                                       tps: decodeTime > 0 ? Double(decodeTokens) / decodeTime : 0,
                                       firstToken: base.metrics.firstToken, peakBytes: peak,
                                       rssBytes: InferenceMetrics.processPeakRSS,
                                       loops: loops, recoveries: recovering, similarity: similarity,
                                       refinementAttempts: attempts, refinements: accepted)
        return InferenceResult(status: Task.isCancelled ? .stopped : base.status, document: document, metrics: metrics)
    }

    private static func square(covering rect: CGRect) -> CGRect {
        let edge = Double(Canvas.edge)
        let side = min(edge, (max(rect.width, rect.height) * 1.30).rounded(.up))
        let x = max(0, min(edge - side, (rect.midX - side / 2).rounded(.down)))
        let y = max(0, min(edge - side, (rect.midY - side / 2).rounded(.down)))
        return CGRect(x: x, y: y, width: side, height: side)
    }
}
