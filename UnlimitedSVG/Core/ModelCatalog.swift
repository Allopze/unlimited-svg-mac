import CryptoKit
import Foundation

public enum DownloadSource: String, Codable, CaseIterable, Sendable {
    case auto, huggingFace, modelScope

    public var label: String {
        switch self {
        case .auto: "Auto"
        case .huggingFace: "Hugging Face"
        case .modelScope: "ModelScope"
        }
    }
}

public struct ModelEntry: Codable, Identifiable, Sendable {
    public struct File: Codable, Sendable {
        public let name: String
        public let bytes: Int64
        public let sha256: String
    }

    public struct Revision: Codable, Sendable {
        public let repo: String
        public let revision: String

        func url(for file: File, from source: DownloadSource) -> URL {
            // Repository components and filenames are checked when loading the catalog.
            if source == .huggingFace {
                return URL(string: "https://huggingface.co/\(repo)/resolve/\(revision)/\(file.name)")!
            }
            var url = URLComponents(string: "https://modelscope.cn/api/v1/models/\(repo)/repo")!
            url.queryItems = [.init(name: "Revision", value: revision), .init(name: "FilePath", value: file.name)]
            return url.url!
        }
    }

    public let id: String
    public let precision: String
    public let recommended: Bool
    public let recommendedMemoryGiB: Int
    public let directory: String
    public let sources: [String: Revision]
    public let files: [File]
    public var bytes: Int64 { files.reduce(0) { $0 + $1.bytes } }

    public static func catalog(_ data: Data) throws -> [ModelEntry] {
        let entries = try JSONDecoder().decode([Self].self, from: data)
        guard entries.filter(\.recommended).count == 1,
              Set(entries.map(\.id)).count == entries.count,
              Set(entries.map(\.directory)).count == entries.count else { throw ModelError.catalog }
        for entry in entries {
            let names = Set(entry.files.map(\.name))
            guard safe(entry.id), safe(entry.directory), entry.recommendedMemoryGiB > 0,
                  names.count == entry.files.count,
                  names.isSuperset(of: ["config.json", "tokenizer.json", "model.safetensors.index.json", "LICENSE"]),
                  entry.files.contains(where: { $0.name.hasSuffix(".safetensors") }),
                  entry.files.allSatisfy({ safe($0.name) && (1...100_000_000_000).contains($0.bytes)
                      && $0.sha256.wholeMatch(of: /[a-f0-9]{64}/) != nil }),
                  entry.sources[DownloadSource.huggingFace.rawValue] != nil,
                  entry.sources.values.allSatisfy({
                      let components = $0.repo.split(separator: "/", omittingEmptySubsequences: false)
                      return components.count == 2 && components.allSatisfy { safe(String($0)) }
                          && $0.revision.wholeMatch(of: /[a-f0-9]{40}/) != nil
                  }) else { throw ModelError.catalog }
        }
        return entries
    }

    private static func safe(_ component: String) -> Bool {
        component.wholeMatch(of: /[A-Za-z0-9][A-Za-z0-9._-]{0,127}/) != nil
    }
}

public enum ModelError: Error, Equatable {
    case catalog
    case invalidFile(String)
    case invalidCheckpoint
    case unavailable(DownloadSource)
    case failed([DownloadSource])
    case invalidResponse
    case occupied
}

enum ModelFiles {
    struct Stamp: Codable, Equatable {
        let size: Int64
        let modified: Date
        let inode: UInt64
        let volume: UInt64

        init(_ url: URL) throws {
            let values = try FileManager.default.attributesOfItem(atPath: url.path)
            guard values[.type] as? FileAttributeType == .typeRegular,
                  let size = (values[.size] as? NSNumber)?.int64Value,
                  let date = values[.modificationDate] as? Date,
                  let inode = (values[.systemFileNumber] as? NSNumber)?.uint64Value,
                  let volume = (values[.systemNumber] as? NSNumber)?.uint64Value else {
                throw ModelError.invalidFile(url.lastPathComponent)
            }
            self.size = size
            modified = date
            self.inode = inode
            self.volume = volume
        }
    }

    static func verify(_ file: ModelEntry.File, at url: URL) throws -> Stamp {
        let before = try Stamp(url)
        guard before.size == file.bytes else { throw ModelError.invalidFile(file.name) }
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hash = SHA256()
        while let chunk = try handle.read(upToCount: 4 * 1024 * 1024), !chunk.isEmpty {
            try Task.checkCancellation()
            hash.update(data: chunk)
        }
        let hex = hash.finalize().map { String(format: "%02x", $0) }.joined()
        guard hex == file.sha256, try Stamp(url) == before else { throw ModelError.invalidFile(file.name) }
        return before
    }
}
