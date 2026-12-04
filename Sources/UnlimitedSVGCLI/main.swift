import CoreGraphics
import Darwin
import Foundation
import Synchronization
import UniformTypeIdentifiers
import UnlimitedSVGCore

private enum OutputFormat: String, CaseIterable, Sendable {
    case svg
    case jsx
    case tsx
    case dataURI = "data-uri"
    case css
    case swiftui
    case pdf
    case png
    case png2x
    case png3x

    var fileExtension: String {
        switch self {
        case .svg: "svg"
        case .jsx: "jsx"
        case .tsx: "tsx"
        case .dataURI: "txt"
        case .css: "css"
        case .swiftui: "swift"
        case .pdf: "pdf"
        case .png, .png2x, .png3x: "png"
        }
    }

    var isBinary: Bool {
        switch self {
        case .pdf, .png, .png2x, .png3x: true
        case .svg, .jsx, .tsx, .dataURI, .css, .swiftui: false
        }
    }
}

private struct CLIOptions: Sendable {
    var showHelp = false
    var inputPath: String?
    var outputPath: String?
    var modelArg: String?
    var mode: GenerationMode = .adaptive
    var maxTokens: Int?
    var extendedContext: Int?
    var temperature: Double?
    var seed: UInt64?
    var continueFromPath: String?
    var removeBackground = false
    var cropViewBox = false
    var stripBackground = false
    var optimize = false
    var minify = false
    var precision: Int?
    var currentColor = false
    var format: OutputFormat = .svg
    var componentName: String?
    var verbose = false
}

private enum CLIError: Error, CustomStringConvertible {
    case usage(String)
    case missingInput
    case inputNotFound(String)
    case noImagesInDirectory(String)
    case modelNotFound(String)
    case invalidCheckpoint(String)
    case invalidPartialSVG(String)
    case invalidOutputTarget(String)
    case inferenceFailed(String, InferenceResult.Status)
    case runtime(String)

    var description: String {
        switch self {
        case .usage(let message):
            message
        case .missingInput:
            "Missing required --input <file-or-dir>."
        case .inputNotFound(let path):
            "Input path does not exist: \(path)"
        case .noImagesInDirectory(let path):
            "No supported image files found in directory: \(path)"
        case .modelNotFound(let message):
            message
        case .invalidCheckpoint(let message):
            message
        case .invalidPartialSVG(let message):
            message
        case .invalidOutputTarget(let message):
            message
        case .inferenceFailed(let file, let status):
            "\(file): failed to produce a valid SVG (status: \(statusLabel(status)))."
        case .runtime(let message):
            message
        }
    }
}

private enum OutputWriter {
    private static let stderrLock = Mutex(())

    static func writeStderr(_ text: String) {
        stderrLock.withLock { _ in
            try? FileHandle.standardError.write(contentsOf: Data(text.utf8))
        }
    }

    static func writeStdout(_ data: Data) throws {
        try FileHandle.standardOutput.write(contentsOf: data)
    }

    static func writeStdout(_ text: String) throws {
        try writeStdout(Data(text.utf8))
    }
}

private final class VerboseLogger: Sendable {
    private let enabled: Bool
    private let label: String
    private let lastPhase = Mutex<InferencePhase?>(nil)

    init(enabled: Bool, label: String) {
        self.enabled = enabled
        self.label = label
    }

    func handle(_ update: InferenceUpdate) {
        guard enabled else { return }
        switch update {
        case .loading:
            OutputWriter.writeStderr("[\(label)] Loading checkpoint...\n")
        case .loaded(let seconds):
            OutputWriter.writeStderr("[\(label)] Checkpoint loaded in \(String(format: "%.2f", seconds))s\n")
        case .encoding:
            OutputWriter.writeStderr("[\(label)] Encoding image...\n")
        case .phase(let phase):
            let changed = lastPhase.withLock { current -> Bool in
                if current == phase { return false }
                current = phase
                return true
            }
            if changed {
                OutputWriter.writeStderr("[\(label)] Phase: \(phaseLabel(phase))\n")
            }
        case .streaming:
            break
        }
    }
}

