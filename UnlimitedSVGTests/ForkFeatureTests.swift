import CoreGraphics
import CryptoKit
import Foundation
import ImageIO
import Metal
import MLX
import Testing
import UniformTypeIdentifiers
@testable import UnlimitedSVGCore

#if SWIFT_PACKAGE
private let forkFixtures = Bundle.module.resourceURL!.appending(path: "Fixtures")
#else
private final class ForkFixtureBundle: NSObject {}
private let forkFixtures = Bundle(for: ForkFixtureBundle.self).resourceURL!.appending(path: "Fixtures")
#endif

private let forkEnv = ProcessInfo.processInfo.environment
private let forkBF16Model = forkEnv["UNLIMITEDSVG_TEST_BF16"].map { URL(filePath: $0) }

@Test func partialSVGNormalizerStripsClosingTagAndIncompleteTail() {
    let fenced = """
    ```svg
    <svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 100 100"><rect width="10" height="10"/></svg>
    ```
    """
    let stripped = PartialSVGNormalizer.prepareForContinuation(fenced, trimToCleanTag: true)
    #expect(stripped.hasPrefix("<svg "))
    #expect(stripped.contains("<rect"))
    #expect(!stripped.contains("</svg"))
    #expect(!stripped.contains("```"))

    let brokenTail = #"<svg viewBox="0 0 10 10"><path d="M1 2"/><path d="M3 4"#
    let trimmed = PartialSVGNormalizer.prepareForContinuation(brokenTail, trimToCleanTag: true)
    #expect(trimmed == #"<svg viewBox="0 0 10 10"><path d="M1 2"/>"#)

    let untrimmed = PartialSVGNormalizer.prepareForContinuation(brokenTail, trimToCleanTag: false)
    #expect(untrimmed == brokenTail)
}

@Test func ropeExtendedConfigAndGenerationOptionsBudgets() {
    #expect(Decoder.RoPEConfig.native.base == 10_000)
    #expect(Decoder.RoPEConfig.native.scale == 1)

    let rope32 = Decoder.RoPEConfig.extended(contextLimit: 32_768)
    #expect(rope32 == .native)

    let rope48 = Decoder.RoPEConfig.extended(contextLimit: 49_152)
    let rope64 = Decoder.RoPEConfig.extended(contextLimit: 65_536)
    #expect(rope48.base > 10_000)
    #expect(rope64.base > rope48.base)
    #expect(rope64.scale == 1)

    var opts = GenerationOptions()
    #expect(opts.effectiveContextLimit == 32_768)
    #expect(opts.effectiveOutputBudget(prefixLength: 1_060) == 31_708)

    opts.maxOutputTokens = 4_096
    #expect(opts.effectiveOutputBudget(prefixLength: 1_060) == 4_096)

    opts.allowExtendedContext = true
    opts.extendedContextLimit = 65_536
    opts.maxOutputTokens = nil
    #expect(opts.effectiveContextLimit == 65_536)
    #expect(opts.effectiveOutputBudget(prefixLength: 1_060) == 64_476)
}

@Test func svgPathValidatorParsesArcsAndRepairsTruncatedCubic() {
    let arcResult = SVGPathValidator.parseAndNormalize("M10-5L.5.5a5 5 0 0110 0Z", decimalPlaces: 2, minify: true)
    #expect(arcResult.repairedIssues == 0)
    #expect(arcResult.commands.count == 4)
    #expect(arcResult.commands[2].letter == "a")
    #expect(arcResult.commands[2].values == [5, 5, 0, 0, 1, 10, 0])

    // Missing last 2 args in C command triggers repair while keeping valid leading segments.
    let brokenCubic = SVGPathValidator.parseAndNormalize("M 0 0 C 1 2 3 4 5 6 C 7 8 9 10", decimalPlaces: 1)
    #expect(brokenCubic.repairedIssues > 0)
    #expect(brokenCubic.commands.count == 2)
    #expect(brokenCubic.commands[1].letter == "C")
    #expect(brokenCubic.commands[1].values == [1, 2, 3, 4, 5, 6])
}

