import UnlimitedSVGCore
import AppKit
import ImageIO
import Metal
import Observation
import SwiftUI
import UniformTypeIdentifiers

struct InputImage: Sendable {
    let name: String
    let fileName: String
    let pixelWidth: Int
    let pixelHeight: Int
    let data: Data
    let preview: CGImage

    static func read(_ data: Data, name: String, fileName: String) throws -> Self {
        guard data.count <= 32 * 1024 * 1024,
              let source = CGImageSourceCreateWithData(data as CFData, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int,
              width >= 2, height >= 2, width <= 64_000_000 / height,
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                  kCGImageSourceCreateThumbnailFromImageAlways: true,
                  kCGImageSourceCreateThumbnailWithTransform: true,
                  kCGImageSourceThumbnailMaxPixelSize: 2_048
              ] as CFDictionary)
        else { throw WorkspaceError.image }
        let orientation = (properties[kCGImagePropertyOrientation] as? Int) ?? 1
        let swapsAxes = (5...8).contains(orientation)
        let pixelWidth = swapsAxes ? height : width
        let pixelHeight = swapsAxes ? width : height
        return .init(name: name, fileName: fileName, pixelWidth: pixelWidth, pixelHeight: pixelHeight,
                     data: data, preview: image)
    }
}

enum WorkspaceError: Error {
    case image
    case unsupported
    case missingImageForSVG
}

@Observable @MainActor
final class Workspace {
    enum Activity: Equatable {
        case checking, ready, loading, encoding, generating, recovering, evaluating, refining, merging
        case stopping, complete, incomplete, repeated, stopped, tokenLimitReached, failed
    }
    enum DownloadState { case idle, downloading, pausing, paused, cancelling, failed }
    enum Language: String, CaseIterable { case system, en, zhHans = "zh-Hans", es }

    let entries: [ModelEntry]
    let store: ModelStore
    let engine: InferenceEngine
    let history: HistoryStore
    let batch: BatchQueue
    let defaults: UserDefaults
    var imported: [String: String]
    var refreshTask: Task<Void, Never>?
    private var conversion: Task<Void, Never>?
    private var evaluationTask: Task<Void, Never>?
    private var preprocessTask: Task<Void, Never>?
    var downloadTask: Task<Void, Never>?
    private var idleTask: Task<Void, Never>?
    private var generationID: UUID?
    private var stopRequested = false
    var discard = false

    let supported: Bool
    var language: Language { didSet { defaults.set(language == .system ? nil : language.rawValue, forKey: "language") } }
    var mode: GenerationMode {
        didSet {
            defaults.set(mode.rawValue, forKey: "generationMode")
            generationOptions.mode = mode
        }
    }
    var downloadSource: DownloadSource { didSet { defaults.set(downloadSource == .auto ? nil : downloadSource.rawValue, forKey: "source") } }
    var selected: String?
    var modelsRoot: URL
    var readyModels: [String: URL] = [:]
    var activity = Activity.checking
    var downloadState = DownloadState.idle
    var downloadID: String?
    var downloadProgress: DownloadProgress?
    private(set) var issue: (any Error)?
    var modelIssue: (any Error)?

    // Image & preprocessing state
    var originalImage: InputImage?
    var image: InputImage?
    var preprocessOptions = ImagePreprocessOptions()
    var resolvedAlphaBackground = UnlimitedSVGCore.RGBColor.white
    var isCropping = false
    private(set) var applyingPreprocess = false
    var preprocessError: String?

    // Generation options & session state
    var generationOptions: GenerationOptions {
        didSet { persistGenerationOptions() }
    }
    var autoGenerateOnLoad: Bool {
        didSet { defaults.set(autoGenerateOnLoad, forKey: "autoGenerateOnLoad") }
    }
    var hasActiveSession = false

    // SVG output, post-processing, inspection & source editing
    private(set) var preview: CanvasSVG?
    private(set) var previousPreview: CanvasSVG?
    private(set) var raw = "" {
        didSet {
            let available = !raw.isEmpty
            if hasRawSource != available { hasRawSource = available }
        }
    }
    private var hasRawSource = false
    private(set) var exportable: String?
    private(set) var processedSVG: String?
    private(set) var postProcessResult: SVGPostProcessResult?
    private(set) var inspection: SVGInspection?
    private(set) var exportBytes: Int?
    private(set) var rawExportBytes: Int?
    private(set) var metrics: InferenceMetrics?
    private(set) var readingImage = false
    private(set) var copyConfirmation: UUID?
    private(set) var visualEvaluation: VisualEvaluationSummary?
    var hasEditedSource = false
    private(set) var sourceEditError = false
    private var undoManualRefineSnapshot: (raw: String, exportable: String?, metrics: InferenceMetrics?)?