private func phaseLabel(_ phase: InferencePhase) -> String {
    switch phase {
    case .generating: "generating"
    case .recovering: "recovering"
    case .evaluating: "evaluating"
    case .refining: "refining"
    case .merging: "merging"
    }
}

private func statusLabel(_ status: InferenceResult.Status) -> String {
    switch status {
    case .complete: "complete"
    case .incomplete: "incomplete"
    case .repetition: "repetition"
    case .stopped: "stopped"
    case .tokenLimitReached: "token_limit_reached"
    }
}

private func usageText() -> String {
    """
    Usage: UnlimitedSVGCLI -i <file-or-dir> [options]

    Required:
      -i, --input <file-or-dir>        Input image file or directory of images

    Options:
      -o, --output <file-or-dir>       Output file, directory, or '-' for stdout
                                       (default: stdout for single file, input dir for directory)
      -m, --model <q8|bf16|path>       Model precision or checkpoint directory
                                       (auto-discovers installed Q8 then BF16 if omitted)
          --mode <fast|adaptive|refine>
                                       Generation mode (default: adaptive)
          --max-tokens <N>             Maximum output tokens
          --extended-context <N>       Context limit (enables extended context when N > 32768)
          --temperature <Double>       Sampling temperature (> 0 enables sampled decoding)
          --seed <UInt64>              RNG seed for sampled decoding
          --continue-from <partial.svg>
                                       Continue from partial SVG (single-file input only)
          --remove-bg                  Isolate foreground subject with Vision before inference
          --crop-viewbox               Crop SVG viewBox tightly to content bounds
          --strip-bg                   Remove full-canvas background rectangle
          --optimize                   Prune unused defs, collapse empty groups, repair paths
          --minify                     Minify output SVG whitespace
          --precision <N>              Round path/numeric coordinates to N decimal places
          --current-color              Convert monochrome fills/strokes to currentColor
          --format <fmt>               Output format: svg, jsx, tsx, data-uri, css, swiftui,
                                       pdf, png, png2x, png3x (default: svg)
          --component-name <Name>      Component/shape name for jsx, tsx, or swiftui
      -v, --verbose                    Print timing, tokens, TPS, bytes, repaired paths to stderr
      -h, --help                       Show this help message and exit
    """
}

