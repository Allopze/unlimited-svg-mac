import AppIntents
import CoreGraphics
import Foundation
import UniformTypeIdentifiers
import UnlimitedSVGCore

enum IntentGenerationMode: String, AppEnum, Sendable {
    case fast
    case adaptive
    case refine

    static let typeDisplayRepresentation = TypeDisplayRepresentation(name: "Generation Mode")
    static let caseDisplayRepresentations: [IntentGenerationMode: DisplayRepresentation] = [
        .fast: DisplayRepresentation(
            title: "Fast",
            subtitle: "Single-pass vectorization"
        ),
        .adaptive: DisplayRepresentation(
            title: "Adaptive",
            subtitle: "Balanced quality with automatic loop recovery"
        ),
        .refine: DisplayRepresentation(
            title: "Refine",
            subtitle: "Experimental multi-region refinement"
        )
    ]

    var generationMode: GenerationMode {
        switch self {
        case .fast: .fast
        case .adaptive: .adaptive
        case .refine: .refine
        }
    }
}

enum IntentError: Error, CustomLocalizedStringResourceConvertible, Sendable {
    case noModelInstalled
    case invalidImage
    case generationFailed(String)

    var localizedStringResource: LocalizedStringResource {
        switch self {
        case .noModelInstalled:
            "No Unlimited SVG model is installed. Open Unlimited SVG to download or import a model."
        case .invalidImage:
            "The input image could not be read. Choose an image up to 32 MB and 64 megapixels."
        case .generationFailed(let reason):
            "\(reason)"
        }
    }
}

struct ConvertImageToSVGIntent: AppIntent {
    static let title: LocalizedStringResource = "Convert Image to SVG"
    static let description = IntentDescription(
        "Vectorizes a raster image locally on Apple Silicon using Unlimited SVG."
    )

    @Parameter(title: "Image", supportedContentTypes: [.image])
    var image: IntentFile

    @Parameter(title: "Mode", default: .adaptive)
    var mode: IntentGenerationMode

    @Parameter(title: "Max Output Tokens")
    var maxOutputTokens: Int?

    @Parameter(title: "Remove Background (Vision)", default: false)
    var removeBackground: Bool

    @Parameter(title: "Crop ViewBox to Image", default: true)
    var cropViewBox: Bool

    @Parameter(title: "Strip Vector Background", default: false)
    var stripBackground: Bool

    @Parameter(title: "Optimize & Minify SVG", default: true)
    var optimize: Bool

    static var parameterSummary: some ParameterSummary {
        Summary("Convert \(\.$image) to SVG") {
            \.$mode
            \.$maxOutputTokens
            \.$removeBackground
            \.$cropViewBox
            \.$stripBackground
            \.$optimize
        }
    }

    init() {}

    func perform() async throws -> some IntentResult & ReturnsValue<IntentFile> {
        try Task.checkCancellation()

        let (entry, modelFolder) = try await resolveModel()
        let preprocessed = try preprocessInputImage()
        let result = try await generateSVG(
            entry: entry,
            modelFolder: modelFolder,
            preprocessed: preprocessed
        )

        guard let preview = result.document.preview,
              !preview.isEmpty,
              result.metrics.drawingCount > 0 else {
            throw IntentError.generationFailed(
                result.status == .stopped
                    ? "SVG generation was cancelled before producing a usable vector."
                    : "No usable SVG was generated."
            )
        }

        let processed = SVGPostProcessor.process(
            preview,
            imagePixelSize: CGSize(width: preprocessed.pixelWidth, height: preprocessed.pixelHeight),
            options: SVGPostProcessOptions(
                cropToContentBounds: cropViewBox,
                stripBackground: stripBackground,
                minify: optimize,
                validateAndRepairPaths: true,
                pruneUnusedDefs: optimize,
                collapseEmptyGroups: optimize
            )
        )

        let filename = Self.outputFilename(for: image)
        let output = IntentFile(
            data: Data(processed.svg.utf8),
            filename: filename,
            type: .svg
        )
        return .result(value: output)
    }

