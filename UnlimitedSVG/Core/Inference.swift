import Darwin
import Foundation

public struct InferenceMetrics: Sendable {
    public let tokens: Int
    public let elapsed: Double
    public let tps: Double
    public let firstToken: Double?
    public let peakBytes: Int64?
    public let rssBytes: Int64?
}

public enum InferenceUpdate: Sendable {
    case loading, loaded(Double), encoding, streaming(String, InferenceMetrics, SVGDocument?)
}

public struct InferenceResult: Sendable {
    public enum Status: String, Sendable { case complete, incomplete, repetition, stopped }
    public let status: Status
    public let document: SVGDocument
    public let metrics: InferenceMetrics
}

public enum InferenceError: Error {
    case unavailable, busy, backend, disconnected
}

public actor InferenceEngine {
    private let executable: URL
    private let script: URL
    private var worker: Worker?
    private var model: URL?
    private var operation: UUID?
    private var stopped = false
    private var stopTimer: Task<Void, Never>?

    public init(runtime: URL, script: URL) {
        executable = runtime.appending(path: "bin/python3.12")
        self.script = script
    }

    public func generate(
        model folder: URL, precision: String, image: URL,
        update: @escaping @Sendable (InferenceUpdate) -> Void
    ) async throws -> InferenceResult {
        guard operation == nil else { throw InferenceError.busy }
        if model != folder { unload() }
        if worker == nil {
            worker = try Worker(executable: executable, script: script)
            model = folder
        }
        guard let worker else { throw InferenceError.unavailable }
        let id = UUID()
        operation = id
        stopped = false
        defer {
            stopTimer?.cancel()
            stopTimer = nil
            operation = nil
        }

        var raw = ""
        var metrics = InferenceMetrics(tokens: 0, elapsed: 0, tps: 0, firstToken: nil, peakBytes: nil, rssBytes: nil)
        var repetition: RepeatGuard.Hit?
        var lastPreview = -1.0
        var guardrail = RepeatGuard()
        do {
            try worker.send(.init(kind: "run", model: folder.path, precision: precision, image: image.path))
            for try await event in worker.events {
                switch event.kind {
                case "loading": update(.loading)
                case "loaded": update(.loaded(event.loadSeconds ?? 0))
                case "encoding": update(.encoding)
                case "progress":
                    raw = event.raw ?? raw
                    metrics = event.metrics
                    if repetition == nil, !stopped, let hit = guardrail.feed(raw) {
                        repetition = hit
                        requestStop(id)
                    }
                    if repetition == nil {
                        let preview: SVGDocument?
                        if !raw.isEmpty, metrics.elapsed - lastPreview >= 0.65 {
                            preview = SVGDocument(raw: raw)
                            lastPreview = metrics.elapsed
                        } else {
                            preview = nil
                        }
                        update(.streaming(raw, metrics, preview))
                    }
                case "finished":
                    raw = event.raw ?? raw
                    metrics = event.metrics
                    return finish(raw: raw, metrics: metrics, repetition: repetition, stopped: stopped)
                case "failed": throw InferenceError.backend
                default: throw InferenceError.disconnected
                }
            }
            throw InferenceError.disconnected
        } catch {
            worker.stop()
            self.worker = nil
            model = nil
            if stopped || repetition != nil {
                return finish(raw: raw, metrics: metrics, repetition: repetition, stopped: stopped)
            }
            throw error
        }
    }

    public func cancel() {
        guard let operation, !stopped else { return }
        stopped = true
        requestStop(operation)
    }

    private func requestStop(_ operation: UUID) {
        try? worker?.send(.init(kind: "cancel"))
        stopTimer?.cancel()
        stopTimer = Task {
            do { try await Task.sleep(for: .seconds(5)) } catch { return }
            if self.operation == operation { worker?.stop() }
        }
    }

    public func unload() {
        guard operation == nil else { return }
        worker?.stop(wait: true)
        worker = nil
        model = nil
    }

    private func finish(
        raw: String, metrics: InferenceMetrics, repetition: RepeatGuard.Hit?, stopped: Bool
    ) -> InferenceResult {
        if let repetition {
            let prefix = raw.utf8.prefix(repetition.offset)
            let cut = prefix.lastIndex(of: 62)
            let partial = cut.map { String(decoding: prefix[...$0], as: UTF8.self) } ?? ""
            return InferenceResult(status: .repetition, document: .init(raw: partial), metrics: metrics)
        }
        let document = SVGDocument(raw: raw)
        let status: InferenceResult.Status = document.complete ? .complete : stopped ? .stopped : .incomplete
        return InferenceResult(status: status, document: document, metrics: metrics)
    }
}

private struct WorkerCommand: Encodable {
    let kind: String
    var model: String?
    var precision: String?
    var image: String?
}

private struct WorkerEvent: Decodable, Sendable {
    let kind: String
    let raw: String?
    let tokens: Int?
    let elapsed: Double?
    let tps: Double?
    let loadSeconds: Double?
    let firstToken: Double?
    let peakBytes: Int64?
    let rssBytes: Int64?

    var metrics: InferenceMetrics {
        .init(tokens: tokens ?? 0, elapsed: elapsed ?? 0, tps: tps ?? 0,
              firstToken: firstToken, peakBytes: peakBytes, rssBytes: rssBytes)
    }
}

private final class Worker: Sendable {
    let events: AsyncThrowingStream<WorkerEvent, any Error>
    private let process: Process
    private let input: FileHandle

    init(executable: URL, script: URL) throws {
        guard FileManager.default.isExecutableFile(atPath: executable.path),
              FileManager.default.fileExists(atPath: script.path) else { throw InferenceError.unavailable }
        let process = Process()
        let stdin = Pipe()
        let stdout = Pipe()
        let (events, continuation) = AsyncThrowingStream<WorkerEvent, any Error>.makeStream()
        self.events = events
        self.process = process
        input = stdin.fileHandleForWriting
        guard fcntl(input.fileDescriptor, F_SETNOSIGPIPE, 1) != -1 else { throw InferenceError.unavailable }
        process.executableURL = executable
        process.arguments = ["-I", "-B", "-u", script.path]
        process.environment = [
            "PATH": "/usr/bin:/bin", "HOME": NSHomeDirectory(),
            "TMPDIR": FileManager.default.temporaryDirectory.path,
            "LC_CTYPE": "UTF-8"
        ]
        process.standardInput = stdin
        process.standardOutput = stdout
        process.standardError = FileHandle.standardError
        try process.run()
        let reader = stdout.fileHandleForReading
        DispatchQueue(label: "com.chenlongapps.unlimitedsvg.worker").async {
            defer { try? reader.close() }
            do {
                var buffer = Data()
                let decoder = JSONDecoder()
                while case let data = reader.availableData, !data.isEmpty {
                    buffer.append(data)
                    while let newline = buffer.firstIndex(of: 10) {
                        let event = try decoder.decode(WorkerEvent.self, from: buffer[..<newline])
                        buffer.removeSubrange(...newline)
                        continuation.yield(event)
                    }
                    guard buffer.count < 24_000_000 else { throw InferenceError.disconnected }
                }
                continuation.finish()
            } catch {
                continuation.finish(throwing: error)
            }
        }
    }

    func send(_ command: WorkerCommand) throws {
        guard process.isRunning else { throw InferenceError.disconnected }
        var line = try JSONEncoder().encode(command)
        line.append(10)
        try input.write(contentsOf: line)
    }

    func stop(wait: Bool = false) {
        try? input.close()
        if process.isRunning { process.terminate() }
        if wait { process.waitUntilExit() }
    }

    deinit { stop() }
}
