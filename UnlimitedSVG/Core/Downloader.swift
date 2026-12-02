import Foundation

public struct DownloadProgress: Sendable {
    public let source: DownloadSource
    public let received: Int64
    public let total: Int64
    public let bytesPerSecond: Double
    public var remaining: Double? {
        bytesPerSecond > 0 ? Double(total - received) / bytesPerSecond : nil
    }
}

struct ModelDownloader: Sendable {
    let protocols: [AnyClass]

    init(protocols: [AnyClass] = []) {
        self.protocols = protocols
    }

    func download(
        _ entry: ModelEntry, source choice: DownloadSource, cache: URL,
        update: @escaping @Sendable (DownloadProgress) -> Void
    ) async throws -> URL {
        let verified = cache.appending(path: "Verified")
        try FileManager.default.createDirectory(at: verified, withIntermediateDirectories: true)
        var missing: [ModelEntry.File] = []
        var completed: Int64 = 0
        for file in entry.files {
            if (try? ModelFiles.verify(file, at: verified.appending(path: file.name))) != nil {
                completed += file.bytes
            } else {
                try Task.checkCancellation()
                missing.append(file)
            }
        }
        if missing.isEmpty { return verified }
        let candidates: [DownloadSource] = choice == .auto ? [.huggingFace, .modelScope] : [choice]
        let sources = candidates.filter { entry.sources[$0.rawValue] != nil }
        guard !sources.isEmpty else { throw ModelError.unavailable(choice) }
        var lastError: (any Error)?
        for source in sources {
            try Task.checkCancellation()
            guard let revision = entry.sources[source.rawValue] else { continue }
            let parts = cache.appending(path: "\(source.rawValue)-\(revision.revision)")
            try FileManager.default.createDirectory(at: parts, withIntermediateDirectories: true)
            do {
                update(.init(source: source, received: completed, total: entry.bytes, bytesPerSecond: 0))
                let missingWeights = missing.filter { $0.name.hasSuffix(".safetensors") }
                try await probe(source: source, revision: revision,
                                files: missingWeights.isEmpty ? entry.files : missingWeights)
                while let file = missing.first {
                    let part = parts.appending(path: file.name + ".part")
                    let destination = verified.appending(path: file.name)
                    let baseline = completed
                    for attempt in 0..<2 {
                        try Task.checkCancellation()
                        do {
                            let existing = try? ModelFiles.Stamp(part)
                            if existing?.size != file.bytes {
                                try await transfer(
                                    url: revision.url(for: file, from: source), file: file, part: part
                                ) { received, speed in
                                    update(.init(source: source, received: baseline + received,
                                                 total: entry.bytes, bytesPerSecond: speed))
                                }
                            }
                            do {
                                _ = try ModelFiles.verify(file, at: part)
                            } catch let error as ModelError {
                                try? FileManager.default.removeItem(at: part)
                                throw error
                            }
                            if FileManager.default.fileExists(atPath: destination.path) {
                                try FileManager.default.removeItem(at: destination)
                            }
                            try FileManager.default.moveItem(at: part, to: destination)
                            break
                        } catch {
                            try Task.checkCancellation()
                            if attempt == 1 || error is CocoaError { throw error }
                        }
                    }
                    missing.removeFirst()
                    completed += file.bytes
                    update(.init(source: source, received: completed, total: entry.bytes, bytesPerSecond: 0))
                }
                return verified
            } catch {
                try Task.checkCancellation()
                if error is CocoaError { throw error }
                lastError = error
            }
        }
        if sources.count == 1, choice != .auto, let lastError { throw lastError }
        throw ModelError.failed(sources)
    }

    func probe(source: DownloadSource, revision: ModelEntry.Revision, files: [ModelEntry.File]) async throws {
        guard let file = files.max(by: { $0.bytes < $1.bytes }) else { throw ModelError.catalog }
        try await transfer(url: revision.url(for: file, from: source), file: file, part: nil)
    }

