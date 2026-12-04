import UnlimitedSVGCore
import AppKit

extension Workspace {
    func start() {
        guard supported, !entries.isEmpty, activity == .checking, refreshTask == nil else { return }
        refresh(lookForLegacy: true)
    }

    private func refresh(lookForLegacy: Bool = false) {
        refreshTask = Task {
            await scan(lookForLegacy: lookForLegacy)
            refreshTask = nil
        }
    }

    private func scan(lookForLegacy: Bool = false) async {
        var found: [String: URL] = [:]
        for entry in entries {
            let referenced = imported[entry.id].map { URL(filePath: $0, directoryHint: .isDirectory) }
            if let url = await store.available(entry, in: modelsRoot, imported: referenced) {
                found[entry.id] = url
            } else if lookForLegacy, referenced == nil {
                let parent = Bundle.main.bundleURL.deletingLastPathComponent()
                let candidates = [parent, parent.deletingLastPathComponent()]
                for candidate in candidates {
                    let folder = candidate.appending(path: "models").appending(path: entry.directory)
                    if let url = await store.available(entry, in: modelsRoot, imported: folder) {
                        found[entry.id] = url
                        imported[entry.id] = url.path
                        defaults.set(imported, forKey: "imported")
                        break
                    }
                }
            }
        }
        readyModels = found
        if selected == nil {
            selected = entries.first(where: { $0.recommended && found[$0.id] != nil })?.id
                ?? entries.first(where: { found[$0.id] != nil })?.id ?? entry?.id
        }
        if activity == .checking { activity = .ready }
        if found.isEmpty, lookForLegacy { showingModels = true }
        await refreshDiagnostics()
    }

    func choose(_ entry: ModelEntry) {
        guard !working, selected != entry.id else { return }
        selected = entry.id
        defaults.set(entry.id, forKey: "selected")
        refreshTask = Task {
            await engine.unload()
            self.hasActiveSession = false
            await self.refreshDiagnostics()
            refreshTask = nil
        }
    }

    func download(_ entry: ModelEntry) {
        guard supported, !working else { return }
        modelIssue = nil
        downloadID = entry.id
        downloadState = .downloading
        discard = false
        let source = downloadSource
        let root = modelsRoot
        downloadTask = Task { [self] in
            do {
                let folder = try await store.install(entry, root: root, source: source) { [weak self] progress in
                    Task { @MainActor in
                        guard self?.downloadID == entry.id, self?.downloadState == .downloading else { return }
                        self?.downloadProgress = progress
                    }
                }
                readyModels[entry.id] = folder
                if selected != entry.id { await engine.unload() }
                selected = entry.id
                defaults.set(entry.id, forKey: "selected")
                downloadState = .idle
                showingModels = false
            } catch {
                if Task.isCancelled {
                    if discard {
                        do { try await store.discardDownload(entry) }
                        catch { modelIssue = error }
                        downloadState = .idle
                    } else {
                        downloadState = .paused
                    }
                } else {
                    modelIssue = error
                    downloadState = .failed
                }
            }
            if downloadState == .idle { downloadID = nil; downloadProgress = nil }
            downloadTask = nil
        }
    }

    func pause() {
        guard downloadState == .downloading else { return }
        downloadState = .pausing
        downloadTask?.cancel()
    }

    func cancelDownload() {
        if downloadTask != nil {
            guard downloadState == .downloading || downloadState == .pausing else { return }
            discard = true
            downloadState = .cancelling
            downloadTask?.cancel()
        } else if let entry = entries.first(where: { $0.id == downloadID }) {
            manage {
                try await self.store.discardDownload(entry)
                self.downloadState = .idle
                self.downloadID = nil
                self.downloadProgress = nil
            }
        }
    }

    func importModel(_ entry: ModelEntry) {
        guard !working, let url = folderPanel() else { return }
        manage {
            try await self.store.validate(entry, at: url)
            await self.engine.unload()
            self.imported[entry.id] = url.path
            self.defaults.set(self.imported, forKey: "imported")
            self.readyModels[entry.id] = url
            self.selected = entry.id
            self.defaults.set(entry.id, forKey: "selected")
            self.showingModels = false
        }
    }

    func chooseLocation() {
        guard !working, let url = folderPanel() else { return }
        let directory = url.appending(path: "UnlimitedSVG Models", directoryHint: .isDirectory)
        manage {
            await self.engine.unload()
            self.modelsRoot = directory
            self.defaults.set(directory.path, forKey: "modelsRoot")
            await self.scan()
        }
    }

    func useDefaultLocation() {
        manage {
            await self.engine.unload()
            self.modelsRoot = self.store.defaultModels
            self.defaults.removeObject(forKey: "modelsRoot")
            await self.scan()
        }
    }

    func delete(_ entry: ModelEntry) {
        manage {
            await self.engine.unload()
            try await self.store.removeDownloaded(entry, from: self.modelsRoot)
            self.imported.removeValue(forKey: entry.id)
            self.defaults.set(self.imported, forKey: "imported")
            await self.scan()
        }
    }

    func openData() {
        let directory = store.data
        manage {
            try await Task.detached { try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true) }.value
            NSWorkspace.shared.open(directory)
        }
    }

    func clearDownloads() {
        manage {
            try await self.store.clearDownloads()
            self.downloadState = .idle
            self.downloadProgress = nil
            self.downloadID = nil
        }
    }

    func clearData() {
        manage {
            await self.engine.unload()
            if self.modelsRoot != self.store.defaultModels {
                for entry in self.entries {
                    try await self.store.removeDownloaded(entry, from: self.modelsRoot)
                }
            }
            try await self.store.clearData()
            for key in [
                "modelsRoot", "imported", "selected", "source", "language",
                "generationMode", "autoGenerateOnLoad", "maxOutputTokens",
                "allowExtendedContext", "extendedContextLimit", "samplingKind",
                "samplingTemperature", "samplingSeed", "refineMaxRegions",
                "refineCropTokens", "refineTimeout", "canvasBackground", "postProcessOptions"
            ] { self.defaults.removeObject(forKey: key) }
            self.modelsRoot = self.store.defaultModels
            self.imported = [:]
            self.selected = nil
            self.readyModels = [:]
            self.downloadProgress = nil
            self.downloadID = nil
            self.downloadState = .idle
            self.downloadSource = .auto
            self.language = .system
            self.mode = .adaptive
            self.autoGenerateOnLoad = false
            self.canvasBackground = .checkerboard
            self.generationOptions = GenerationOptions()
            self.postProcessOptions = SVGPostProcessOptions()
            self.preprocessOptions = ImagePreprocessOptions()
            self.resolvedAlphaBackground = .white
            self.hasActiveSession = false
            self.history.clearAll()
            self.resetResult()
            self.originalImage = nil
            self.image = nil
            self.activity = .ready
            await self.refreshDiagnostics()
        }
    }

    private func manage(_ operation: @escaping @MainActor () async throws -> Void) {
        guard !working else { return }
        modelIssue = nil
        refreshTask = Task {
            do { try await operation() } catch { modelIssue = error }
            refreshTask = nil
        }
    }

    private func folderPanel() -> URL? {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        return panel.runModal() == .OK ? panel.url : nil
    }

}
