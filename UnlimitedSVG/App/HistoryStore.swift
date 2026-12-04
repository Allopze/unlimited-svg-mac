import AppKit
import CoreGraphics
import CryptoKit
import Foundation
import Observation
import SwiftUI
import UnlimitedSVGCore

struct ConversionSnapshot: Identifiable, Codable, Equatable, Sendable {
    let id: UUID
    let createdAt: Date
    let imageDigestHex: String
    let imageName: String
    let pixelWidth: Int
    let pixelHeight: Int
    let modelID: String
    let mode: String
    let tokenBudget: Int
    let tokens: Int
    let elapsed: Double
    let similarity: Double?
    let status: String
    let rawSVG: String
    let sanitizedSVG: String?
    let thumbnailFilename: String?

    init(
        id: UUID = UUID(),
        createdAt: Date = Date(),
        imageDigestHex: String,
        imageName: String,
        pixelWidth: Int,
        pixelHeight: Int,
        modelID: String,
        mode: String,
        tokenBudget: Int,
        tokens: Int,
        elapsed: Double,
        similarity: Double?,
        status: String,
        rawSVG: String,
        sanitizedSVG: String?,
        thumbnailFilename: String?
    ) {
        self.id = id
        self.createdAt = createdAt
        self.imageDigestHex = imageDigestHex
        self.imageName = imageName
        self.pixelWidth = pixelWidth
        self.pixelHeight = pixelHeight
        self.modelID = modelID
        self.mode = mode
        self.tokenBudget = tokenBudget
        self.tokens = tokens
        self.elapsed = elapsed
        self.similarity = similarity
        self.status = status
        self.rawSVG = rawSVG
        self.sanitizedSVG = sanitizedSVG
        self.thumbnailFilename = thumbnailFilename
    }
}

@Observable @MainActor
final class HistoryStore {
    private static let maxEntriesKey = "historyMaxEntries"
    private static let defaultMaxEntries = 50
    private static let maxEntriesRange = 10...250
    private nonisolated static let indexFilename = "index.json"
    private nonisolated static let thumbnailEdge: CGFloat = 128

    let directory: URL
    private let defaults: UserDefaults
    var maxEntries: Int {
        didSet {
            let clamped = Self.clampMaxEntries(maxEntries)
            if maxEntries != clamped {
                maxEntries = clamped
                return
            }
            defaults.set(clamped, forKey: Self.maxEntriesKey)
            trimToMaxEntriesIfNeeded()
        }
    }
    private(set) var snapshots: [ConversionSnapshot] = []
    private(set) var thumbnailRevision: UInt64 = 0

    private let thumbnailCache = NSCache<NSString, NSImage>()
    private var persistenceTask: Task<Void, Never>?

    init(
        directory: URL = .applicationSupportDirectory.appending(path: "UnlimitedSVG/History"),
        defaults: UserDefaults = .standard
    ) {
        self.directory = directory
        self.defaults = defaults
        let initialLimit: Int = if defaults.object(forKey: Self.maxEntriesKey) != nil {
            Self.clampMaxEntries(defaults.integer(forKey: Self.maxEntriesKey))
        } else {
            Self.defaultMaxEntries
        }
        self.maxEntries = initialLimit

        let indexURL = directory.appending(path: Self.indexFilename)
        if let data = try? Data(contentsOf: indexURL),
           let loaded = try? JSONDecoder().decode([ConversionSnapshot].self, from: data) {
            if loaded.count > initialLimit {
                let kept = Array(loaded.prefix(initialLimit))
                let droppedThumbnails = loaded.dropFirst(initialLimit).compactMap(\.thumbnailFilename)
                self.snapshots = kept
                enqueuePersistence { [directory] in
                    Self.removeThumbnails(droppedThumbnails, in: directory)
                    Self.writeIndex(kept, to: directory)
                }
            } else {
                self.snapshots = loaded
            }
        }
    }

