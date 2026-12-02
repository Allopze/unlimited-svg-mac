import Foundation

public actor ModelStore {
    private struct Receipt: Codable {
        let files: [String: ModelFiles.Stamp]
        let hashes: [String: String]
    }

    public nonisolated let data: URL
    public nonisolated var defaultModels: URL { data.appending(path: "Models") }
    public nonisolated var downloads: URL { data.appending(path: "Downloads") }
    private nonisolated var cache: URL { data.appending(path: "Cache") }
    private let downloader: ModelDownloader
    private var installing = false

    public init(data: URL) {
        self.data = data
        downloader = .init()
    }

    init(data: URL, downloader: ModelDownloader) {
        self.data = data
        self.downloader = downloader
    }

    public func available(_ entry: ModelEntry, in root: URL, imported: URL? = nil) -> URL? {
        let installed = root.appending(path: entry.directory)
        return [installed, imported].compactMap { $0 }.first {
            (try? validate(entry, at: $0)) != nil
        }
    }

    public func validate(_ entry: ModelEntry, at folder: URL) throws {
        let receiptKey = Data(folder.resolvingSymlinksInPath().path.utf8).base64EncodedString()
            .replacingOccurrences(of: "/", with: "_")
        // Keep names short even when the model lives in a deeply nested folder.
        let key = receiptKey.utf8.reduce(UInt64(14695981039346656037)) { ($0 ^ UInt64($1)) &* 1099511628211 }
        let receiptURL = cache.appending(path: "\(entry.id)-\(key).json")
        let previous = try? JSONDecoder().decode(Receipt.self, from: Data(contentsOf: receiptURL))
        let hashes = Dictionary(uniqueKeysWithValues: entry.files.map { ($0.name, $0.sha256) })
        var files: [String: ModelFiles.Stamp] = [:]
        for file in entry.files {
            try Task.checkCancellation()
            let url = folder.appending(path: file.name)
            let stamp = try ModelFiles.Stamp(url)
            guard stamp.size == file.bytes else { throw ModelError.invalidFile(file.name) }
            files[file.name] = stamp
        }
        guard previous?.files != files || previous?.hashes != hashes else { return }
        for file in entry.files {
            files[file.name] = try ModelFiles.verify(file, at: folder.appending(path: file.name))
        }
        struct Index: Decodable { let weight_map: [String: String] }
        struct Configuration: Decodable {
            struct Native: Decodable { let format_version: Int; let precision: String }
            let model_type: String
            let unlimited_svg_mlx: Native
        }
        let decoder = JSONDecoder()
        let index = try decoder.decode(Index.self, from: Data(contentsOf: folder.appending(path: "model.safetensors.index.json")))
        let configuration = try decoder.decode(Configuration.self, from: Data(contentsOf: folder.appending(path: "config.json")))
        guard !index.weight_map.isEmpty,
              Set(index.weight_map.values) == Set(entry.files.map(\.name).filter { $0.hasSuffix(".safetensors") }),
              configuration.model_type == "deepseek_vl_v2",
              configuration.unlimited_svg_mlx.format_version == 1,
              configuration.unlimited_svg_mlx.precision == entry.id
        else { throw ModelError.invalidCheckpoint }
        try? FileManager.default.createDirectory(at: cache, withIntermediateDirectories: true)
        try? JSONEncoder().encode(Receipt(files: files, hashes: hashes)).write(to: receiptURL, options: .atomic)
    }

    public func install(
        _ entry: ModelEntry, root: URL, source: DownloadSource,
        update: @escaping @Sendable (DownloadProgress) -> Void
    ) async throws -> URL {
        guard !installing else { throw ModelError.occupied }
        if let existing = available(entry, in: root) { return existing }
        installing = true
        defer { installing = false }
        let download = downloads.appending(path: entry.id)
        let verified = try await downloader.download(entry, source: source, cache: download, update: update)
        try validate(entry, at: verified)
        let fm = FileManager.default
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        let staging = root.appending(path: ".\(entry.directory).installing")
        let destination = root.appending(path: entry.directory)
        try remove(staging)
        defer { try? remove(staging) }
        try fm.createDirectory(at: staging, withIntermediateDirectories: false)
        for file in entry.files {
            try Task.checkCancellation()
            try fm.copyItem(at: verified.appending(path: file.name), to: staging.appending(path: file.name))
        }
        try validate(entry, at: staging)
        try Task.checkCancellation()
        if fm.fileExists(atPath: destination.path) {
            _ = try fm.replaceItemAt(destination, withItemAt: staging)
        } else {
            try fm.moveItem(at: staging, to: destination)
        }
        try? remove(download)
        return destination
    }

    public func removeDownloaded(_ entry: ModelEntry, from root: URL) throws {
        guard !installing else { throw ModelError.occupied }
        try remove(root.appending(path: entry.directory))
    }

    public func discardDownload(_ entry: ModelEntry) throws {
        guard !installing else { throw ModelError.occupied }
        try remove(downloads.appending(path: entry.id))
    }

    public func cleanTemporaryImages() {
        let fm = FileManager.default
        let files = (try? fm.contentsOfDirectory(at: cache, includingPropertiesForKeys: nil)) ?? []
        for file in files where file.lastPathComponent.hasPrefix("input-") { try? remove(file) }
    }

    public func clearDownloads() throws {
        guard !installing else { throw ModelError.occupied }
        try remove(downloads)
    }

    public func clearData() throws {
        guard !installing else { throw ModelError.occupied }
        try remove(data)
    }

    private func remove(_ url: URL) throws {
        do { try FileManager.default.removeItem(at: url) }
        catch CocoaError.fileNoSuchFile {}
    }
}