    var postProcessOptions: SVGPostProcessOptions {
        didSet {
            persistPostProcessOptions()
            recomputeProcessedOutput()
        }
    }

    // Canvas & overlays state
    var showingModels = false
    var showingInspector = false
    var showingBatch = false
    var showingHistory = false
    var showSource = false
    var wireframe = false
    var showHeatmap = false
    var heatmapOpacity = 0.55
    var isSelectingRefineRegion = false
    var isPeekingOriginal = false
    var pinMetrics = false
    var comparingSnapshot: ConversionSnapshot?

    var canvasBackground: CanvasBackground {
        didSet { defaults.set(canvasBackground.storageString, forKey: "canvasBackground") }
    }
    var checkerboard: Bool {
        get { canvasBackground == .checkerboard }
        set { canvasBackground = newValue ? .checkerboard : .white }
    }
    var zoom = 1.0
    var canvasPan = CGPoint.zero
    var comparisonMode = CanvasMode.sideBySide
    var comparisonSplit = 0.5

    // Diagnostics & updates
    private(set) var diagnostics: MemoryDiagnostics?
    private(set) var latestRelease: ReleaseInfo?
    private(set) var checkingUpdates = false
    var updateError: String?

    init(
        store: ModelStore = ModelStore(data: .applicationSupportDirectory.appending(path: "UnlimitedSVG")),
        engine: InferenceEngine = InferenceEngine(),
        history: HistoryStore? = nil,
        batch: BatchQueue? = nil,
        defaults: UserDefaults = .standard
    ) {
        self.defaults = defaults
        self.store = store
        self.engine = engine
        self.history = history ?? HistoryStore(directory: store.data.appending(path: "History"), defaults: defaults)
        self.batch = batch ?? BatchQueue(engine: engine)

        modelsRoot = defaults.string(forKey: "modelsRoot").map { URL(filePath: $0, directoryHint: .isDirectory) } ?? store.defaultModels
        imported = defaults.dictionary(forKey: "imported") as? [String: String] ?? [:]
        language = Language(rawValue: defaults.string(forKey: "language") ?? "") ?? .system
        let storedMode = GenerationMode(rawValue: defaults.string(forKey: "generationMode") ?? "") ?? .adaptive
        mode = storedMode
        downloadSource = DownloadSource(rawValue: defaults.string(forKey: "source") ?? "") ?? .auto
        selected = defaults.string(forKey: "selected")
        autoGenerateOnLoad = defaults.bool(forKey: "autoGenerateOnLoad")
        canvasBackground = defaults.string(forKey: "canvasBackground").flatMap(CanvasBackground.init(storageString:)) ?? .checkerboard

        let storedMaxTokens = defaults.integer(forKey: "maxOutputTokens")
        let allowExtended = defaults.bool(forKey: "allowExtendedContext")
        let storedExtendedLimit = defaults.integer(forKey: "extendedContextLimit")
        let samplingKind = SamplingConfig.Kind(rawValue: defaults.string(forKey: "samplingKind") ?? "") ?? .greedy
        let storedTemp = defaults.object(forKey: "samplingTemperature") as? Double ?? 0.35
        let storedSeed = UInt64(max(0, defaults.integer(forKey: "samplingSeed")))
        let storedMaxRegions = defaults.object(forKey: "refineMaxRegions") as? Int ?? 2
        let storedCropTokens = defaults.object(forKey: "refineCropTokens") as? Int ?? 1_536
        let storedRefineTimeout = defaults.object(forKey: "refineTimeout") as? Double ?? 35

        generationOptions = GenerationOptions(
            mode: storedMode,
            maxOutputTokens: storedMaxTokens > 0 ? storedMaxTokens : nil,
            allowExtendedContext: allowExtended,
            extendedContextLimit: storedExtendedLimit >= 32_768 ? storedExtendedLimit : 49_152,
            sampling: SamplingConfig(
                kind: samplingKind,
                temperature: max(0.05, min(1.5, storedTemp)),
                seed: storedSeed
            ),
            refine: RefineBudget(
                maxRegions: max(1, min(4, storedMaxRegions)),
                cropTokenLimit: max(512, min(4_096, storedCropTokens)),
                timeoutSeconds: max(10, min(120, storedRefineTimeout))
            )
        )

        if let postData = defaults.data(forKey: "postProcessOptions"),
           let decoded = try? JSONDecoder().decode(SVGPostProcessOptions.self, from: postData) {
            postProcessOptions = decoded
        } else {
            postProcessOptions = SVGPostProcessOptions()
        }

        let resources = Bundle.main.resourceURL ?? Bundle.main.bundleURL
        let catalog = try? Data(contentsOf: resources.appending(path: "Models.json"))
        entries = catalog.flatMap { try? ModelEntry.catalog($0) } ?? []
        #if arch(arm64)
        supported = MTLCreateSystemDefaultDevice() != nil
        #else
        supported = false
        #endif
        if !supported { issue = WorkspaceError.unsupported; activity = .failed }
        else if entries.isEmpty { issue = ModelError.catalog; activity = .failed }
    }