    func record(
        imageData: Data,
        imageName: String,
        pixelWidth: Int,
        pixelHeight: Int,
        modelID: String,
        mode: GenerationMode,
        tokenBudget: Int,
        tokens: Int,
        elapsed: Double,
        similarity: Double?,
        status: InferenceResult.Status,
        rawSVG: String,
        sanitizedSVG: String?
    ) {
        let id = UUID()
        let digest = Self.sha256Hex(of: imageData)
        let candidateThumbnail = sanitizedSVG != nil ? "\(id.uuidString).png" : nil

        let snapshot = ConversionSnapshot(
            id: id,
            createdAt: Date(),
            imageDigestHex: digest,
            imageName: imageName,
            pixelWidth: pixelWidth,
            pixelHeight: pixelHeight,
            modelID: modelID,
            mode: mode.rawValue,
            tokenBudget: tokenBudget,
            tokens: tokens,
            elapsed: elapsed,
            similarity: similarity,
            status: Self.statusString(status),
            rawSVG: rawSVG,
            sanitizedSVG: sanitizedSVG,
            thumbnailFilename: candidateThumbnail
        )

        snapshots.insert(snapshot, at: 0)
        let droppedThumbnails = trimExcessSnapshots()
        let currentSnapshots = snapshots

        enqueuePersistence { [weak self, directory, id, sanitizedSVG, candidateThumbnail, droppedThumbnails, currentSnapshots] in
            let fm = FileManager.default
            try? fm.createDirectory(at: directory, withIntermediateDirectories: true)
            Self.removeThumbnails(droppedThumbnails, in: directory)

            var thumbnailSaved = false
            if let sanitizedSVG, let candidateThumbnail {
                let intrinsic = SVGExporter.intrinsicSize(of: sanitizedSVG)
                let maxEdge = max(intrinsic.width, intrinsic.height)
                let scale = maxEdge > 0 ? (Self.thumbnailEdge / maxEdge) : 1.0
                if let pngData = try? SVGExporter.renderPNG(sanitizedSVG, scale: scale) {
                    do {
                        try pngData.write(to: directory.appending(path: candidateThumbnail), options: .atomic)
                        thumbnailSaved = true
                    } catch {
                        thumbnailSaved = false
                    }
                }
            }

            let persistedSnapshots: [ConversionSnapshot]
            if candidateThumbnail != nil, !thumbnailSaved {
                persistedSnapshots = currentSnapshots.map { item in
                    guard item.id == id else { return item }
                    return ConversionSnapshot(
                        id: item.id,
                        createdAt: item.createdAt,
                        imageDigestHex: item.imageDigestHex,
                        imageName: item.imageName,
                        pixelWidth: item.pixelWidth,
                        pixelHeight: item.pixelHeight,
                        modelID: item.modelID,
                        mode: item.mode,
                        tokenBudget: item.tokenBudget,
                        tokens: item.tokens,
                        elapsed: item.elapsed,
                        similarity: item.similarity,
                        status: item.status,
                        rawSVG: item.rawSVG,
                        sanitizedSVG: item.sanitizedSVG,
                        thumbnailFilename: nil
                    )
                }
                await MainActor.run { [weak self] in
                    guard let self,
                          let idx = self.snapshots.firstIndex(where: { $0.id == id }) else { return }
                    let current = self.snapshots[idx]
                    self.snapshots[idx] = ConversionSnapshot(
                        id: current.id,
                        createdAt: current.createdAt,
                        imageDigestHex: current.imageDigestHex,
                        imageName: current.imageName,
                        pixelWidth: current.pixelWidth,
                        pixelHeight: current.pixelHeight,
                        modelID: current.modelID,
                        mode: current.mode,
                        tokenBudget: current.tokenBudget,
                        tokens: current.tokens,
                        elapsed: current.elapsed,
                        similarity: current.similarity,
                        status: current.status,
                        rawSVG: current.rawSVG,
                        sanitizedSVG: current.sanitizedSVG,
                        thumbnailFilename: nil
                    )
                }
            } else {
                persistedSnapshots = currentSnapshots
            }

            Self.writeIndex(persistedSnapshots, to: directory)

            if thumbnailSaved {
                await MainActor.run { [weak self] in
                    self?.thumbnailRevision &+= 1
                }
            }
        }
    }

    func snapshots(forImageData data: Data?) -> [ConversionSnapshot] {
        guard let data else { return [] }
        let digest = Self.sha256Hex(of: data)
        return snapshots.filter { $0.imageDigestHex == digest }
    }