private func parseArguments(_ arguments: [String]) throws -> CLIOptions {
    var options = CLIOptions()
    var index = 1

    func nextValue(for flag: String, inline: String?) throws -> String {
        if let inline { return inline }
        index += 1
        guard index < arguments.count else {
            throw CLIError.usage("Missing value for \(flag).")
        }
        return arguments[index]
    }

    while index < arguments.count {
        let arg = arguments[index]
        if arg == "-h" || arg == "--help" {
            options.showHelp = true
            return options
        }

        let flag: String
        let inlineValue: String?
        if arg.hasPrefix("--"), let eqIndex = arg.firstIndex(of: "=") {
            flag = String(arg[..<eqIndex])
            inlineValue = String(arg[arg.index(after: eqIndex)...])
        } else {
            flag = arg
            inlineValue = nil
        }

        switch flag {
        case "-i", "--input":
            options.inputPath = try nextValue(for: flag, inline: inlineValue)
        case "-o", "--output":
            options.outputPath = try nextValue(for: flag, inline: inlineValue)
        case "-m", "--model":
            options.modelArg = try nextValue(for: flag, inline: inlineValue)
        case "--mode":
            let raw = try nextValue(for: flag, inline: inlineValue).lowercased()
            guard let mode = GenerationMode(rawValue: raw) else {
                throw CLIError.usage("Invalid --mode '\(raw)'. Expected fast, adaptive, or refine.")
            }
            options.mode = mode
        case "--max-tokens":
            let raw = try nextValue(for: flag, inline: inlineValue)
            guard let count = Int(raw), count > 0 else {
                throw CLIError.usage("Invalid --max-tokens '\(raw)'. Expected a positive integer.")
            }
            options.maxTokens = count
        case "--extended-context":
            let raw = try nextValue(for: flag, inline: inlineValue)
            guard let limit = Int(raw), limit > 0 else {
                throw CLIError.usage("Invalid --extended-context '\(raw)'. Expected a positive integer.")
            }
            options.extendedContext = limit
        case "--temperature":
            let raw = try nextValue(for: flag, inline: inlineValue)
            guard let temp = Double(raw), temp.isFinite, temp >= 0 else {
                throw CLIError.usage("Invalid --temperature '\(raw)'. Expected a non-negative number.")
            }
            options.temperature = temp
        case "--seed":
            let raw = try nextValue(for: flag, inline: inlineValue)
            guard let seed = UInt64(raw) else {
                throw CLIError.usage("Invalid --seed '\(raw)'. Expected an unsigned 64-bit integer.")
            }
            options.seed = seed
        case "--continue-from":
            options.continueFromPath = try nextValue(for: flag, inline: inlineValue)
        case "--remove-bg":
            if inlineValue != nil { throw CLIError.usage("\(flag) does not take a value.") }
            options.removeBackground = true
        case "--crop-viewbox":
            if inlineValue != nil { throw CLIError.usage("\(flag) does not take a value.") }
            options.cropViewBox = true
        case "--strip-bg":
            if inlineValue != nil { throw CLIError.usage("\(flag) does not take a value.") }
            options.stripBackground = true
        case "--optimize":
            if inlineValue != nil { throw CLIError.usage("\(flag) does not take a value.") }
            options.optimize = true
        case "--minify":
            if inlineValue != nil { throw CLIError.usage("\(flag) does not take a value.") }
            options.minify = true
        case "--precision":
            let raw = try nextValue(for: flag, inline: inlineValue)
            guard let digits = Int(raw), digits >= 0 else {
                throw CLIError.usage("Invalid --precision '\(raw)'. Expected a non-negative integer.")
            }
            options.precision = digits
        case "--current-color":
            if inlineValue != nil { throw CLIError.usage("\(flag) does not take a value.") }
            options.currentColor = true
        case "--format":
            let raw = try nextValue(for: flag, inline: inlineValue).lowercased()
            guard let fmt = OutputFormat(rawValue: raw) else {
                throw CLIError.usage(
                    "Invalid --format '\(raw)'. Expected one of: \(OutputFormat.allCases.map(\.rawValue).joined(separator: ", "))."
                )
            }
            options.format = fmt
        case "--component-name":
            let raw = try nextValue(for: flag, inline: inlineValue).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !raw.isEmpty else {
                throw CLIError.usage("--component-name cannot be empty.")
            }
            options.componentName = raw
        case "-v", "--verbose":
            if inlineValue != nil { throw CLIError.usage("\(flag) does not take a value.") }
            options.verbose = true
        default:
            if arg.hasPrefix("-") {
                throw CLIError.usage("Unknown option: \(arg)")
            } else {
                throw CLIError.usage("Unexpected positional argument: \(arg). Pass inputs via -i/--input.")
            }
        }
        index += 1
    }

    return options
}

private struct ResolvedModel: Sendable {
    let url: URL
    let precision: String
}

private struct CheckpointConfigHeader: Decodable {
    struct NativeMetadata: Decodable {
        let precision: String
    }
    let unlimited_svg_mlx: NativeMetadata
}