    private func resolveModel() async throws -> (entry: ModelEntry, folder: URL) {
        let resources = Bundle.main.resourceURL ?? Bundle.main.bundleURL
        let catalogURL = resources.appending(path: "Models.json")
        guard let catalogData = try? Data(contentsOf: catalogURL),
              let entries = try? ModelEntry.catalog(catalogData),
              !entries.isEmpty else {
            throw IntentError.generationFailed("The model catalog is missing or damaged.")
        }

        let defaults = UserDefaults.standard
        let store = ModelStore(data: .applicationSupportDirectory.appending(path: "UnlimitedSVG"))
        let modelsRoot = defaults.string(forKey: "modelsRoot")
            .flatMap { $0.isEmpty ? nil : URL(filePath: $0, directoryHint: .isDirectory) }
            ?? store.defaultModels
        let imported = defaults.dictionary(forKey: "imported") as? [String: String] ?? [:]
        let selected = defaults.string(forKey: "selected")

        var candidates: [ModelEntry] = []
        var seenIDs: Set<String> = []

        if let selected, let entry = entries.first(where: { $0.id == selected }) {
            seenIDs.insert(entry.id)
            candidates.append(entry)
        }
        if let recommended = entries.first(where: \.recommended),
           seenIDs.insert(recommended.id).inserted {
            candidates.append(recommended)
        }
        for entry in entries where seenIDs.insert(entry.id).inserted {
            candidates.append(entry)
        }

        for entry in candidates {
            try Task.checkCancellation()
            let referenced = imported[entry.id].flatMap {
                $0.isEmpty ? nil : URL(filePath: $0, directoryHint: .isDirectory)
            }
            if let folder = await store.available(entry, in: modelsRoot, imported: referenced) {
                return (entry, folder)
            }
        }

        throw IntentError.noModelInstalled
    }

    private func preprocessInputImage() throws -> PreprocessedImage {
        let imageData = image.data
        guard !imageData.isEmpty else {
            throw IntentError.invalidImage
        }

        do {
            return try ImagePreprocessor.process(
                imageData,
                options: ImagePreprocessOptions(
                    removeBackgroundWithVision: removeBackground,
                    background: .auto
                )
            )
        } catch is CancellationError {
            throw CancellationError()
        } catch ImagePreprocessError.noForegroundDetected {
            throw IntentError.generationFailed("No foreground subject was detected for background removal.")
        } catch ImagePreprocessError.backgroundRemovalUnavailable {
            throw IntentError.generationFailed("Vision background removal is unavailable for this image.")
        } catch {
            throw IntentError.invalidImage
        }
    }

    private func generateSVG(
        entry: ModelEntry,
        modelFolder: URL,
        preprocessed: PreprocessedImage
    ) async throws -> InferenceResult {
        let alphaBackground = RGBColor(
            r: preprocessed.resolvedAlphaBackground.r,
            g: preprocessed.resolvedAlphaBackground.g,
            b: preprocessed.resolvedAlphaBackground.b
        )
        let options = GenerationOptions(
            mode: mode.generationMode,
            maxOutputTokens: maxOutputTokens,
            alphaBackground: alphaBackground
        )

        let engine = InferenceEngine()
        let outcome: Result<InferenceResult, any Error>
        do {
            let generated = try await engine.generate(
                model: modelFolder,
                precision: entry.id,
                image: preprocessed.pngData,
                options: options,
                update: { _ in }
            )
            outcome = .success(generated)
        } catch {
            outcome = .failure(error)
        }
        await engine.unload()

        try Task.checkCancellation()

        do {
            return try outcome.get()
        } catch {
            throw Self.mapInferenceError(error)
        }
    }

    private static func mapInferenceError(_ error: any Error) -> any Error {
        switch error {
        case is CancellationError:
            return error
        case InferenceError.invalidImage:
            return IntentError.invalidImage
        case InferenceError.unavailable:
            return IntentError.generationFailed("Unlimited SVG requires an Apple Silicon Mac with Metal.")
        case InferenceError.invalidCheckpoint:
            return IntentError.generationFailed("The model files do not match the verified checkpoint.")
        case InferenceError.insufficientMemory:
            return IntentError.generationFailed("This model exceeds the available Metal memory budget.")
        case InferenceError.busy:
            return IntentError.generationFailed("A conversion is still finishing. Try again in a moment.")
        case InferenceError.backend:
            return IntentError.generationFailed("Inference failed. Try generating again.")
        default:
            return IntentError.generationFailed(error.localizedDescription)
        }
    }

    private static func outputFilename(for input: IntentFile) -> String {
        let candidate = input.filename.trimmingCharacters(in: .whitespacesAndNewlines)
        let rawName = candidate.isEmpty
            ? (input.fileURL?.lastPathComponent ?? "")
            : candidate
        let rawStem = rawName.isEmpty
            ? ""
            : URL(filePath: rawName).deletingPathExtension().lastPathComponent
                .trimmingCharacters(in: .whitespacesAndNewlines)
        let stem = (rawStem.isEmpty || rawStem == "." || rawStem == "..") ? "UnlimitedSVG" : rawStem
        return stem.lowercased().hasSuffix(".svg") ? stem : "\(stem).svg"
    }
}

struct UnlimitedSVGShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(
            intent: ConvertImageToSVGIntent(),
            phrases: [
                "Convert image to SVG with \(.applicationName)",
                "Vectorize image with \(.applicationName)"
            ],
            shortTitle: "Convert Image to SVG",
            systemImageName: "scribble.variable"
        )
    }
}