    var locale: Locale { language == .system ? .autoupdatingCurrent : Locale(identifier: language.rawValue) }
    var entry: ModelEntry? { entries.first { $0.id == selected } ?? entries.first(where: \.recommended) }
    var busy: Bool { conversion != nil }
    var managing: Bool { refreshTask != nil || downloadTask != nil || applyingPreprocess }
    var working: Bool { busy || managing || readingImage }
    var canGenerate: Bool { supported && !working && !readingImage && image != nil && entry.flatMap { readyModels[$0.id] } != nil }
    var canCopy: Bool { hasRawSource || exportable != nil || processedSVG != nil }
    var canPreview: Bool { preview != nil || previousPreview != nil }
    var hasResultRegion: Bool { busy || canCopy || canPreview }
    var currentExportableSVG: String? { processedSVG ?? exportable }
    var currentSourceForView: String {
        if hasEditedSource || busy { return raw }
        return processedSVG ?? exportable ?? raw
    }
    var canContinue: Bool {
        guard canGenerate else { return false }
        switch activity {
        case .stopped, .tokenLimitReached, .incomplete, .repeated:
            return hasActiveSession || !raw.isEmpty
        case .complete:
            return hasEditedSource && !raw.isEmpty
        default:
            return false
        }
    }
    var canUndoManualRefine: Bool { undoManualRefineSnapshot != nil && !busy }

    var readyModelSelection: (entry: ModelEntry, folder: URL)? {
        guard let entry, let folder = readyModels[entry.id] else { return nil }
        return (entry, folder)
    }

    var effectiveGenerationOptions: GenerationOptions {
        var opts = generationOptions
        opts.mode = mode
        opts.alphaBackground = resolvedAlphaBackground
        return opts
    }

    var canCropExportBounds: Bool {
        guard let image, let base = exportable else { return false }
        let inputAspect = CGFloat(image.pixelWidth) / CGFloat(image.pixelHeight)
        let svgAspect = SVGPreview.aspectRatio(of: base)
        return abs(svgAspect - 1) <= 0.025 && abs(svgAspect / inputAspect - 1) > 0.025
    }

    func setCanvasZoom(_ value: Double) {
        zoom = min(16, max(0.25, value))
        if zoom <= 1 { canvasPan = .zero }
    }

    func fitCanvas() { setCanvasZoom(1) }

    func selectComparison(_ mode: CanvasMode) {
        if mode == .slider { showSource = false }
        comparisonMode = mode
    }

    func text(_ key: String.LocalizationValue) -> String {
        if language == .system { return String(localized: key) }
        return String(localized: LocalizedStringResource(key, locale: locale))
    }