private func readCheckpointPrecision(at folder: URL) throws -> String {
    let configURL = folder.appending(path: "config.json")
    let data: Data
    do {
        data = try Data(contentsOf: configURL)
    } catch {
        throw CLIError.invalidCheckpoint("Missing config.json in checkpoint directory: \(folder.path(percentEncoded: false))")
    }
    let decoded: CheckpointConfigHeader
    do {
        decoded = try JSONDecoder().decode(CheckpointConfigHeader.self, from: data)
    } catch {
        throw CLIError.invalidCheckpoint("Could not parse unlimited_svg_mlx.precision from \(configURL.path(percentEncoded: false)).")
    }
    let precision = decoded.unlimited_svg_mlx.precision.lowercased()
    guard precision == "q8" || precision == "bf16" else {
        throw CLIError.invalidCheckpoint("Unsupported checkpoint precision '\(precision)' in \(configURL.path(percentEncoded: false)).")
    }
    return precision
}

private func loadBundledCatalog() -> [ModelEntry] {
    let candidates = [
        Bundle.main.url(forResource: "Models", withExtension: "json"),
        Bundle.main.resourceURL?.appending(path: "Models.json"),
    ].compactMap { $0 }
    for url in candidates {
        if let data = try? Data(contentsOf: url),
           let entries = try? ModelEntry.catalog(data) {
            return entries
        }
    }
    return []
}

private func resolveModel(_ modelArg: String?) async throws -> ResolvedModel {
    let fm = FileManager.default
    let appSupport = URL.applicationSupportDirectory.appending(path: "UnlimitedSVG", directoryHint: .isDirectory)
    let store = ModelStore(data: appSupport)
    let modelsRoot = store.defaultModels
    let catalogEntries = loadBundledCatalog()

    if let modelArg {
        let lower = modelArg.lowercased()
        if lower == "q8" || lower == "bf16" {
            return try await resolvePrecisionModel(
                lower,
                store: store,
                modelsRoot: modelsRoot,
                catalogEntries: catalogEntries
            )
        }

        let expanded = NSString(string: modelArg).expandingTildeInPath
        let url = URL(filePath: expanded, directoryHint: .isDirectory).standardizedFileURL
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: url.path, isDirectory: &isDir), isDir.boolValue else {
            throw CLIError.modelNotFound("Model checkpoint directory not found: \(modelArg)")
        }
        let precision = try readCheckpointPrecision(at: url)
        return ResolvedModel(url: url, precision: precision)
    }

    for precision in ["q8", "bf16"] {
        if let resolved = try? await resolvePrecisionModel(
            precision,
            store: store,
            modelsRoot: modelsRoot,
            catalogEntries: catalogEntries
        ) {
            return resolved
        }
    }

    throw CLIError.modelNotFound(
        "No installed model found in \(modelsRoot.path(percentEncoded: false)). Install Q8 or BF16 or pass --model <path>."
    )
}

private func resolvePrecisionModel(
    _ precision: String,
    store: ModelStore,
    modelsRoot: URL,
    catalogEntries: [ModelEntry]
) async throws -> ResolvedModel {
    if let entry = catalogEntries.first(where: { $0.id.lowercased() == precision }) {
        if let availableURL = await store.available(entry, in: modelsRoot) {
            return ResolvedModel(url: availableURL, precision: entry.id)
        }
        let candidate = modelsRoot.appending(path: entry.directory, directoryHint: .isDirectory)
        var isDir: ObjCBool = false
        if FileManager.default.fileExists(atPath: candidate.path, isDirectory: &isDir), isDir.boolValue {
            try await store.validate(entry, at: candidate)
            return ResolvedModel(url: candidate, precision: entry.id)
        }
        throw CLIError.modelNotFound(
            "Model '\(precision)' is not installed at \(candidate.path(percentEncoded: false))."
        )
    }

    let folderName = precision == "bf16" ? "Unlimited-SVG-MLX-BF16" : "Unlimited-SVG-MLX-Q8"
    let candidate = modelsRoot.appending(path: folderName, directoryHint: .isDirectory)
    var isDir: ObjCBool = false
    guard FileManager.default.fileExists(atPath: candidate.path, isDirectory: &isDir), isDir.boolValue else {
        throw CLIError.modelNotFound(
            "Model '\(precision)' is not installed at \(candidate.path(percentEncoded: false))."
        )
    }
    let detected = try readCheckpointPrecision(at: candidate)
    guard detected == precision else {
        throw CLIError.invalidCheckpoint(
            "Expected '\(precision)' checkpoint at \(candidate.path(percentEncoded: false)), found '\(detected)'."
        )
    }
    return ResolvedModel(url: candidate, precision: detected)
}