    func thumbnailImage(for snapshot: ConversionSnapshot) -> NSImage? {
        guard let filename = snapshot.thumbnailFilename else { return nil }
        let key = filename as NSString
        if let cached = thumbnailCache.object(forKey: key) {
            return cached
        }
        let fileURL = directory.appending(path: filename)
        guard let image = NSImage(contentsOf: fileURL) else { return nil }
        thumbnailCache.setObject(image, forKey: key)
        return image
    }

    func delete(_ id: UUID) {
        guard let index = snapshots.firstIndex(where: { $0.id == id }) else { return }
        let removed = snapshots.remove(at: index)
        if let filename = removed.thumbnailFilename {
            thumbnailCache.removeObject(forKey: filename as NSString)
        }
        let remaining = snapshots
        let removedFiles = removed.thumbnailFilename.map { [$0] } ?? []
        enqueuePersistence { [directory] in
            Self.removeThumbnails(removedFiles, in: directory)
            Self.writeIndex(remaining, to: directory)
        }
    }

    func clearAll() {
        let removedFiles = snapshots.compactMap(\.thumbnailFilename)
        snapshots.removeAll()
        thumbnailCache.removeAllObjects()
        enqueuePersistence { [directory] in
            Self.removeThumbnails(removedFiles, in: directory)
            Self.writeIndex([], to: directory)
        }
    }

    func waitForPersistence() async {
        await persistenceTask?.value
    }

    static func sha256Hex(of data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    // MARK: - Helpers

    private static func clampMaxEntries(_ value: Int) -> Int {
        min(maxEntriesRange.upperBound, max(maxEntriesRange.lowerBound, value))
    }

    private static func statusString(_ status: InferenceResult.Status) -> String {
        switch status {
        case .complete: "complete"
        case .incomplete: "incomplete"
        case .repetition: "repetition"
        case .stopped: "stopped"
        case .tokenLimitReached: "tokenLimitReached"
        }
    }

    private func trimExcessSnapshots() -> [String] {
        guard snapshots.count > maxEntries else { return [] }
        let overflow = Array(snapshots.dropFirst(maxEntries))
        snapshots.removeLast(snapshots.count - maxEntries)
        let files = overflow.compactMap(\.thumbnailFilename)
        for file in files {
            thumbnailCache.removeObject(forKey: file as NSString)
        }
        return files
    }

    private func trimToMaxEntriesIfNeeded() {
        let removedFiles = trimExcessSnapshots()
        guard !removedFiles.isEmpty else { return }
        let remaining = snapshots
        enqueuePersistence { [directory] in
            Self.removeThumbnails(removedFiles, in: directory)
            Self.writeIndex(remaining, to: directory)
        }
    }

    private func enqueuePersistence(_ work: @escaping @Sendable () async -> Void) {
        let previous = persistenceTask
        persistenceTask = Task.detached(priority: .utility) {
            await previous?.value
            await work()
        }
    }

    private nonisolated static func removeThumbnails(_ filenames: [String], in directory: URL) {
        guard !filenames.isEmpty else { return }
        let fm = FileManager.default
        for filename in filenames {
            try? fm.removeItem(at: directory.appending(path: filename))
        }
    }

    private nonisolated static func writeIndex(_ snapshots: [ConversionSnapshot], to directory: URL) {
        let fm = FileManager.default
        do {
            try fm.createDirectory(at: directory, withIntermediateDirectories: true)
            let data = try JSONEncoder().encode(snapshots)
            try data.write(to: directory.appending(path: indexFilename), options: .atomic)
        } catch {
            // Disk persistence failure should not disrupt in-memory history UI.
        }
    }
}

struct HistoryPopoverView: View {
    private enum FilterScope: String, CaseIterable {
        case thisImage
        case allHistory
    }

    @Bindable var store: HistoryStore
    let currentImageData: Data?
    let comparingSnapshotID: UUID?
    let onRestore: (ConversionSnapshot) -> Void
    let onCompare: (ConversionSnapshot?) -> Void
    let onClose: () -> Void

    @State private var scope: FilterScope
    @State private var confirmingClear = false