@Test func svgPostProcessorCropsViewBoxStripsBackgroundAndOptimizes() throws {
    let rawSVG = """
    <svg xmlns="http://www.w3.org/2000/svg" width="2048" height="2048" viewBox="0 0 2048 2048">
      <defs>
        <linearGradient id="usedGrad"><stop offset="0" stop-color="red"/></linearGradient>
        <linearGradient id="unusedGrad"><stop offset="0" stop-color="blue"/></linearGradient>
      </defs>
      <rect x="0" y="0" width="2048" height="2048" fill="#ffffff"/>
      <g opacity="1">
        <path d="M 100.1234 500.5678 L 300.9876 500.0000" fill="url(#usedGrad)"/>
        <circle cx="500" cy="500" r="120" fill="red"/>
      </g>
      <g/>
    </svg>
    """

    let inspection = SVGInspectorModel.inspect(rawSVG)
    #expect(inspection.hasDetectedBackground)
    #expect(inspection.drawableCount == 3) // bg rect, path, circle
    #expect(inspection.palette.contains { $0.normalizedHex == "#FFFFFF" })
    #expect(inspection.palette.contains { $0.normalizedHex == "#FF0000" })

    var opts = SVGPostProcessOptions(
        cropToContentBounds: true,
        stripBackground: true,
        minify: true,
        validateAndRepairPaths: true,
        decimalPrecision: 1,
        pruneUnusedDefs: true,
        collapseEmptyGroups: true,
        colorOverrides: ["#FF0000": "#00AAFF"],
        monochromeCurrentColor: false,
        hiddenElementIndices: [2] // hides circle at index 2
    )
    let landscapeSize = CGSize(width: 200, height: 100)
    let result = SVGPostProcessor.process(rawSVG, imagePixelSize: landscapeSize, options: opts)
    #expect(result.strippedBackgroundCount == 1)
    #expect(result.removedDefsCount >= 1)
    #expect(result.outputBytes < result.originalBytes)
    #expect(!result.svg.contains("unusedGrad"))
    #expect(result.svg.contains("usedGrad"))
    #expect(!result.svg.contains("<circle"))
    #expect(result.svg.contains("#00AAFF"))
    #expect(!result.svg.contains("\n"))
    // Non-square crop changes viewBox height away from 2048
    #expect(!result.svg.contains(#"viewBox="0 0 2048 2048""#))

    opts.monochromeCurrentColor = true
    let mono = SVGPostProcessor.process(rawSVG, imagePixelSize: landscapeSize, options: opts)
    #expect(mono.svg.contains("currentColor"))
}

@Test func imagePreprocessorTransformsAndAutoContrastAlpha() throws {
    func makeTransparentPNG(fillR: CGFloat, fillG: CGFloat, fillB: CGFloat) throws -> Data {
        let width = 64, height = 64
        let ctx = try #require(CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8,
            bytesPerRow: width * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        ))
        ctx.clear(CGRect(x: 0, y: 0, width: width, height: height))
        ctx.setFillColor(red: fillR, green: fillG, blue: fillB, alpha: 1)
        ctx.fill(CGRect(x: 16, y: 16, width: 32, height: 32))
        let img = try #require(ctx.makeImage())
        let data = NSMutableData()
        let dest = try #require(CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(dest, img, nil)
        #expect(CGImageDestinationFinalize(dest))
        return data as Data
    }

    let whiteLogo = try makeTransparentPNG(fillR: 1, fillG: 1, fillB: 1)
    let blackLogo = try makeTransparentPNG(fillR: 0, fillG: 0, fillB: 0)

    let whiteAuto = try ImagePreprocessor.process(whiteLogo, options: ImagePreprocessOptions())
    #expect(whiteAuto.hasTransparency)
    #expect(whiteAuto.resolvedAlphaBackground == (28, 28, 32))

    let blackAuto = try ImagePreprocessor.process(blackLogo, options: ImagePreprocessOptions())
    #expect(blackAuto.hasTransparency)
    #expect(blackAuto.resolvedAlphaBackground == (255, 255, 255))

    let transformed = try ImagePreprocessor.process(
        whiteLogo,
        options: ImagePreprocessOptions(
            normalizedCrop: CGRect(x: 0.25, y: 0.25, width: 0.5, height: 0.5),
            quarterTurns: 1,
            flipHorizontal: true,
            background: .black
        )
    )
    #expect(transformed.pixelWidth == 32)
    #expect(transformed.pixelHeight == 32)
    #expect(transformed.resolvedAlphaBackground == (0, 0, 0))

    let canvasDark = try Canvas.prepare(whiteLogo, alphaBackground: transformed.resolvedAlphaBackground)
    #expect(canvasDark.pixels[0] == 0 && canvasDark.pixels[1] == 0 && canvasDark.pixels[2] == 0)
}