private enum OutputDestination: Sendable {
    case stdout
    case file(URL)
}

private enum InputBatch: Sendable {
    case single(file: URL, destination: OutputDestination, partialSVG: String?)
    case directory(files: [URL], outputDirectory: URL)
}

private func isSupportedInputImage(_ url: URL) -> Bool {
    let ext = url.pathExtension.lowercased()
    guard !ext.isEmpty, ext != "svg", ext != "svgz", ext != "pdf" else { return false }
    if let type = UTType(filenameExtension: ext) {
        return type.conforms(to: .image)
    }
    return false
}

private func resolveBatch(_ options: CLIOptions) throws -> InputBatch {
    guard let rawInput = options.inputPath else {
        throw CLIError.missingInput
    }
    let fm = FileManager.default
    let expandedInput = NSString(string: rawInput).expandingTildeInPath
    let inputURL = URL(filePath: expandedInput).standardizedFileURL
    var inputIsDir: ObjCBool = false
    guard fm.fileExists(atPath: inputURL.path, isDirectory: &inputIsDir) else {
        throw CLIError.inputNotFound(rawInput)
    }

    if inputIsDir.boolValue {
        if options.continueFromPath != nil {
            throw CLIError.usage("--continue-from is only valid for single-file input.")
        }
        if options.outputPath == "-" {
            throw CLIError.usage("-o - (stdout) is only valid for single-file input.")
        }

        let outputDirectory: URL
        if let rawOutput = options.outputPath {
            let expandedOutput = NSString(string: rawOutput).expandingTildeInPath
            let candidate = URL(filePath: expandedOutput, directoryHint: .isDirectory).standardizedFileURL
            var outIsDir: ObjCBool = false
            if fm.fileExists(atPath: candidate.path, isDirectory: &outIsDir), !outIsDir.boolValue {
                throw CLIError.invalidOutputTarget("Output path exists and is not a directory: \(rawOutput)")
            }
            try fm.createDirectory(at: candidate, withIntermediateDirectories: true)
            outputDirectory = candidate
        } else {
            outputDirectory = inputURL
        }

        let entries = try fm.contentsOfDirectory(
            at: inputURL,
            includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey],
            options: [.skipsHiddenFiles]
        )
        let imageFiles = entries
            .filter { url in
                let values = try? url.resourceValues(forKeys: [.isRegularFileKey])
                return (values?.isRegularFile ?? false) && isSupportedInputImage(url)
            }
            .sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }

        guard !imageFiles.isEmpty else {
            throw CLIError.noImagesInDirectory(inputURL.path(percentEncoded: false))
        }
        return .directory(files: imageFiles, outputDirectory: outputDirectory)
    } else {
        var partialSVG: String?
        if let continuePath = options.continueFromPath {
            let expandedContinue = NSString(string: continuePath).expandingTildeInPath
            let continueURL = URL(filePath: expandedContinue).standardizedFileURL
            guard fm.fileExists(atPath: continueURL.path) else {
                throw CLIError.invalidPartialSVG("Partial SVG file not found: \(continuePath)")
            }
            do {
                partialSVG = try String(contentsOf: continueURL, encoding: .utf8)
            } catch {
                throw CLIError.invalidPartialSVG("Could not read UTF-8 partial SVG at \(continuePath): \(error.localizedDescription)")
            }
        }

        let destination: OutputDestination
        if let rawOutput = options.outputPath {
            if rawOutput == "-" {
                destination = .stdout
            } else {
                let expandedOutput = NSString(string: rawOutput).expandingTildeInPath
                let candidate = URL(filePath: expandedOutput).standardizedFileURL
                var outIsDir: ObjCBool = false
                if (fm.fileExists(atPath: candidate.path, isDirectory: &outIsDir) && outIsDir.boolValue)
                    || rawOutput.hasSuffix("/") {
                    try fm.createDirectory(at: candidate, withIntermediateDirectories: true)
                    let stem = inputURL.deletingPathExtension().lastPathComponent
                    destination = .file(candidate.appending(path: "\(stem).\(options.format.fileExtension)"))
                } else {
                    destination = .file(candidate)
                }
            }
        } else {
            if options.format.isBinary && isatty(STDOUT_FILENO) != 0 {
                throw CLIError.usage(
                    "Binary format '\(options.format.rawValue)' requires -o <file> (or -o - to force stdout)."
                )
            }
            destination = .stdout
        }

        return .single(file: inputURL, destination: destination, partialSVG: partialSVG)
    }
}