    private func transfer(
        url: URL, file: ModelEntry.File, part: URL?,
        progress: @escaping @Sendable (Int64, Double) -> Void = { _, _ in }
    ) async throws {
        let delegate = try Transfer(file: file, part: part, progress: progress)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 20
        configuration.timeoutIntervalForResource = part == nil ? 30 : 24 * 60 * 60
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.httpShouldSetCookies = false
        if !protocols.isEmpty { configuration.protocolClasses = protocols }
        let session = URLSession(configuration: configuration, delegate: delegate, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        var request = URLRequest(url: url)
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        if part == nil {
            request.setValue("bytes=0-0", forHTTPHeaderField: "Range")
        } else if delegate.initialOffset > 0 {
            request.setValue("bytes=\(delegate.initialOffset)-", forHTTPHeaderField: "Range")
        }
        let task = session.dataTask(with: request)
        try await withTaskCancellationHandler {
            task.resume()
            try await Task.detached {
                for try await _ in delegate.result.stream {}
            }.value
        } onCancel: {
            task.cancel()
        }
        try Task.checkCancellation()
    }
}

// The URLSession delegate queue serializes every access to the open file handle.
private final class Transfer: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    let result = AsyncThrowingStream<Void, any Error>.makeStream()
    let initialOffset: Int64
    private let file: ModelEntry.File
    private let handle: FileHandle?
    private let progress: @Sendable (Int64, Double) -> Void
    private var received: Int64
    private var responseLimit: Int64 = 0
    private var finished = false
    private var lastReport = Date()
    private var lastBytes: Int64

    init(file: ModelEntry.File, part: URL?, progress: @escaping @Sendable (Int64, Double) -> Void) throws {
        self.file = file
        self.progress = progress
        if let part {
            let fm = FileManager.default
            if !fm.fileExists(atPath: part.path), !fm.createFile(atPath: part.path, contents: nil) {
                throw CocoaError(.fileWriteUnknown)
            }
            let size = try ModelFiles.Stamp(part).size
            let writer = try FileHandle(forWritingTo: part)
            initialOffset = size < file.bytes ? size : 0
            try writer.truncate(atOffset: UInt64(initialOffset))
            try writer.seek(toOffset: UInt64(initialOffset))
            handle = writer
        } else {
            initialOffset = 0
            handle = nil
        }
        received = initialOffset
        lastBytes = initialOffset
    }

    func urlSession(
        _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        guard request.url?.scheme == "https" else { completionHandler(nil); return }
        var redirected = request
        redirected.setValue(task.originalRequest?.value(forHTTPHeaderField: "Range"), forHTTPHeaderField: "Range")
        redirected.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        completionHandler(redirected)
    }

    func urlSession(
        _ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
        completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void
    ) {
        do {
            guard let http = response as? HTTPURLResponse else { throw ModelError.invalidResponse }
            if http.statusCode == 206 {
                let range = http.value(forHTTPHeaderField: "Content-Range") ?? ""
                guard let match = range.wholeMatch(of: /bytes ([0-9]+)-([0-9]+)\/([0-9]+)/),
                      Int64(match.output.1) == initialOffset, let end = Int64(match.output.2),
                      end >= initialOffset, end < file.bytes, Int64(match.output.3) == file.bytes
                else { throw ModelError.invalidResponse }
                responseLimit = end + 1
            } else if http.statusCode == 200, http.expectedContentLength == file.bytes {
                try handle?.truncate(atOffset: 0)
                try handle?.seek(toOffset: 0)
                received = 0
                lastBytes = 0
                responseLimit = file.bytes
            } else {
                throw ModelError.invalidResponse
            }
            if handle == nil {
                finish()
                completionHandler(.cancel)
            } else {
                completionHandler(.allow)
            }
        } catch {
            finish(error)
            completionHandler(.cancel)
        }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard !finished else { return }
        do {
            guard received + Int64(data.count) <= responseLimit else { throw ModelError.invalidResponse }
            try handle?.write(contentsOf: data)
            received += Int64(data.count)
            let now = Date()
            let interval = now.timeIntervalSince(lastReport)
            if interval >= 0.25 || received == file.bytes {
                progress(received, Double(received - lastBytes) / max(interval, 0.01))
                lastReport = now
                lastBytes = received
            }
        } catch {
            finish(error)
            dataTask.cancel()
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
        finish(error ?? (received == file.bytes ? nil : ModelError.invalidResponse))
    }

    private func finish(_ error: (any Error)? = nil) {
        guard !finished else { return }
        finished = true
        try? handle?.close()
        result.continuation.finish(throwing: error)
    }
}