@Test func svgExporterFormatsCodeAndRendersPNGAndPDF() throws {
    let svg = ##"<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 100 100"><path d="M10 10 L90 10 L50 90 Z" stroke-width="2" fill-rule="evenodd" fill="#ff00aa"/></svg>"##

    let jsx = SVGExporter.formatCode(svg, as: .reactJSX, componentName: "my-logo")
    #expect(jsx.contains("export function MyLogo(props)"))
    #expect(jsx.contains("strokeWidth="))
    #expect(jsx.contains("fillRule="))
    #expect(jsx.contains("{...props}"))

    let tsx = SVGExporter.formatCode(svg, as: .reactTSX, componentName: "Badge")
    #expect(tsx.contains("SVGProps<SVGSVGElement>"))

    let uri = SVGExporter.formatCode(svg, as: .dataURI)
    #expect(uri.hasPrefix("data:image/svg+xml;utf8,"))
    #expect(uri.contains("%23ff00aa"))

    let css = SVGExporter.formatCode(svg, as: .cssBackground)
    #expect(css.hasPrefix("background-image: url(\"data:image/svg+xml;utf8,"))

    let swiftUI = SVGExporter.formatCode(svg, as: .swiftUIShape, componentName: "TriangleIcon")
    #expect(swiftUI.contains("struct TriangleIcon: Shape"))
    #expect(swiftUI.contains("path.move(to:"))
    #expect(swiftUI.contains("path.closeSubpath()"))

    let png = try SVGExporter.renderPNG(svg, scale: 2)
    #expect(png.prefix(4) == Data([0x89, 0x50, 0x4E, 0x47]))

    let pdf = try SVGExporter.renderPDF(svg)
    #expect(String(decoding: pdf.prefix(5), as: UTF8.self) == "%PDF-")
}

@Test func updateCheckerSemverComparison() {
    #expect(UpdateChecker.isVersion("v0.5.0", newerThan: "0.4.0"))
    #expect(UpdateChecker.isVersion("0.4.1", newerThan: "v0.4.0"))
    #expect(UpdateChecker.isVersion("0.5.0", newerThan: "0.5.0-beta.1"))
    #expect(!UpdateChecker.isVersion("v0.4.0", newerThan: "0.4.0"))
    #expect(!UpdateChecker.isVersion("0.3.9", newerThan: "0.4.0"))
}

@Suite(.serialized)
struct ForkRealBF16ContinuationTests {
    @Test(.enabled(if: forkBF16Model != nil))
    func bf16TokenBudgetHotContinuationAndVisualCache() async throws {
        let folder = try #require(forkBF16Model)
        let image = try Data(contentsOf: forkFixtures.appending(path: "mountains.png"))

        let engine = InferenceEngine()
        let fullRun = try await engine.generate(
            model: folder,
            precision: "bf16",
            image: image,
            options: GenerationOptions(mode: .adaptive),
            update: { _ in }
        )
        #expect(fullRun.status == .complete)
        #expect(fullRun.document.complete)

        let partialRun = try await engine.generate(
            model: folder,
            precision: "bf16",
            image: image,
            options: GenerationOptions(mode: .adaptive, maxOutputTokens: 80),
            update: { _ in }
        )
        #expect(partialRun.status == .tokenLimitReached)
        #expect(partialRun.metrics.tokens == 80)
        #expect(partialRun.metrics.usedVisualCache)
        #expect(await engine.hasActiveSession(forImage: image, model: folder, precision: "bf16"))

        let continued = try await engine.continueGeneration(
            model: folder,
            precision: "bf16",
            image: image,
            request: ContinuationRequest(source: .activeSession, additionalTokens: nil, breakLoopOrEOS: false),
            options: GenerationOptions(mode: .adaptive),
            update: { _ in }
        )
        #expect(continued.status == .complete)
        #expect(continued.metrics.usedVisualCache)
        #expect(continued.document.source == fullRun.document.source)

        // Cold continuation from first half of reference SVG
        let fullSource = fullRun.document.source
        let halfIndex = fullSource.index(fullSource.startIndex, offsetBy: fullSource.count / 2)
        let partialSVG = String(fullSource[..<halfIndex])
        let coldContinued = try await engine.continueGeneration(
            model: folder,
            precision: "bf16",
            image: image,
            request: ContinuationRequest(source: .partialSVG(partialSVG, trimToCleanTag: true),
                                         additionalTokens: 512, breakLoopOrEOS: true),
            options: GenerationOptions(mode: .adaptive),
            update: { _ in }
        )
        #expect(coldContinued.metrics.usedVisualCache)
        #expect(coldContinued.document.preview != nil)
        #expect(coldContinued.status == .complete || coldContinued.status == .tokenLimitReached)

        let evalSummary = await engine.evaluateVisualQuality(svg: continued.document.preview!, image: image)
        #expect((evalSummary?.similarity ?? 0) > 0.85)

        await engine.unload()
        #expect(Memory.cacheMemory == 0)
        let diag = await engine.diagnostics()
        #expect(diag.loadedModelID == nil)
        #expect(!diag.hasVisualCache)
        #expect(!diag.hasActiveSession)
    }
}