private func batchOutputURL(for inputFile: URL, in directory: URL, format: OutputFormat) -> URL {
    let stem = inputFile.deletingPathExtension().lastPathComponent
    let ext = format.fileExtension
    let candidate = directory.appending(path: "\(stem).\(ext)").standardizedFileURL
    if candidate == inputFile.standardizedFileURL {
        return directory.appending(path: "\(stem)-svg.\(ext)").standardizedFileURL
    }
    return candidate
}

private func deriveComponentName(from inputFile: URL) -> String {
    let stem = inputFile.deletingPathExtension().lastPathComponent
    let parts = stem.split { !$0.isLetter && !$0.isNumber }
    let pascal = parts.map { part in
        let text = String(part)
        return text.prefix(1).uppercased() + text.dropFirst()
    }.joined()
    guard !pascal.isEmpty else { return "GeneratedSVG" }
    if pascal.first?.isNumber == true {
        return "SVG" + pascal
    }
    return pascal
}

private func formatOutput(
    _ svg: String,
    format: OutputFormat,
    componentName: String
) throws -> Data {
    switch format {
    case .svg:
        return Data(SVGExporter.formatCode(svg, as: .svg, componentName: componentName).utf8)
    case .jsx:
        return Data(SVGExporter.formatCode(svg, as: .reactJSX, componentName: componentName).utf8)
    case .tsx:
        return Data(SVGExporter.formatCode(svg, as: .reactTSX, componentName: componentName).utf8)
    case .dataURI:
        return Data(SVGExporter.formatCode(svg, as: .dataURI, componentName: componentName).utf8)
    case .css:
        return Data(SVGExporter.formatCode(svg, as: .cssBackground, componentName: componentName).utf8)
    case .swiftui:
        return Data(SVGExporter.formatCode(svg, as: .swiftUIShape, componentName: componentName).utf8)
    case .pdf:
        return try SVGExporter.renderPDF(svg)
    case .png:
        return try SVGExporter.renderPNG(svg, scale: 1.0, background: nil)
    case .png2x:
        return try SVGExporter.renderPNG(svg, scale: 2.0, background: nil)
    case .png3x:
        return try SVGExporter.renderPNG(svg, scale: 3.0, background: nil)
    }
}

private func writeOutput(_ data: Data, to destination: OutputDestination, isBinary: Bool) throws {
    switch destination {
    case .stdout:
        try OutputWriter.writeStdout(data)
        if !isBinary, isatty(STDOUT_FILENO) != 0, data.last != 0x0A {
            try OutputWriter.writeStdout("\n")
        }
    case .file(let url):
        let parent = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        try data.write(to: url, options: .atomic)
    }
}

