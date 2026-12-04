import AppKit
import CoreGraphics
import Foundation
import Observation
import SwiftUI
import UniformTypeIdentifiers
import UnlimitedSVGCore

struct BatchItem: Identifiable, Equatable, Sendable {
    enum Status: String, Equatable, Sendable {
        case queued, running, completed, failed, cancelled
    }

    let id: UUID
    let sourceURL: URL
    let fileName: String
    var status: Status
    var tokensGenerated: Int
    var elapsed: Double?
    var similarity: Double?
    var rawSVG: String?
    var exportableSVG: String?
    var processedSVG: String?
    var errorMessage: String?
    var exportedURL: URL?

    init(
        id: UUID = UUID(),
        sourceURL: URL,
        fileName: String? = nil,
        status: Status = .queued,
        tokensGenerated: Int = 0,
        elapsed: Double? = nil,
        similarity: Double? = nil,
        rawSVG: String? = nil,
        exportableSVG: String? = nil,
        processedSVG: String? = nil,
        errorMessage: String? = nil,
        exportedURL: URL? = nil
    ) {
        self.id = id
        self.sourceURL = sourceURL
        self.fileName = fileName ?? sourceURL.lastPathComponent
        self.status = status
        self.tokensGenerated = tokensGenerated
        self.elapsed = elapsed
        self.similarity = similarity
        self.rawSVG = rawSVG
        self.exportableSVG = exportableSVG
        self.processedSVG = processedSVG
        self.errorMessage = errorMessage
        self.exportedURL = exportedURL
    }

    var bestSVG: String? {
        processedSVG ?? exportableSVG
    }
}

@Observable @MainActor
final class BatchQueue {
    private enum StopMode {
        case none, pause, cancel
    }

    private struct PreparedInput: Sendable {
        let inferenceData: Data
        let pixelSize: CGSize
        let alphaBackground: UnlimitedSVGCore.RGBColor
    }

    private struct ExportJob: Sendable {
        let id: UUID
        let stem: String
        let svg: String
    }

    private nonisolated static let supportedExtensions: Set<String> = [
        "png", "jpg", "jpeg", "webp", "heic", "tiff", "tif", "bmp", "gif"
    ]
    private nonisolated static let maxInputBytes = 32 * 1024 * 1024

    private let engine: InferenceEngine
    var items: [BatchItem] = []
    var isRunning = false
    var isPaused = false
    var selectedItemID: UUID?
    private var runnerTask: Task<Void, Never>?
    private var drainingTask: Task<Void, Never>?
    private var activeRunID: UUID?
    private var stopMode: StopMode = .none

    init(engine: InferenceEngine) {
        self.engine = engine
    }

    var completedCount: Int {
        items.count { $0.status == .completed }
    }

    var failedCount: Int {
        items.count { $0.status == .failed }
    }

    var pendingCount: Int {
        items.count { $0.status == .queued || $0.status == .running }
    }

    var totalCount: Int {
        items.count
    }

    var canStart: Bool {
        !isRunning && items.contains { $0.status == .queued || $0.status == .cancelled }
    }

    func enqueue(urls: [URL]) {
        var seen = Set(items.map { $0.sourceURL.standardizedFileURL })
        var discovered: [URL] = []

        for url in urls where url.isFileURL {
            var isDir: ObjCBool = false
            if FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir), isDir.boolValue {
                discovered.append(contentsOf: scanDirectory(url))
            } else if Self.isSupportedImageURL(url) {
                discovered.append(url)
            }
        }

