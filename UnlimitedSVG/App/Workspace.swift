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
        let supportedByPillow: Set<String> = ["public.png", "public.jpeg", "com.compuserve.gif",
                                              "public.tiff", "com.microsoft.bmp", "org.webmproject.webp",
                                              "public.avif", "public.jpeg-2000"]
        if let type = CGImageSourceGetType(source), supportedByPillow.contains(type as String) {
            return .init(name: name, fileName: fileName, pixelWidth: pixelWidth, pixelHeight: pixelHeight,
                         data: data, preview: image)
        }
        let png = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(png, UTType.png.identifier as CFString, 1, nil) else {
            throw WorkspaceError.image
        }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else { throw WorkspaceError.image }
        return .init(name: name, fileName: fileName, pixelWidth: pixelWidth, pixelHeight: pixelHeight,
                     data: png as Data, preview: image)
    }
}

enum WorkspaceError: Error { case image, unsupported }

@Observable @MainActor
final class Workspace {
    enum Activity { case checking, ready, loading, encoding, generating, stopping, complete, incomplete, repeated, stopped, failed }
    enum DownloadState { case idle, downloading, pausing, paused, cancelling, failed }
    enum Language: String, CaseIterable { case system, en, zhHans = "zh-Hans" }

    let entries: [ModelEntry]
    let store: ModelStore
    let engine: InferenceEngine
    let defaults: UserDefaults
    var imported: [String: String]
    var refreshTask: Task<Void, Never>?
    private var conversion: Task<Void, Never>?
    var downloadTask: Task<Void, Never>?
    private var idleTask: Task<Void, Never>?
    private var generationID: UUID?
    private var stopRequested = false
    var discard = false

    let supported: Bool
    var language: Language { didSet { defaults.set(language == .system ? nil : language.rawValue, forKey: "language") } }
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
    var image: InputImage?
    private(set) var preview: String?
    private(set) var raw = ""
    private(set) var exportable: String?
    private(set) var metrics: InferenceMetrics?
    private(set) var readingImage = false
    private(set) var copyConfirmation: UUID?
    var showingModels = false
    var showSource = false
    var checkerboard = true
    var zoom = 1.0