private func processSingleFile(
    _ fileURL: URL,
    destination: OutputDestination,
    partialSVG: String?,
    model: ResolvedModel,
    options: CLIOptions,
    engine: InferenceEngine
) async throws {
    let wallStart = ProcessInfo.processInfo.systemUptime
    let rawImageData = try Data(contentsOf: fileURL)

    let preprocessOptions = ImagePreprocessOptions(
        normalizedCrop: nil,
        quarterTurns: 0,
        flipHorizontal: false,
        flipVertical: false,
        removeBackgroundWithVision: options.removeBackground,
        background: .auto
    )
    let preprocessed = try ImagePreprocessor.process(rawImageData, options: preprocessOptions)

    let temperature = options.temperature ?? 0
    let sampling = SamplingConfig(
        kind: temperature > 0 ? .sampled : .greedy,
        temperature: temperature,
        topK: 40,
        topP: 0.95,
        repetitionPenalty: 1.0,
        seed: options.seed ?? 0
    )
    let extendedContextLimit = options.extendedContext ?? 32_768
    let allowExtendedContext = extendedContextLimit > 32_768
    let resolvedAlpha = preprocessed.resolvedAlphaBackground
    let generationOptions = GenerationOptions(
        mode: options.mode,
        maxOutputTokens: options.maxTokens,
        allowExtendedContext: allowExtendedContext,
        extendedContextLimit: extendedContextLimit,
        sampling: sampling,
        alphaBackground: RGBColor(r: resolvedAlpha.r, g: resolvedAlpha.g, b: resolvedAlpha.b)
    )

    let logger = VerboseLogger(enabled: options.verbose, label: fileURL.lastPathComponent)
    let result: InferenceResult
    if let partialSVG {
        let request = ContinuationRequest(
            source: .partialSVG(partialSVG, trimToCleanTag: true),
            additionalTokens: options.maxTokens,
            breakLoopOrEOS: true
        )
        result = try await engine.continueGeneration(
            model: model.url,
            precision: model.precision,
            image: preprocessed.pngData,
            request: request,
            options: generationOptions
        ) { update in
            logger.handle(update)
        }
    } else {
        result = try await engine.generate(
            model: model.url,
            precision: model.precision,
            image: preprocessed.pngData,
            options: generationOptions
        ) { update in
            logger.handle(update)
        }
    }

    guard let sanitizedSVG = result.document.preview else {
        throw CLIError.inferenceFailed(fileURL.lastPathComponent, result.status)
    }

    if result.status != .complete {
        OutputWriter.writeStderr(
            "warning: \(fileURL.lastPathComponent): generation ended with status '\(statusLabel(result.status))'; exporting recovered SVG.\n"
        )
    }

    let postOptions = SVGPostProcessOptions(
        cropToContentBounds: options.cropViewBox,
        stripBackground: options.stripBackground,
        minify: options.minify,
        validateAndRepairPaths: options.optimize,
        decimalPrecision: options.precision,
        pruneUnusedDefs: options.optimize,
        collapseEmptyGroups: options.optimize,
        colorOverrides: [:],
        monochromeCurrentColor: options.currentColor,
        hiddenElementIndices: []
    )
    let postResult = SVGPostProcessor.process(
        sanitizedSVG,
        imagePixelSize: CGSize(width: preprocessed.pixelWidth, height: preprocessed.pixelHeight),
        options: postOptions
    )

    let componentName = options.componentName ?? deriveComponentName(from: fileURL)
    let exportedData = try formatOutput(postResult.svg, format: options.format, componentName: componentName)
    try writeOutput(exportedData, to: destination, isBinary: options.format.isBinary)

    if options.verbose {
        let wallElapsed = ProcessInfo.processInfo.systemUptime - wallStart
        let destDesc: String = switch destination {
        case .stdout: "stdout"
        case .file(let url): url.path(percentEncoded: false)
        }
        let metrics = result.metrics
        let firstTokenText = metrics.firstToken.map { String(format: "%.2fs", $0) } ?? "-"
        let summary = """
        [\(fileURL.lastPathComponent)] status=\(statusLabel(result.status)) \
        elapsed=\(String(format: "%.2fs", metrics.elapsed)) (wall=\(String(format: "%.2fs", wallElapsed)), firstToken=\(firstTokenText)) \
        tokens=\(metrics.tokens) tps=\(String(format: "%.1f", metrics.tps)) \
        bytes=\(postResult.originalBytes)->\(postResult.outputBytes) exportedBytes=\(exportedData.count) \
        repairedPaths=\(postResult.repairedPaths) output=\(destDesc)\n
        """
        OutputWriter.writeStderr(summary)
    }
}