        for url in discovered {
            let standardized = url.standardizedFileURL
            guard seen.insert(standardized).inserted else { continue }
            items.append(BatchItem(sourceURL: standardized, fileName: standardized.lastPathComponent))
        }
    }

    func addFilesViaPanel() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = true
        panel.canChooseFiles = true
        panel.allowedContentTypes = [.image, .folder]
        guard panel.runModal() == .OK else { return }
        enqueue(urls: panel.urls)
    }

    func remove(_ id: UUID) {
        guard let index = items.firstIndex(where: { $0.id == id }),
              items[index].status != .running else { return }
        items.remove(at: index)
        if selectedItemID == id {
            selectedItemID = nil
        }
    }

    func retry(_ id: UUID) {
        guard let index = items.firstIndex(where: { $0.id == id }),
              items[index].status != .running else { return }
        items[index].status = .queued
        items[index].tokensGenerated = 0
        items[index].elapsed = nil
        items[index].similarity = nil
        items[index].rawSVG = nil
        items[index].exportableSVG = nil
        items[index].processedSVG = nil
        items[index].errorMessage = nil
        items[index].exportedURL = nil
    }

    func clearCompleted() {
        let removedIDs = Set(items.lazy.filter { $0.status == .completed }.map(\.id))
        items.removeAll { $0.status == .completed }
        if let selectedItemID, removedIDs.contains(selectedItemID) {
            self.selectedItemID = nil
        }
    }

    func clearAll() {
        stopMode = .cancel
        if let active = runnerTask {
            drainingTask = active
            active.cancel()
        }
        runnerTask = nil
        activeRunID = nil
        isRunning = false
        isPaused = false
        items.removeAll()
        selectedItemID = nil
    }

    func start(
        model: (entry: ModelEntry, folder: URL),
        generationOptions: GenerationOptions,
        postProcessOptions: SVGPostProcessOptions,
        preprocessOptions: ImagePreprocessOptions
    ) {
        guard !isRunning else { return }

        for index in items.indices where items[index].status == .cancelled {
            items[index].status = .queued
            items[index].tokensGenerated = 0
            items[index].errorMessage = nil
        }

        guard items.contains(where: { $0.status == .queued }) else { return }

        let runID = UUID()
        let priorDrain = drainingTask
        drainingTask = nil
        activeRunID = runID
        isRunning = true
        isPaused = false
        stopMode = .none

        runnerTask = Task { [weak self] in
            await priorDrain?.value
            guard let self, self.activeRunID == runID else { return }

            defer {
                if self.activeRunID == runID {
                    self.isRunning = false
                    self.runnerTask = nil
                    self.activeRunID = nil
                    self.stopMode = .none
                    if !self.items.contains(where: { $0.status == .queued }) {
                        self.isPaused = false
                    }
                }
            }

            while !Task.isCancelled && self.stopMode == .none {
                guard let nextID = self.items.first(where: { $0.status == .queued })?.id else {
                    break
                }
                await self.processItem(
                    id: nextID,
                    runID: runID,
                    model: model,
                    generationOptions: generationOptions,
                    postProcessOptions: postProcessOptions,
                    preprocessOptions: preprocessOptions
                )
            }

            if self.activeRunID == runID, self.stopMode == .cancel {
                for idx in self.items.indices where self.items[idx].status == .queued {
                    self.items[idx].status = .cancelled
                }
            }
        }
    }

    func pause() {
        guard isRunning, stopMode == .none else { return }
        stopMode = .pause
        isPaused = true
        runnerTask?.cancel()
    }

    func cancelAll() {
        let hadActiveRunner = runnerTask != nil
        if hadActiveRunner {
            stopMode = .cancel
            isPaused = false
            runnerTask?.cancel()
        } else {
            isPaused = false
        }
        for idx in items.indices where items[idx].status == .queued {
            items[idx].status = .cancelled
        }
    }

    func exportAll(to folder: URL? = nil, format: FileExportFormat = .svg) async -> Int {
        let jobs: [ExportJob] = items.compactMap { item in
            guard item.status == .completed, let svg = item.bestSVG else { return nil }
            let stem = item.sourceURL.deletingPathExtension().lastPathComponent
            let cleanStem = stem.isEmpty ? "Untitled" : stem
            return ExportJob(id: item.id, stem: cleanStem, svg: svg)
        }
        guard !jobs.isEmpty else { return 0 }

        let destinationFolder: URL
        if let folder {
            destinationFolder = folder
        } else {
            let panel = NSOpenPanel()
            panel.canChooseDirectories = true
            panel.canChooseFiles = false
            panel.canCreateDirectories = true
            panel.prompt = "Export"
            guard panel.runModal() == .OK, let selectedURL = panel.url else { return 0 }
            destinationFolder = selectedURL
        }

        let exported: [(id: UUID, url: URL)] = await Task.detached(priority: .userInitiated) {
            let fm = FileManager.default
            do {
                try fm.createDirectory(at: destinationFolder, withIntermediateDirectories: true)
            } catch {
                return []
            }

            let ext = Self.fileExtension(for: format)
            var used = Set<URL>()
            var results: [(UUID, URL)] = []

            for job in jobs {
                if Task.isCancelled { break }
                do {
                    let data = try Self.encodeExportData(job.svg, format: format)
                    let target = Self.uniqueFileURL(in: destinationFolder, stem: job.stem, ext: ext, used: &used)
                    try data.write(to: target, options: .atomic)
                    results.append((job.id, target))
                } catch {
                    continue
                }
            }
            return results
        }.value

        for (id, url) in exported {
            if let idx = items.firstIndex(where: { $0.id == id }) {
                items[idx].exportedURL = url
            }
        }
        return exported.count
    }

    // MARK: - Execution Helpers

    private func processItem(
        id itemID: UUID,
        runID: UUID,
        model: (entry: ModelEntry, folder: URL),
        generationOptions: GenerationOptions,
        postProcessOptions: SVGPostProcessOptions,
        preprocessOptions: ImagePreprocessOptions
    ) async {
        guard activeRunID == runID,
              let startIndex = items.firstIndex(where: { $0.id == itemID }) else {
            return
        }

        let sourceURL = items[startIndex].sourceURL
        items[startIndex].status = .running
        items[startIndex].tokensGenerated = 0
        items[startIndex].elapsed = nil
        items[startIndex].similarity = nil
        items[startIndex].errorMessage = nil

        do {
            let prepared = try await Task.detached(priority: .userInitiated) {
                try Self.loadAndPrepareInput(at: sourceURL, options: preprocessOptions)
            }.value

            if Task.isCancelled || stopMode != .none {
                handleItemCancellation(itemID: itemID, runID: runID)
                return
            }

            var effectiveOptions = generationOptions
            effectiveOptions.alphaBackground = prepared.alphaBackground

            let result = try await engine.generate(
                model: model.folder,
                precision: model.entry.id,
                image: prepared.inferenceData,
                options: effectiveOptions
            ) { [weak self] update in
                guard case .streaming(_, let metrics, _) = update else { return }
                let tokenCount = metrics.tokens
                Task { @MainActor [weak self] in
                    guard let self,
                          self.activeRunID == runID,
                          let idx = self.items.firstIndex(where: { $0.id == itemID }),
                          self.items[idx].status == .running,
                          self.items[idx].tokensGenerated != tokenCount else { return }
                    self.items[idx].tokensGenerated = tokenCount
                }
            }

            guard activeRunID == runID else { return }

            if Task.isCancelled || stopMode != .none || result.status == .stopped {
                handleItemCancellation(itemID: itemID, runID: runID)
                return
            }

            guard let previewSVG = result.document.preview else {
                if let idx = items.firstIndex(where: { $0.id == itemID }) {
                    items[idx].status = .failed
                    items[idx].tokensGenerated = result.metrics.tokens
                    items[idx].elapsed = result.metrics.elapsed
                    items[idx].rawSVG = result.document.source
                    items[idx].exportableSVG = nil
                    items[idx].processedSVG = nil
                    items[idx].errorMessage = "No usable SVG was generated."
                }
                return
            }

            let pixelSize = prepared.pixelSize
            let postResult = await Task.detached(priority: .userInitiated) {
                SVGPostProcessor.process(previewSVG, imagePixelSize: pixelSize, options: postProcessOptions)
            }.value

            var similarity = result.metrics.similarity
            if similarity == nil, !Task.isCancelled, stopMode == .none {
                similarity = await engine.evaluateVisualQuality(
                    svg: previewSVG,
                    image: prepared.inferenceData,
                    alphaBackground: effectiveOptions.alphaBackground
                )?.similarity
            }

            guard activeRunID == runID else { return }
            if Task.isCancelled || stopMode != .none {
                handleItemCancellation(itemID: itemID, runID: runID)
                return
            }

            if let idx = items.firstIndex(where: { $0.id == itemID }) {
                items[idx].status = .completed
                items[idx].tokensGenerated = result.metrics.tokens
                items[idx].elapsed = result.metrics.elapsed
                items[idx].similarity = similarity
                items[idx].rawSVG = result.document.source
                items[idx].exportableSVG = previewSVG
                items[idx].processedSVG = postResult.svg
                items[idx].errorMessage = nil
            }
        } catch {
            guard activeRunID == runID else { return }
            if error is CancellationError || Task.isCancelled || stopMode != .none {
                handleItemCancellation(itemID: itemID, runID: runID)
                return
            }
            if let idx = items.firstIndex(where: { $0.id == itemID }) {
                items[idx].status = .failed
                items[idx].errorMessage = Self.describeError(error)
            }
        }
    }

    private func handleItemCancellation(itemID: UUID, runID: UUID) {
        guard activeRunID == runID,
              let idx = items.firstIndex(where: { $0.id == itemID }) else { return }
        switch stopMode {
        case .pause:
            items[idx].status = .queued
            items[idx].tokensGenerated = 0
            items[idx].errorMessage = nil
        case .cancel, .none:
            items[idx].status = .cancelled
            items[idx].errorMessage = nil
        }
    }

    // MARK: - Pure / Nonisolated Helpers

    private nonisolated static func isSupportedImageURL(_ url: URL) -> Bool {
        supportedExtensions.contains(url.pathExtension.lowercased())
    }

    private func scanDirectory(_ directory: URL) -> [URL] {
        guard let enumerator = FileManager.default.enumerator(
            at: directory,
            includingPropertiesForKeys: [.isRegularFileKey, .isDirectoryKey],
            options: [.skipsHiddenFiles, .skipsPackageDescendants]
        ) else {
            return []
        }

        var found: [URL] = []
        for case let candidate as URL in enumerator {
            let values = try? candidate.resourceValues(forKeys: [.isRegularFileKey])
            if values?.isRegularFile == true, Self.isSupportedImageURL(candidate) {
                found.append(candidate)
            }
        }
        return found.sorted {
            $0.standardizedFileURL.path.localizedStandardCompare($1.standardizedFileURL.path) == .orderedAscending
        }
    }

    private nonisolated static func loadAndPrepareInput(
        at url: URL,
        options: ImagePreprocessOptions
    ) throws -> PreparedInput {
        try Task.checkCancellation()
        let resourceValues = try url.resourceValues(forKeys: [.fileSizeKey])
        let fileSize = resourceValues.fileSize ?? 0
        guard fileSize > 0, fileSize <= maxInputBytes else {
            throw ImagePreprocessError.invalidImage
        }

        let rawData = try Data(contentsOf: url)
        guard !rawData.isEmpty, rawData.count <= maxInputBytes else {
            throw ImagePreprocessError.invalidImage
        }
        try Task.checkCancellation()

        let preprocessed = try ImagePreprocessor.process(rawData, options: options)
        let resolvedBG = UnlimitedSVGCore.RGBColor(
            r: preprocessed.resolvedAlphaBackground.r,
            g: preprocessed.resolvedAlphaBackground.g,
            b: preprocessed.resolvedAlphaBackground.b
        )
        let inferenceData = options.isIdentity ? rawData : preprocessed.pngData
        return PreparedInput(
            inferenceData: inferenceData,
            pixelSize: CGSize(width: preprocessed.pixelWidth, height: preprocessed.pixelHeight),
            alphaBackground: resolvedBG
        )
    }

    private nonisolated static func fileExtension(for format: FileExportFormat) -> String {
        switch format {
        case .svg: "svg"
        case .pdf: "pdf"
        case .png1x, .png2x, .png3x: "png"
        }
    }

    private nonisolated static func encodeExportData(_ svg: String, format: FileExportFormat) throws -> Data {
        switch format {
        case .svg:
            Data(svg.utf8)
        case .pdf:
            try SVGExporter.renderPDF(svg)
        case .png1x:
            try SVGExporter.renderPNG(svg, scale: 1)
        case .png2x:
            try SVGExporter.renderPNG(svg, scale: 2)
        case .png3x:
            try SVGExporter.renderPNG(svg, scale: 3)
        }
    }

    private nonisolated static func uniqueFileURL(
        in folder: URL,
        stem: String,
        ext: String,
        used: inout Set<URL>
    ) -> URL {
        let fm = FileManager.default
        let primary = folder.appending(path: "\(stem).\(ext)").standardizedFileURL
        if !fm.fileExists(atPath: primary.path), used.insert(primary).inserted {
            return primary
        }
        var counter = 2
        while true {
            let candidate = folder.appending(path: "\(stem)-\(counter).\(ext)").standardizedFileURL
            if !fm.fileExists(atPath: candidate.path), used.insert(candidate).inserted {
                return candidate
            }
            counter += 1
        }
    }

    private nonisolated static func describeError(_ error: any Error) -> String {
        switch error {
        case InferenceError.invalidImage, ImagePreprocessError.invalidImage:
            "Could not read image (up to 32 MB / 64 MP)."
        case ImagePreprocessError.cropFailed:
            "Could not apply crop region."
        case ImagePreprocessError.backgroundRemovalUnavailable:
            "Background removal is unavailable."
        case ImagePreprocessError.noForegroundDetected:
            "No foreground subject was detected."
        case ImagePreprocessError.encodeFailed:
            "Failed to encode preprocessed image."
        case InferenceError.unavailable:
            "Apple Silicon Mac with Metal is required."
        case InferenceError.invalidCheckpoint:
            "Model checkpoint files are invalid."
        case InferenceError.insufficientMemory:
            "Insufficient Metal memory for this model."
        case InferenceError.busy:
            "Inference engine is busy."
        case InferenceError.backend:
            "Inference failed."
        default:
            error.localizedDescription
        }
    }
}