    init(
        store: HistoryStore,
        currentImageData: Data?,
        comparingSnapshotID: UUID?,
        onRestore: @escaping (ConversionSnapshot) -> Void,
        onCompare: @escaping (ConversionSnapshot?) -> Void,
        onClose: @escaping () -> Void
    ) {
        self.store = store
        self.currentImageData = currentImageData
        self.comparingSnapshotID = comparingSnapshotID
        self.onRestore = onRestore
        self.onCompare = onCompare
        self.onClose = onClose
        self._scope = State(initialValue: currentImageData != nil ? .thisImage : .allHistory)
    }

    private var displayedSnapshots: [ConversionSnapshot] {
        switch scope {
        case .thisImage:
            store.snapshots(forImageData: currentImageData)
        case .allHistory:
            store.snapshots
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider().opacity(0.45)

            content
                .frame(maxWidth: .infinity, maxHeight: .infinity)

            Divider().opacity(0.45)
            footer
        }
        .frame(width: 340, height: 440)
        .onChange(of: currentImageData == nil) { _, hasNoImage in
            if hasNoImage && scope == .thisImage {
                scope = .allHistory
            }
        }
    }

    private var header: some View {
        VStack(spacing: 8) {
            HStack {
                Text("History")
                    .font(.headline)
                Spacer()
                Button("Close", systemImage: "xmark", action: onClose)
                    .labelStyle(.iconOnly)
                    .buttonStyle(.borderless)
                    .controlSize(.small)
                    .help("Close History")
            }

            Picker("Filter", selection: $scope) {
                Text("This Image")
                    .tag(FilterScope.thisImage)
                    .disabled(currentImageData == nil)
                Text("All History")
                    .tag(FilterScope.allHistory)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
    }

    @ViewBuilder
    private var content: some View {
        let snapshots = displayedSnapshots
        if store.snapshots.isEmpty {
            VStack(spacing: 8) {
                Image(systemName: "clock.arrow.trianglehead.counterclockwise.rotate.90")
                    .font(.system(size: 26))
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
                Text("No History Yet")
                    .font(.callout.weight(.medium))
                Text("Completed conversions will be saved here for quick restore and comparison.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }
            .padding(24)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if snapshots.isEmpty {
            VStack(spacing: 10) {
                Image(systemName: "photo")
                    .font(.system(size: 24))
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
                Text("No History for This Image")
                    .font(.callout.weight(.medium))
                Button("Show All History") {
                    scope = .allHistory
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
            .padding(24)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ScrollView {
                LazyVStack(spacing: 6) {
                    ForEach(snapshots) { snapshot in
                        HistorySnapshotRow(
                            snapshot: snapshot,
                            thumbnail: thumbnail(for: snapshot),
                            showImageName: scope == .allHistory,
                            isComparing: comparingSnapshotID == snapshot.id,
                            onRestore: { onRestore(snapshot) },
                            onToggleCompare: {
                                onCompare(comparingSnapshotID == snapshot.id ? nil : snapshot)
                            },
                            onDelete: {
                                if comparingSnapshotID == snapshot.id {
                                    onCompare(nil)
                                }
                                store.delete(snapshot.id)
                            }
                        )
                    }
                }
                .padding(10)
            }
        }
    }

    private var footer: some View {
        HStack(spacing: 8) {
            Text("\(displayedSnapshots.count, format: .number) entries")
                .font(.caption)
                .foregroundStyle(.secondary)
                .monospacedDigit()

            Spacer()

            if confirmingClear {
                Button("Cancel") {
                    confirmingClear = false
                }
                .buttonStyle(.borderless)
                .controlSize(.small)

                Button("Confirm Clear", role: .destructive) {
                    confirmingClear = false
                    if comparingSnapshotID != nil {
                        onCompare(nil)
                    }
                    store.clearAll()
                }
                .buttonStyle(.borderedProminent)
                .tint(Color(nsColor: .systemRed))
                .controlSize(.small)
            } else {
                Button("Clear All") {
                    confirmingClear = true
                }
                .buttonStyle(.borderless)
                .controlSize(.small)
                .disabled(store.snapshots.isEmpty)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
    }

    private func thumbnail(for snapshot: ConversionSnapshot) -> NSImage? {
        _ = store.thumbnailRevision
        return store.thumbnailImage(for: snapshot)
    }
}

private struct HistorySnapshotRow: View {
    let snapshot: ConversionSnapshot
    let thumbnail: NSImage?
    let showImageName: Bool
    let isComparing: Bool
    let onRestore: () -> Void
    let onToggleCompare: () -> Void
    let onDelete: () -> Void

    @State private var isHovering = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top, spacing: 10) {
                thumbnailView

                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 4) {
                        if showImageName {
                            Text(verbatim: snapshot.imageName)
                                .font(.callout.weight(.medium))
                                .lineLimit(1)
                                .truncationMode(.middle)
                        } else {
                            Text(snapshot.createdAt, format: .relative(presentation: .named))
                                .font(.callout.weight(.medium))
                                .lineLimit(1)
                        }
                        Spacer(minLength: 2)
                        if showImageName {
                            Text(snapshot.createdAt, format: .dateTime.hour().minute())
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .help(snapshot.createdAt.formatted(date: .abbreviated, time: .shortened))

                    HStack(spacing: 4) {
                        badge(snapshot.modelID.uppercased())
                        badge(snapshot.mode.capitalized)
                        if snapshot.status != "complete" {
                            badge(statusDisplay(snapshot.status), tint: .orange)
                        }
                    }

                    HStack(spacing: 6) {
                        Text("\(snapshot.tokens, format: .number) tok")
                        Text("\(snapshot.elapsed, format: .number.precision(.fractionLength(1)))s")
                        if let similarity = snapshot.similarity {
                            Text(similarity, format: .percent.precision(.fractionLength(0)))
                                .foregroundStyle(.primary)
                        }
                    }
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
                }
            }

            HStack(spacing: 6) {
                Button("Restore", action: onRestore)
                    .buttonStyle(.bordered)
                    .controlSize(.small)

                Button(isComparing ? "Comparing" : "Compare", action: onToggleCompare)
                    .buttonStyle(.bordered)
                    .tint(isComparing ? .accentColor : nil)
                    .controlSize(.small)
                    .disabled(snapshot.sanitizedSVG == nil)
                    .accessibilityAddTraits(isComparing ? .isSelected : [])

                Spacer()

                Button("Delete", systemImage: "trash", role: .destructive, action: onDelete)
                    .labelStyle(.iconOnly)
                    .buttonStyle(.borderless)
                    .controlSize(.small)
                    .foregroundStyle(.secondary)
                    .help("Delete Snapshot")
            }
        }
        .padding(9)
        .background {
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(isComparing ? Color.accentColor.opacity(0.12) : Color.primary.opacity(isHovering ? 0.06 : 0.035))
        }
        .overlay {
            if isComparing {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(Color.accentColor.opacity(0.45), lineWidth: 1)
            }
        }
        .onHover { isHovering = $0 }
        .contextMenu {
            Button("Restore", systemImage: "arrow.uturn.backward", action: onRestore)
            if snapshot.sanitizedSVG != nil {
                Button(isComparing ? "Stop Comparing" : "Compare with Current",
                       systemImage: "rectangle.lefthalf.inset.filled",
                       action: onToggleCompare)
            }
            Divider()
            Button("Delete", systemImage: "trash", role: .destructive, action: onDelete)
        }
    }

    private var thumbnailView: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .fill(Color(nsColor: .windowBackgroundColor))

            if let thumbnail {
                Image(nsImage: thumbnail)
                    .resizable()
                    .interpolation(.high)
                    .scaledToFit()
                    .padding(3)
            } else {
                Image(systemName: snapshot.sanitizedSVG == nil ? "exclamationmark.triangle" : "doc.richtext")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
        }
        .frame(width: 44, height: 44)
        .overlay {
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.12), lineWidth: 0.5)
        }
    }

    private func badge(_ text: String, tint: Color? = nil) -> some View {
        Text(verbatim: text)
            .font(.caption2.weight(.medium))
            .foregroundStyle(tint ?? .secondary)
            .padding(.horizontal, 5)
            .padding(.vertical, 1.5)
            .background((tint ?? Color.primary).opacity(tint == nil ? 0.08 : 0.14), in: Capsule())
    }

    private func statusDisplay(_ raw: String) -> String {
        switch raw {
        case "incomplete": "Incomplete"
        case "repetition": "Repetition"
        case "stopped": "Stopped"
        case "tokenLimitReached": "Token Limit"
        default: raw
        }
    }
}