private func isFatalModelError(_ error: any Error) -> Bool {
    if let cliError = error as? CLIError {
        switch cliError {
        case .modelNotFound, .invalidCheckpoint: return true
        default: return false
        }
    }
    if let inferenceError = error as? InferenceError {
        switch inferenceError {
        case .unavailable, .invalidCheckpoint, .insufficientMemory, .backend:
            return true
        case .busy, .invalidImage:
            return false
        }
    }
    return false
}

private func describeError(_ error: any Error) -> String {
    if let cliError = error as? CLIError {
        return cliError.description
    }
    if let modelError = error as? ModelError {
        switch modelError {
        case .catalog: return "Model catalog is missing or invalid."
        case .invalidFile(let name): return "Model file '\(name)' failed integrity verification."
        case .invalidCheckpoint: return "Model checkpoint failed configuration validation."
        case .unavailable: return "Model is unavailable from the selected source."
        case .failed: return "Model download failed."
        case .invalidResponse: return "Unexpected server response while accessing model."
        case .occupied: return "Model store is busy with another operation."
        }
    }
    if let inferenceError = error as? InferenceError {
        switch inferenceError {
        case .unavailable: return "Apple Silicon with Metal is required for inference."
        case .busy: return "Inference engine is busy."
        case .invalidCheckpoint: return "Checkpoint files failed validation."
        case .invalidImage: return "Input image could not be decoded or exceeds size limits."
        case .insufficientMemory: return "Model exceeds available Metal memory budget."
        case .backend: return "MLX backend execution failed."
        }
    }
    return error.localizedDescription
}

private func runCLI() async -> Int32 {
    let options: CLIOptions
    do {
        options = try parseArguments(CommandLine.arguments)
    } catch {
        OutputWriter.writeStderr("error: \(describeError(error))\n\n\(usageText())\n")
        return 2
    }

    if options.showHelp {
        do {
            try OutputWriter.writeStdout(usageText() + "\n")
            return 0
        } catch {
            OutputWriter.writeStderr("error: \(describeError(error))\n")
            return 1
        }
    }

    let batch: InputBatch
    let model: ResolvedModel
    do {
        batch = try resolveBatch(options)
        model = try await resolveModel(options.modelArg)
    } catch {
        OutputWriter.writeStderr("error: \(describeError(error))\n")
        return error is CLIError ? 2 : 1
    }

    let engine = InferenceEngine()
    var exitCode: Int32 = 0

    switch batch {
    case .single(let fileURL, let destination, let partialSVG):
        do {
            try await processSingleFile(
                fileURL,
                destination: destination,
                partialSVG: partialSVG,
                model: model,
                options: options,
                engine: engine
            )
        } catch {
            OutputWriter.writeStderr("error: \(describeError(error))\n")
            exitCode = 1
        }
    case .directory(let files, let outputDirectory):
        for fileURL in files {
            let outputURL = batchOutputURL(for: fileURL, in: outputDirectory, format: options.format)
            do {
                try await processSingleFile(
                    fileURL,
                    destination: .file(outputURL),
                    partialSVG: nil,
                    model: model,
                    options: options,
                    engine: engine
                )
            } catch {
                OutputWriter.writeStderr("error [\(fileURL.lastPathComponent)]: \(describeError(error))\n")
                exitCode = 1
                if isFatalModelError(error) {
                    break
                }
            }
        }
    }

    await engine.unload()
    return exitCode
}

let status = await runCLI()
Foundation.exit(status)
