import Foundation

public enum PartialSVGNormalizer {
    public static func prepareForContinuation(_ raw: String, trimToCleanTag: Bool) -> String {
        var text: String
        if let match = raw.firstMatch(of: /<svg(?=[\s\/>]|$)/) {
            text = String(raw[match.range.lowerBound...])
        } else {
            text = raw
        }
        text = stripTrailingFenceAndWhitespace(text)
        if let close = text.range(of: #"</svg\s*>$"#, options: .regularExpression) {
            text = String(text[..<close.lowerBound])
            text = stripTrailingFenceAndWhitespace(text)
        }
        if trimToCleanTag, let lastClose = text.lastIndex(of: ">") {
            let afterClose = text.index(after: lastClose)
            let tail = text[afterClose...]
            if tail.contains(where: { !$0.isWhitespace }) || tail.contains("<") {
                text = String(text[...lastClose])
            }
        }
        return text
    }

    private static func stripTrailingFenceAndWhitespace(_ input: String) -> String {
        var text = input
        while text.last?.isWhitespace == true { text.removeLast() }
        if text.hasSuffix("```") {
            text.removeLast(3)
            while text.last?.isWhitespace == true { text.removeLast() }
        }
        return text
    }
}

struct ModelKey: Equatable, Sendable {
    let folder: URL
    let precision: String
}

struct VisualPrefixCache {
    let imageDigest: Data
    let alphaBackground: RGBColor
    let modelKey: ModelKey
    let prepared: Canvas.Prepared
    let prefix: Tensor
}

struct ActiveSession {
    let imageDigest: Data
    let alphaBackground: RGBColor
    let modelKey: ModelKey
    var state: SVGModel.ContinuationState

    var rope: Decoder.RoPEConfig { state.rope }
    var prefixLength: Int { state.prefixLength }
    var decoder: Decoder { state.decoder }
    var lastHidden: Tensor { state.lastHidden }
    var output: GenerationOutput { state.output }
    var branches: [SVGModel.Branch: Set<Int>] { state.branches }
    var lastBranch: Int? { state.lastBranch }
    var lastStatus: InferenceResult.Status { state.lastStatus }
}