    init() {
        let defaults = UserDefaults.standard
        self.defaults = defaults
        let store = ModelStore(data: .applicationSupportDirectory.appending(path: "UnlimitedSVG"))
        self.store = store
        modelsRoot = defaults.string(forKey: "modelsRoot").map { URL(filePath: $0, directoryHint: .isDirectory) } ?? store.defaultModels
        imported = defaults.dictionary(forKey: "imported") as? [String: String] ?? [:]
        language = Language(rawValue: defaults.string(forKey: "language") ?? "") ?? .system
        downloadSource = DownloadSource(rawValue: defaults.string(forKey: "source") ?? "") ?? .auto
        selected = defaults.string(forKey: "selected")
        let resources = Bundle.main.resourceURL ?? Bundle.main.bundleURL
        let catalog = try? Data(contentsOf: resources.appending(path: "Models.json"))
        entries = catalog.flatMap { try? ModelEntry.catalog($0) } ?? []
        engine = InferenceEngine(runtime: resources.appending(path: "Runtime"), script: resources.appending(path: "worker.py"))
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
    var managing: Bool { refreshTask != nil || downloadTask != nil }
    var working: Bool { busy || managing || readingImage }
    var canGenerate: Bool { supported && !working && !readingImage && image != nil && entry.flatMap { readyModels[$0.id] } != nil }
    var canCopy: Bool { exportable != nil || !raw.isEmpty }

    func text(_ key: String.LocalizationValue) -> String {
        if language == .system { return String(localized: key) }
        let resource = Bundle.main.path(forResource: language.rawValue, ofType: "lproj")
        let bundle = resource.flatMap(Bundle.init(path:)) ?? .main
        return String(localized: key, bundle: bundle, locale: locale)
    }

    func display(_ error: any Error) -> String {
        switch error {
        case WorkspaceError.image: text("This image could not be read. Choose an image up to 32 MB and 64 megapixels.")
        case WorkspaceError.unsupported: text("Unlimited SVG requires an Apple Silicon Mac with Metal.")
        case ModelError.catalog: text("The model catalog is missing or damaged.")
        case ModelError.invalidFile, ModelError.invalidCheckpoint: text("The model files do not match the verified checkpoint.")
        case ModelError.unavailable: text("This model is unavailable from the selected source.")
        case ModelError.failed: text("The model could not be downloaded from either configured source. Check your connection and retry.")
        case ModelError.invalidResponse: text("The download server returned an unexpected response. Try again or select another source.")
        case InferenceError.unavailable: text("The bundled inference runtime is missing. Reinstall Unlimited SVG.")
        case InferenceError.backend, InferenceError.disconnected: text("The model worker stopped unexpectedly. Try generating again.")
        case is URLError: text("The download could not connect. Check your connection and retry.")
        default: text("The operation failed. Check that the disk is available and has enough free space.")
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
        } else if let bytes = pasteboard.data(forType: .png) ?? pasteboard.data(forType: .tiff) {
            let name = text("Pasted Image")
            loadImage { try InputImage.read(bytes, name: name, fileName: name) }
        } else {
            issue = WorkspaceError.image
        }
    }

    private func loadImage(_ load: @escaping @Sendable () throws -> InputImage) {
        guard !busy, !readingImage else { return }
        readingImage = true
        Task {
            defer { readingImage = false }
            do {
                let loaded = try await Task.detached(operation: load).value
                resetResult()
                zoom = 1
                image = loaded
                activity = .ready
            } catch {
                issue = error
            }
        }
    }

    func generate() {
        guard canGenerate, let entry, let folder = readyModels[entry.id], let image else { return }
        idleTask?.cancel()
        resetResult()
        activity = .loading
        stopRequested = false
        let id = UUID()
        generationID = id
        conversion = Task { [self] in
            defer { finishConversion() }
            let temporary = store.data.appending(path: "Cache").appending(path: "input-\(id.uuidString)")
            defer { try? FileManager.default.removeItem(at: temporary) }
            do {
                try await store.validate(entry, at: folder)
                try await Task.detached {
                    try FileManager.default.createDirectory(at: temporary.deletingLastPathComponent(), withIntermediateDirectories: true)
                    try image.data.write(to: temporary, options: .atomic)
                }.value
                guard !stopRequested else { activity = .stopped; return }
                let result = try await engine.generate(model: folder, precision: entry.id, image: temporary) { [weak self] update in
                    Task { @MainActor in self?.apply(update, id: id) }
                }
                raw = result.document.source
                preview = result.document.preview
                exportable = result.document.preview
                metrics = result.metrics
                switch result.status {
                case .complete: activity = .complete
                case .incomplete: activity = .incomplete
                case .repetition: activity = .repeated
                case .stopped: activity = .stopped
                }
            } catch {
                if stopRequested { activity = .stopped }
                else { issue = error; activity = .failed }
            }
        }
    }

    func stop() {
        guard busy, !stopRequested else { return }
        stopRequested = true
        activity = .stopping
        Task { await engine.cancel() }
    }

    private func apply(_ update: InferenceUpdate, id: UUID) {
        guard generationID == id, !stopRequested else { return }
        switch update {
        case .loading: activity = .loading
        case .loaded, .encoding: activity = .encoding
        case .streaming(let source, let metrics, let document):
            self.metrics = metrics
            if raw != source { raw = source }
            if let svg = document?.preview { preview = svg }
            if activity != .generating { activity = .generating }
        }
    }

    private func finishConversion() {
        generationID = nil
        conversion = nil
        idleTask = Task {
            do { try await Task.sleep(for: .seconds(300)) } catch { return }
            await engine.unload()
        }
    }

    func resetResult() {
        issue = nil
        raw = ""
        preview = nil
        exportable = nil
        metrics = nil
        copyConfirmation = nil
    }

    func copy() {
        guard let source = exportable ?? (raw.isEmpty ? nil : raw) else { return }
        NSPasteboard.general.clearContents()
        if NSPasteboard.general.setString(source, forType: .string) { copyConfirmation = UUID() }
    }

    func export() {
        guard !busy, let svg = exportable else { return }
        let panel = NSSavePanel()
        panel.nameFieldStringValue = (image?.name ?? "UnlimitedSVG") + ".svg"
        panel.allowedContentTypes = [.svg]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        Task {
            do { try await Task.detached { try Data(svg.utf8).write(to: url, options: .atomic) }.value }
            catch { issue = error }
        }
    }

    func clearIssue() { issue = nil }
    var hasModelIssue: Bool { modelIssue != nil }
}