struct BatchSidebarView: View {
    @Bindable var queue: BatchQueue
    let readyModel: (entry: ModelEntry, folder: URL)?
    let generationOptions: GenerationOptions
    let postProcessOptions: SVGPostProcessOptions
    let preprocessOptions: ImagePreprocessOptions
    let onSelectItem: (BatchItem) -> Void
    let onClose: () -> Void

    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorSchemeContrast) private var contrast
    @State private var isDropping = false

    private var finishedCount: Int {
        queue.completedCount + queue.failedCount
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider().opacity(0.45)

            if !queue.items.isEmpty {
                progressHeader
                Divider().opacity(0.45)
            }

            itemList
                .frame(maxWidth: .infinity, maxHeight: .infinity)

            Divider().opacity(0.45)
            footer
        }
        .frame(width: 280)
        .frame(maxHeight: .infinity)
        .background {
            if reduceTransparency {
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .fill(Color(nsColor: .controlBackgroundColor))
                    .overlay {
                        RoundedRectangle(cornerRadius: 16, style: .continuous)
                            .strokeBorder(Color.primary.opacity(contrast == .increased ? 0.45 : 0.18))
                    }
            }
        }
        .modifier(BatchGlassSurface(reduceTransparency: reduceTransparency))
        .overlay {
            if isDropping {
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .strokeBorder(Color.accentColor, lineWidth: 2)
                    .padding(3)
                    .allowsHitTesting(false)
            }
        }
        .dropDestination(for: URL.self) { urls, _ in
            let fileURLs = urls.filter(\.isFileURL)
            guard !fileURLs.isEmpty else { return false }
            queue.enqueue(urls: fileURLs)
            return true
        } isTargeted: { isDropping = $0 }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.16), value: isDropping)
    }

    private var header: some View {
        HStack(spacing: 8) {
            Text("Batch Queue")
                .font(.headline)

            if queue.totalCount > 0 {
                Text("\(queue.completedCount)/\(queue.totalCount)")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Color.primary.opacity(0.08), in: Capsule())
            }

            Spacer(minLength: 4)

            Button("Add…", systemImage: "plus") {
                queue.addFilesViaPanel()
            }
            .buttonStyle(.borderless)
            .controlSize(.small)
            .help("Add images or folders to batch queue")

            Button("Close", systemImage: "xmark", action: onClose)
                .labelStyle(.iconOnly)
                .buttonStyle(.borderless)
                .controlSize(.small)
                .help("Close Batch Queue")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
    }

    private var progressHeader: some View {
        VStack(alignment: .leading, spacing: 6) {
            ProgressView(
                value: Double(finishedCount),
                total: Double(max(1, queue.totalCount))
            )
            .progressViewStyle(.linear)

            HStack(spacing: 6) {
                Text(statusSummary)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
                Spacer()
                if readyModel == nil && !queue.isRunning {
                    Text("No model ready")
                        .font(.caption2)
                        .foregroundStyle(.orange)
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }

    private var statusSummary: String {
        if queue.isRunning {
            return queue.stopModeDescription
        }
        if queue.isPaused {
            return "Paused · \(queue.pendingCount) remaining"
        }
        if queue.failedCount > 0 {
            return "\(queue.completedCount) done · \(queue.failedCount) failed"
        }
        return "\(queue.completedCount) of \(queue.totalCount) completed"
    }

    @ViewBuilder
    private var itemList: some View {
        if queue.items.isEmpty {
            VStack(spacing: 10) {
                Image(systemName: "square.stack.3d.down.right")
                    .font(.system(size: 26))
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
                Text("No Queued Images")
                    .font(.callout.weight(.medium))
                Text("Drop images or folders here, or click Add… to build a batch.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                Button("Add Images…") {
                    queue.addFilesViaPanel()
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
            .padding(20)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ScrollView {
                LazyVStack(spacing: 4) {
                    ForEach(queue.items) { item in
                        BatchItemRow(
                            item: item,
                            isSelected: queue.selectedItemID == item.id,
                            onSelect: {
                                guard item.status == .completed else { return }
                                queue.selectedItemID = item.id
                                onSelectItem(item)
                            },
                            onRetry: { queue.retry(item.id) },
                            onRemove: { queue.remove(item.id) }
                        )
                    }
                }
                .padding(8)
            }
        }
    }

    private var footer: some View {
        HStack(spacing: 6) {
            if queue.isRunning {
                Button {
                    queue.pause()
                } label: {
                    Label("Pause", systemImage: "pause.fill")
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)

                Button("Cancel", systemImage: "stop.fill") {
                    queue.cancelAll()
                }
                .labelStyle(.iconOnly)
                .buttonStyle(.bordered)
                .controlSize(.small)
                .help("Cancel remaining batch items")
            } else {
                Button {
                    guard let readyModel else { return }
                    queue.start(
                        model: readyModel,
                        generationOptions: generationOptions,
                        postProcessOptions: postProcessOptions,
                        preprocessOptions: preprocessOptions
                    )
                } label: {
                    Label(queue.isPaused ? "Resume" : "Start", systemImage: "play.fill")
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .disabled(readyModel == nil || !queue.canStart)
            }

            Spacer(minLength: 2)

            Menu {
                Button("Export as SVG…") { runExport(format: .svg) }
                Button("Export as PDF…") { runExport(format: .pdf) }
                Divider()
                Button("Export as PNG (1×)…") { runExport(format: .png1x) }
                Button("Export as PNG (2×)…") { runExport(format: .png2x) }
                Button("Export as PNG (3×)…") { runExport(format: .png3x) }
            } label: {
                Label("Export All…", systemImage: "square.and.arrow.up")
            } primaryAction: {
                runExport(format: .svg)
            }
            .controlSize(.small)
            .disabled(queue.completedCount == 0 || queue.isRunning)
            .help("Export completed SVGs to a folder")

            Menu {
                Button("Clear Completed") {
                    queue.clearCompleted()
                }
                .disabled(queue.completedCount == 0)

                Button("Clear All", role: .destructive) {
                    queue.clearAll()
                }
            } label: {
                Text("Clear")
            } primaryAction: {
                queue.clearAll()
            }
            .controlSize(.small)
            .disabled(queue.items.isEmpty)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 9)
    }

    private func runExport(format: FileExportFormat) {
        Task {
            _ = await queue.exportAll(format: format)
        }
    }
}

private extension BatchQueue {
    var stopModeDescription: String {
        if isPaused { return "Pausing…" }
        return "\(finishedInRun) of \(totalCount) processed"
    }

    private var finishedInRun: Int {
        completedCount + failedCount
    }
}

private struct BatchGlassSurface: ViewModifier {
    let reduceTransparency: Bool

    func body(content: Content) -> some View {
        if reduceTransparency {
            content
        } else {
            content.glassEffect(.regular, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        }
    }
}

private struct BatchItemRow: View {
    let item: BatchItem
    let isSelected: Bool
    let onSelect: () -> Void
    let onRetry: () -> Void
    let onRemove: () -> Void

    @State private var isHovering = false

    var body: some View {
        HStack(spacing: 8) {
            statusIcon
                .frame(width: 16, height: 16)

            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: item.fileName)
                    .font(.callout.weight(isSelected ? .semibold : .regular))
                    .lineLimit(1)
                    .truncationMode(.middle)

                subtitleView
                    .font(.caption2)
                    .foregroundStyle(item.status == .failed ? AnyShapeStyle(.orange) : AnyShapeStyle(.secondary))
                    .lineLimit(1)
            }

            Spacer(minLength: 4)

            if isHovering && item.status != .running {
                HStack(spacing: 2) {
                    if item.status == .failed || item.status == .cancelled {
                        Button("Retry", systemImage: "arrow.clockwise", action: onRetry)
                            .labelStyle(.iconOnly)
                            .buttonStyle(.borderless)
                            .controlSize(.mini)
                            .help("Retry item")
                    }
                    Button("Remove", systemImage: "xmark", action: onRemove)
                        .labelStyle(.iconOnly)
                        .buttonStyle(.borderless)
                        .controlSize(.mini)
                        .help("Remove from queue")
                }
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .background {
            if isSelected {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(Color.accentColor.opacity(0.16))
            } else if isHovering {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(Color.primary.opacity(0.06))
            }
        }
        .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        .onHover { isHovering = $0 }
        .onTapGesture {
            onSelect()
        }
        .contextMenu {
            if item.status == .completed {
                Button("Inspect Result", systemImage: "eye", action: onSelect)
            }
            if let exportedURL = item.exportedURL {
                Button("Reveal Exported File", systemImage: "folder") {
                    NSWorkspace.shared.activateFileViewerSelecting([exportedURL])
                }
            }
            if item.status == .failed || item.status == .cancelled || item.status == .completed {
                Button("Retry", systemImage: "arrow.clockwise", action: onRetry)
            }
            if item.status != .running {
                Divider()
                Button("Remove", systemImage: "trash", role: .destructive, action: onRemove)
            }
        }
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder
    private var statusIcon: some View {
        switch item.status {
        case .queued:
            Image(systemName: "clock")
                .font(.caption)
                .foregroundStyle(.secondary)
        case .running:
            ProgressView()
                .controlSize(.small)
        case .completed:
            Image(systemName: "checkmark.circle.fill")
                .font(.caption)
                .foregroundStyle(Color(nsColor: .systemGreen))
        case .failed:
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.caption)
                .foregroundStyle(Color(nsColor: .systemOrange))
        case .cancelled:
            Image(systemName: "slash.circle")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    @ViewBuilder
    private var subtitleView: some View {
        switch item.status {
        case .queued:
            Text("Queued")
        case .running:
            Text("\(item.tokensGenerated, format: .number) tokens…")
                .monospacedDigit()
        case .completed:
            HStack(spacing: 5) {
                Text("\(item.tokensGenerated, format: .number) tok")
                if let elapsed = item.elapsed {
                    Text("\(elapsed, format: .number.precision(.fractionLength(1)))s")
                }
                if let similarity = item.similarity {
                    Text(similarity, format: .percent.precision(.fractionLength(0)))
                        .foregroundStyle(.primary)
                }
            }
            .monospacedDigit()
        case .failed:
            Text(verbatim: item.errorMessage ?? "Conversion failed")
                .help(item.errorMessage ?? "Conversion failed")
        case .cancelled:
            Text("Cancelled")
        }
    }
}