    func display(_ error: any Error) -> String {
        switch error {
        case WorkspaceError.missingImageForSVG:
            text("Open an image before continuing a partial SVG.")
        case WorkspaceError.image, InferenceError.invalidImage, ImagePreprocessError.invalidImage:
            text("This image could not be read. Choose an image up to 32 MB and 64 megapixels.")
        case ImagePreprocessError.cropFailed:
            text("Could not crop the selected image region.")
        case ImagePreprocessError.backgroundRemovalUnavailable:
            text("Background removal requires Apple Vision on this Mac.")
        case ImagePreprocessError.noForegroundDetected:
            text("No foreground subject could be isolated in this image.")
        case ImagePreprocessError.encodeFailed:
            text("Could not encode the preprocessed image.")
        case SVGExportError.invalidSVG:
            text("The SVG could not be parsed for export.")
        case SVGExportError.rasterizationFailed:
            text("Could not rasterize the SVG into PNG.")
        case SVGExportError.pdfCreationFailed:
            text("Could not export the SVG as PDF.")
        case WorkspaceError.unsupported, InferenceError.unavailable:
            text("Unlimited SVG requires an Apple Silicon Mac with Metal.")
        case ModelError.catalog:
            text("The model catalog is missing or damaged.")
        case ModelError.invalidFile, ModelError.invalidCheckpoint, InferenceError.invalidCheckpoint:
            text("The model files do not match the verified checkpoint.")
        case ModelError.unavailable:
            text("This model is unavailable from the selected source.")
        case ModelError.failed:
            text("The model could not be downloaded from either configured source. Check your connection and retry.")
        case ModelError.invalidResponse:
            text("The download server returned an unexpected response. Try again or select another source.")
        case InferenceError.insufficientMemory:
            text("This model exceeds the available Metal memory budget. Try the Q8 model on this Mac.")
        case InferenceError.busy:
            text("A conversion is still finishing. Try again in a moment.")
        case InferenceError.backend:
            text("Inference failed. Try generating again.")
        case is URLError:
            text("The download could not connect. Check your connection and retry.")
        default:
            text("The operation failed. Check that the disk is available and has enough free space.")
        }
    }

    func openImage() {
        guard !busy, !readingImage else { return }
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.image]
        if panel.runModal() == .OK, let url = panel.url { loadImage(url) }
    }

    func loadImage(_ url: URL) {
        loadImage {
            let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
            guard size <= 32 * 1024 * 1024 else { throw WorkspaceError.image }
            return try InputImage.read(Data(contentsOf: url), name: url.deletingPathExtension().lastPathComponent,
                                       fileName: url.lastPathComponent)
        }
    }

    func paste() {
        let pasteboard = NSPasteboard.general
        if let url = (pasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL])?.first {
            loadImage(url)
            return
        }
        let imageTypes: [NSPasteboard.PasteboardType] = [
            .png,
            .tiff,
            NSPasteboard.PasteboardType(UTType.jpeg.identifier),
            NSPasteboard.PasteboardType(UTType.webP.identifier),
            NSPasteboard.PasteboardType(UTType.heic.identifier)
        ]
        for type in imageTypes {
            if let bytes = pasteboard.data(forType: type) {
                let name = text("Pasted Image")
                loadImage { try InputImage.read(bytes, name: name, fileName: name) }
                return
            }
        }
        if let svgText = pasteboard.string(forType: .string),
           svgText.contains(/<svg(?=[\s\/>])/) {
            guard image != nil else {
                issue = WorkspaceError.missingImageForSVG
                return
            }
            loadPartialSVG(svgText, shouldContinueImmediately: false)
            return
        }
        issue = WorkspaceError.image
    }

    private func loadImage(_ load: @escaping @Sendable () throws -> InputImage) {
        guard !busy, !readingImage else { return }
        readingImage = true
        Task {
            defer { readingImage = false }
            do {
                let loaded = try await Task.detached(operation: load).value
                let autoBG: UnlimitedSVGCore.RGBColor = (try? await Task.detached {
                    let result = try ImagePreprocessor.process(loaded.data, options: ImagePreprocessOptions())
                    return UnlimitedSVGCore.RGBColor(
                        r: result.resolvedAlphaBackground.r,
                        g: result.resolvedAlphaBackground.g,
                        b: result.resolvedAlphaBackground.b
                    )
                }.value) ?? .white

                await engine.clearSession()
                hasActiveSession = false
                resetResult()
                fitCanvas()
                comparisonMode = .sideBySide
                comparisonSplit = 0.5
                showSource = false
                isCropping = false
                isSelectingRefineRegion = false
                comparingSnapshot = nil
                preprocessOptions = ImagePreprocessOptions()
                preprocessError = nil
                resolvedAlphaBackground = autoBG
                originalImage = loaded
                image = loaded
                activity = .ready
                if autoGenerateOnLoad && canGenerate {
                    generate()
                }
            } catch {
                issue = error
            }
        }
    }

    // MARK: - Preprocessing (Phase 3)

    func applyPreprocessing(removeBackground: Bool = false) {
        guard !busy, !applyingPreprocess, let base = originalImage else { return }
        var opts = preprocessOptions
        if removeBackground {
            opts.removeBackgroundWithVision = true
            preprocessOptions = opts
        }
        let frozenData = base.data
        let frozenOpts = opts
        applyingPreprocess = true
        preprocessError = nil
        preprocessTask?.cancel()
        preprocessTask = Task {
            defer { applyingPreprocess = false }
            do {
                let output = try await Task.detached(priority: .userInitiated) { [frozenData, frozenOpts] in
                    try ImagePreprocessor.process(frozenData, options: frozenOpts)
                }.value
                try Task.checkCancellation()
                let updatedData = opts.isIdentity ? base.data : output.pngData
                let updated = InputImage(
                    name: base.name,
                    fileName: base.fileName,
                    pixelWidth: output.pixelWidth,
                    pixelHeight: output.pixelHeight,
                    data: updatedData,
                    preview: output.preview
                )
                await engine.clearSession()
                hasActiveSession = false
                resetResult()
                image = updated
                resolvedAlphaBackground = UnlimitedSVGCore.RGBColor(
                    r: output.resolvedAlphaBackground.r,
                    g: output.resolvedAlphaBackground.g,
                    b: output.resolvedAlphaBackground.b
                )
                if !removeBackground {
                    isCropping = false
                }
            } catch is CancellationError {
                return
            } catch {
                preprocessError = display(error)
                if removeBackground {
                    preprocessOptions.removeBackgroundWithVision = false
                }
            }
        }
    }

    func resetPreprocessing() {
        guard !busy, let originalImage else { return }
        preprocessTask?.cancel()
        preprocessOptions = ImagePreprocessOptions()
        preprocessError = nil
        image = originalImage
        resolvedAlphaBackground = .white
        Task {
            await engine.clearSession()
            hasActiveSession = false
        }
    }

    // MARK: - Generation, Continuation & Manual Refinement (Phases 1 & 4)

    func generate() {
        guard canGenerate, let entry, let folder = readyModels[entry.id], let image else { return }
        idleTask?.cancel()
        evaluationTask?.cancel()
        let lastPreview = preview
        resetResult()
        previousPreview = lastPreview
        activity = .loading
        stopRequested = false
        isSelectingRefineRegion = false
        let id = UUID()
        let options = effectiveGenerationOptions
        generationID = id
        conversion = Task { [self] in
            defer { finishConversion() }
            do {
                try await store.validate(entry, at: folder)
                guard !stopRequested else { activity = .stopped; return }
                let result = try await engine.generate(model: folder, precision: entry.id, image: image.data, options: options) { [weak self] update in
                    Task { @MainActor in self?.apply(update, id: id) }
                }
                await finalizeResult(result, entry: entry, folder: folder, image: image, options: options)
            } catch {
                if stopRequested { activity = .stopped }
                else { issue = error; activity = .failed }
            }
        }
    }

    func continueGeneration(additionalTokens: Int? = nil, fromEditedSource: Bool = false) {
        guard canGenerate, let entry, let folder = readyModels[entry.id], let image else { return }
        idleTask?.cancel()
        evaluationTask?.cancel()
        let usePartial = fromEditedSource || hasEditedSource || !hasActiveSession
        let source: ContinuationRequest.Source = usePartial
            ? .partialSVG(raw, trimToCleanTag: true)
            : .activeSession
        let request = ContinuationRequest(
            source: source,
            additionalTokens: additionalTokens,
            breakLoopOrEOS: true
        )
        let options = effectiveGenerationOptions
        let lastPreview = preview
        issue = nil
        undoManualRefineSnapshot = nil
        previousPreview = lastPreview
        activity = .loading
        stopRequested = false
        let id = UUID()
        generationID = id
        conversion = Task { [self] in
            defer { finishConversion() }
            do {
                try await store.validate(entry, at: folder)
                guard !stopRequested else { activity = .stopped; return }
                let result = try await engine.continueGeneration(
                    model: folder, precision: entry.id, image: image.data,
                    request: request, options: options
                ) { [weak self] update in
                    Task { @MainActor in self?.apply(update, id: id) }
                }
                hasEditedSource = false
                sourceEditError = false
                await finalizeResult(result, entry: entry, folder: folder, image: image, options: options)
            } catch {
                if stopRequested { activity = .stopped }
                else { issue = error; activity = .failed }
            }
        }
    }

    func importPartialSVGAndContinue() {
        guard !busy, !readingImage else { return }
        guard image != nil else {
            issue = WorkspaceError.missingImageForSVG
            return
        }
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.svg]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        loadPartialSVGFile(url)
    }

    func loadPartialSVGFile(_ url: URL) {
        guard !busy, !readingImage else { return }
        guard image != nil else {
            issue = WorkspaceError.missingImageForSVG
            return
        }
        do {
            let text = try String(contentsOf: url, encoding: .utf8)
            loadPartialSVG(text, shouldContinueImmediately: canGenerate)
        } catch {
            issue = error
        }
    }

    private func loadPartialSVG(_ text: String, shouldContinueImmediately: Bool) {
        let normalized = PartialSVGNormalizer.prepareForContinuation(text, trimToCleanTag: false)
        raw = normalized
        hasEditedSource = true
        let doc = SVGDocument(raw: normalized)
        exportable = doc.preview
        sourceEditError = doc.preview == nil && !normalized.isEmpty
        recomputeProcessedOutput()
        showSource = true
        activity = .incomplete
        if shouldContinueImmediately {
            continueGeneration(fromEditedSource: true)
        }
    }

    func refineManualRegion(_ normalizedRegion: CGRect) {
        guard canGenerate, let entry, let folder = readyModels[entry.id], let image,
              let baseline = exportable ?? (!raw.isEmpty ? raw : nil) else { return }
        idleTask?.cancel()
        evaluationTask?.cancel()
        undoManualRefineSnapshot = (raw: raw, exportable: exportable, metrics: metrics)
        isSelectingRefineRegion = false
        let lastPreview = preview
        previousPreview = lastPreview
        issue = nil
        activity = .refining
        stopRequested = false
        let id = UUID()
        let options = effectiveGenerationOptions
        generationID = id
        conversion = Task { [self] in
            defer { finishConversion() }
            do {
                try await store.validate(entry, at: folder)
                guard !stopRequested else { activity = .stopped; return }
                let result = try await engine.refineRegion(
                    model: folder, precision: entry.id, image: image.data,
                    baselineSVG: baseline, normalizedRegion: normalizedRegion,
                    options: options
                ) { [weak self] update in
                    Task { @MainActor in self?.apply(update, id: id) }
                }
                await finalizeResult(result, entry: entry, folder: folder, image: image, options: options)
            } catch {
                if stopRequested { activity = .stopped }
                else { issue = error; activity = .failed }
            }
        }
    }

    func undoManualRefine() {
        guard let snapshot = undoManualRefineSnapshot, !busy else { return }
        undoManualRefineSnapshot = nil
        raw = snapshot.raw
        exportable = snapshot.exportable
        metrics = snapshot.metrics
        recomputeProcessedOutput()
        triggerVisualEvaluation()
    }

    func stop() {
        guard busy, !stopRequested else { return }
        stopRequested = true
        activity = .stopping
        conversion?.cancel()
    }

    private func finalizeResult(
        _ result: InferenceResult,
        entry: ModelEntry,
        folder: URL,
        image: InputImage,
        options: GenerationOptions
    ) async {
        raw = result.document.source
        exportable = result.document.preview
        metrics = result.metrics
        hasEditedSource = false
        sourceEditError = false
        recomputeProcessedOutput()
        hasActiveSession = await engine.hasActiveSession(forImage: image.data, model: folder, precision: entry.id)

        switch result.status {
        case .complete: activity = .complete
        case .incomplete: activity = .incomplete
        case .repetition: activity = .repeated
        case .stopped: activity = .stopped
        case .tokenLimitReached: activity = .tokenLimitReached
        }

        evaluationTask?.cancel()
        let evalSummary: VisualEvaluationSummary?
        if let svg = currentExportableSVG {
            evalSummary = await engine.evaluateVisualQuality(svg: svg, image: image.data, alphaBackground: resolvedAlphaBackground)
        } else {
            evalSummary = nil
        }
        visualEvaluation = evalSummary

        if result.document.preview != nil || !result.document.source.isEmpty {
            history.record(
                imageData: image.data,
                imageName: image.name,
                pixelWidth: image.pixelWidth,
                pixelHeight: image.pixelHeight,
                modelID: entry.id,
                mode: options.mode,
                tokenBudget: result.metrics.tokenBudget ?? options.effectiveOutputBudget(),
                tokens: result.metrics.tokens,
                elapsed: result.metrics.elapsed,
                similarity: result.metrics.similarity ?? evalSummary?.similarity,
                status: result.status,
                rawSVG: result.document.source,
                sanitizedSVG: currentExportableSVG
            )
        }
        await refreshDiagnostics()
    }

    private func triggerVisualEvaluation() {
        evaluationTask?.cancel()
        guard let image, let svg = currentExportableSVG else {
            visualEvaluation = nil
            return
        }
        let bg = resolvedAlphaBackground
        let imageData = image.data
        evaluationTask = Task {
            let summary = await engine.evaluateVisualQuality(svg: svg, image: imageData, alphaBackground: bg)
            guard !Task.isCancelled else { return }
            visualEvaluation = summary
        }
    }

    private func apply(_ update: InferenceUpdate, id: UUID) {
        guard generationID == id, !stopRequested else { return }
        switch update {
        case .loading: activity = .loading
        case .loaded, .encoding: activity = .encoding
        case .phase(let phase):
            activity = switch phase {
            case .generating: .generating
            case .recovering: .recovering
            case .evaluating: .evaluating
            case .refining: .refining
            case .merging: .merging
            }
        case .streaming(let source, let metrics, let document):
            self.metrics = metrics
            if raw != source { raw = source }
            if let document {
                if let svg = document.preview {
                    exportable = svg
                    recomputeProcessedOutput(updateInspection: false)
                } else if preview != nil {
                    preview = nil
                }
            }
            if activity == .encoding { activity = .generating }
        }
    }

    private func finishConversion() {
        generationID = nil
        if previousPreview != nil { previousPreview = nil }
        conversion = nil
        idleTask = Task {
            do { try await Task.sleep(for: .seconds(300)) } catch { return }
            await engine.unload(onlyIfIdle: true)
            await refreshDiagnostics()
        }
    }

    func resetResult() {
        evaluationTask?.cancel()
        issue = nil
        raw = ""
        preview = nil
        previousPreview = nil
        exportable = nil
        processedSVG = nil
        postProcessResult = nil
        inspection = nil
        exportBytes = nil
        rawExportBytes = nil
        metrics = nil
        copyConfirmation = nil
        visualEvaluation = nil
        hasEditedSource = false
        sourceEditError = false
        undoManualRefineSnapshot = nil
        comparingSnapshot = nil
        showHeatmap = false
    }

    private func setPreview(_ svg: String) {
        if preview?.source != svg { preview = CanvasSVG(source: svg) }
        if previousPreview != nil { previousPreview = nil }
    }

    func applySourceEdit(_ text: String) {
        guard !busy else { return }
        raw = text
        hasEditedSource = true
        let doc = SVGDocument(raw: text)
        if let validSVG = doc.preview {
            sourceEditError = false
            exportable = validSVG
            recomputeProcessedOutput()
            triggerVisualEvaluation()
        } else {
            sourceEditError = !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
    }

    func recomputeProcessedOutput(updateInspection: Bool = true) {
        guard let base = exportable else {
            processedSVG = nil
            postProcessResult = nil
            inspection = nil
            exportBytes = nil
            rawExportBytes = nil
            preview = nil
            return
        }
        rawExportBytes = base.utf8.count
        if updateInspection {
            inspection = SVGInspectorModel.inspect(base)
        }
        let pixelSize = image.map { CGSize(width: $0.pixelWidth, height: $0.pixelHeight) }
        let result = SVGPostProcessor.process(base, imagePixelSize: pixelSize, options: postProcessOptions)
        postProcessResult = result
        processedSVG = result.svg
        exportBytes = result.outputBytes
        setPreview(result.svg)
    }

    func resetPostProcessOptions() {
        postProcessOptions = SVGPostProcessOptions()
    }

    // MARK: - History & Batch integration

    func restoreSnapshot(_ snapshot: ConversionSnapshot) {
        guard !busy else { return }
        comparingSnapshot = nil
        raw = snapshot.rawSVG
        let doc = SVGDocument(raw: snapshot.rawSVG)
        exportable = snapshot.sanitizedSVG ?? doc.preview
        hasEditedSource = false
        sourceEditError = false
        recomputeProcessedOutput()
        triggerVisualEvaluation()
    }

    func loadBatchItemResult(_ item: BatchItem) {
        guard !busy else { return }
        loadImage(item.sourceURL)
        if let svg = item.exportableSVG ?? item.rawSVG {
            Task {
                // Wait briefly for loadImage to complete before injecting batch output
                while readingImage { try? await Task.sleep(for: .milliseconds(30)) }
                raw = item.rawSVG ?? svg
                exportable = item.exportableSVG ?? svg
                recomputeProcessedOutput()
                activity = .complete
                triggerVisualEvaluation()
            }
        }
    }

    // MARK: - Copy & Export (Phase 5)

    func copy() {
        copyAs(.svg)
    }

    func copyAs(_ format: CodeExportFormat) {
        guard let source = currentExportableSVG ?? (raw.isEmpty ? nil : raw) else { return }
        let formatted = SVGExporter.formatCode(source, as: format, componentName: componentIdentifier(from: image?.name))
        NSPasteboard.general.clearContents()
        if NSPasteboard.general.setString(formatted, forType: .string) { copyConfirmation = UUID() }
    }

    func export() {
        exportAs(.svg)
    }

    func exportAs(_ format: FileExportFormat) {
        guard !busy, let svg = currentExportableSVG else { return }
        let panel = NSSavePanel()
        let stem = image?.name ?? "UnlimitedSVG"
        switch format {
        case .svg:
            panel.nameFieldStringValue = stem + ".svg"
            panel.allowedContentTypes = [.svg]
        case .pdf:
            panel.nameFieldStringValue = stem + ".pdf"
            panel.allowedContentTypes = [.pdf]
        case .png1x:
            panel.nameFieldStringValue = stem + ".png"
            panel.allowedContentTypes = [.png]
        case .png2x:
            panel.nameFieldStringValue = stem + "@2x.png"
            panel.allowedContentTypes = [.png]
        case .png3x:
            panel.nameFieldStringValue = stem + "@3x.png"
            panel.allowedContentTypes = [.png]
        }
        guard panel.runModal() == .OK, let url = panel.url else { return }
        Task {
            do {
                let data: Data = try await Task.detached(priority: .userInitiated) {
                    switch format {
                    case .svg: Data(svg.utf8)
                    case .pdf: try SVGExporter.renderPDF(svg)
                    case .png1x: try SVGExporter.renderPNG(svg, scale: 1)
                    case .png2x: try SVGExporter.renderPNG(svg, scale: 2)
                    case .png3x: try SVGExporter.renderPNG(svg, scale: 3)
                    }
                }.value
                try await Task.detached { try data.write(to: url, options: .atomic) }.value
            } catch {
                issue = error
            }
        }
    }

    private func componentIdentifier(from name: String?) -> String {
        let rawName = name ?? "VectorIcon"
        let words = rawName.split { !$0.isLetter && !$0.isNumber }.map { word -> String in
            guard let first = word.first else { return "" }
            return String(first).uppercased() + word.dropFirst()
        }
        let joined = words.joined()
        if joined.isEmpty { return "VectorIcon" }
        if joined.first?.isNumber == true { return "Icon" + joined }
        return joined
    }

    // MARK: - Memory, Diagnostics & Updates (Phase 6)

    func unloadModelNow() {
        guard !busy else { return }
        idleTask?.cancel()
        Task {
            await engine.unload()
            hasActiveSession = false
            await refreshDiagnostics()
        }
    }

    func refreshDiagnostics() async {
        diagnostics = await engine.diagnostics()
    }

    func checkForUpdates() {
        guard !checkingUpdates else { return }
        checkingUpdates = true
        updateError = nil
        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0.4.0"
        Task {
            defer { checkingUpdates = false }
            do {
                latestRelease = try await UpdateChecker.checkLatestRelease(currentVersion: version)
            } catch UpdateError.noReleases {
                updateError = text("No releases have been published yet.")
            } catch {
                updateError = text("Could not check for updates.")
            }
        }
    }

    func clearIssue() { issue = nil }
    var hasModelIssue: Bool { modelIssue != nil }

    private func persistGenerationOptions() {
        defaults.set(generationOptions.maxOutputTokens ?? 0, forKey: "maxOutputTokens")
        defaults.set(generationOptions.allowExtendedContext, forKey: "allowExtendedContext")
        defaults.set(generationOptions.extendedContextLimit, forKey: "extendedContextLimit")
        defaults.set(generationOptions.sampling.kind.rawValue, forKey: "samplingKind")
        defaults.set(generationOptions.sampling.temperature, forKey: "samplingTemperature")
        defaults.set(Int(min(Double(Int.max), Double(generationOptions.sampling.seed))), forKey: "samplingSeed")
        defaults.set(generationOptions.refine.maxRegions, forKey: "refineMaxRegions")
        defaults.set(generationOptions.refine.cropTokenLimit, forKey: "refineCropTokens")
        defaults.set(generationOptions.refine.timeoutSeconds, forKey: "refineTimeout")
    }

    private func persistPostProcessOptions() {
        if let data = try? JSONEncoder().encode(postProcessOptions) {
            defaults.set(data, forKey: "postProcessOptions")
        }
    }
}
