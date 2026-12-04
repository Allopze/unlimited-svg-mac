import UnlimitedSVGCore
import SwiftUI

struct ModelSheet: View {
    @Bindable var workspace: Workspace
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 5) {
                Text("Models").font(.title2.bold())
                Text("Choose a model for local image conversion. Downloads begin when you confirm.")
                    .foregroundStyle(.secondary)
            }
            ForEach(workspace.entries) { entry in
                row(entry)
                Divider()
            }
            if let error = workspace.modelIssue {
                Label(workspace.display(error), systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Picker("Download Source", selection: $workspace.downloadSource) {
                    Text("Auto").tag(DownloadSource.auto)
                    Text(verbatim: DownloadSource.huggingFace.label).tag(DownloadSource.huggingFace)
                    Text(verbatim: DownloadSource.modelScope.label).tag(DownloadSource.modelScope)
                }
                .disabled(workspace.downloadState == .downloading)
                .fixedSize()
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.defaultAction)
            }
        }
        .padding(24)
        .frame(width: 560)
    }

    private func row(_ entry: ModelEntry) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text(verbatim: entry.precision).font(.headline)
                        if entry.recommended {
                            Text("Recommended").font(.caption).foregroundStyle(.secondary)
                        }
                        if workspace.readyModels[entry.id] != nil {
                            Label("Available", systemImage: "checkmark.circle")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    Text("\(entry.bytes, format: .byteCount(style: .file)) · \(entry.recommendedMemoryGiB, format: .number) GB memory recommended")
                        .font(.callout).foregroundStyle(.secondary)
                }
                Spacer()
                if workspace.readyModels[entry.id] != nil {
                    Button("Use Model") { workspace.choose(entry); dismiss() }.disabled(workspace.working)
                } else if workspace.downloadID == entry.id {
                    controls(entry)
                } else {
                    Button("Import…") { workspace.importModel(entry) }.disabled(workspace.working)
                    Button("Download") { workspace.download(entry) }.disabled(workspace.working)
                }
            }
            if workspace.downloadID == entry.id {
                if let progress = workspace.downloadProgress {
                    ProgressView(value: Double(progress.received), total: Double(progress.total))
                    HStack(spacing: 10) {
                        Text(verbatim: progress.source.label)
                        Text("\(progress.received, format: .byteCount(style: .file)) of \(progress.total, format: .byteCount(style: .file))")
                        if progress.bytesPerSecond > 0, workspace.downloadState == .downloading {
                            Text("\(Int64(progress.bytesPerSecond), format: .byteCount(style: .file))/s")
                            if let remaining = progress.remaining {
                                Text("\(Duration.seconds(remaining), format: .units(allowed: [.hours, .minutes, .seconds], width: .abbreviated, maximumUnitCount: 2)) remaining")
                            }
                        }
                    }
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                } else {
                    ProgressView().controlSize(.small)
                }
            }
        }
    }

    @ViewBuilder private func controls(_ entry: ModelEntry) -> some View {
        switch workspace.downloadState {
        case .downloading:
            Button("Pause", action: workspace.pause)
            Button("Cancel Download", action: workspace.cancelDownload)
        case .paused:
            Button("Resume") { workspace.download(entry) }
            Button("Cancel Download", action: workspace.cancelDownload)
        case .failed:
            Button("Retry") { workspace.download(entry) }
            Button("Cancel Download", action: workspace.cancelDownload)
        case .pausing:
            Text("Pausing…").foregroundStyle(.secondary)
        case .cancelling:
            Text("Cancelling…").foregroundStyle(.secondary)
        case .idle:
            EmptyView()
        }
    }
}

struct SettingsView: View {
    @Bindable var workspace: Workspace
    @State private var confirmingClear = false
    @State private var deleting: ModelEntry?
    @Environment(\.openURL) private var openURL

    var body: some View {
        Form {
            Section("General") {
                Picker("Language", selection: $workspace.language) {
                    Text("System").tag(Workspace.Language.system)
                    Text(verbatim: "English").tag(Workspace.Language.en)
                    Text(verbatim: "Español").tag(Workspace.Language.es)
                    Text(verbatim: "简体中文").tag(Workspace.Language.zhHans)
                }
                Picker("Download Source", selection: $workspace.downloadSource) {
                    Text("Auto").tag(DownloadSource.auto)
                    Text(verbatim: DownloadSource.huggingFace.label).tag(DownloadSource.huggingFace)
                    Text(verbatim: DownloadSource.modelScope.label).tag(DownloadSource.modelScope)
                }
                Toggle("Auto-generate when opening or pasting an image", isOn: $workspace.autoGenerateOnLoad)
            }

            Section("Inference & Context") {
                Toggle("Allow Extended Context > 32K (Experimental)", isOn: $workspace.generationOptions.allowExtendedContext)
                if workspace.generationOptions.allowExtendedContext {
                    Picker("Extended Context Limit", selection: $workspace.generationOptions.extendedContextLimit) {
                        Text("48K tokens").tag(49_152)
                        Text("64K tokens").tag(65_536)
                    }
                    Text("Uses NTK-aware RoPE scaling beyond the 32,768-token training context; output quality may degrade and KV cache memory increases.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Stepper(value: $workspace.generationOptions.refine.maxRegions, in: 1...4) {
                    LabeledContent("Refine Max Regions") {
                        Text(workspace.generationOptions.refine.maxRegions, format: .number)
                    }
                }
                Picker("Refine Crop Token Limit", selection: $workspace.generationOptions.refine.cropTokenLimit) {
                    Text("1,024").tag(1_024)
                    Text("1,536 (Default)").tag(1_536)
                    Text("2,048").tag(2_048)
                    Text("3,072").tag(3_072)
                }
            }

            Section("Model Storage") {
                LabeledContent("Location") {
                    Text(verbatim: workspace.modelsRoot.path(percentEncoded: false))
                        .lineLimit(1).truncationMode(.middle).textSelection(.enabled)
                }
                HStack {
                    Button("Choose Folder…", action: workspace.chooseLocation)
                    if workspace.modelsRoot != workspace.store.defaultModels {
                        Button("Use Default", action: workspace.useDefaultLocation)
                    }
                }
                ForEach(workspace.entries) { entry in
                    if let url = workspace.readyModels[entry.id] {
                        let managed = url == workspace.modelsRoot.appending(path: entry.directory)
                        LabeledContent {
                            Text(entry.bytes, format: .byteCount(style: .file)).foregroundStyle(.secondary)
                            if managed {
                                Button("Delete Model…", role: .destructive) { deleting = entry }
                            } else {
                                Button("Remove Reference…", role: .destructive) { deleting = entry }
                            }
                        } label: { Text(verbatim: entry.precision) }
                    }
                }
            }

            Section("System & Memory") {
                if let diag = workspace.diagnostics {
                    LabeledContent("Unified Memory") {
                        Text(Int64(diag.totalPhysicalBytes), format: .byteCount(style: .memory))
                    }
                    LabeledContent("Metal Recommended Budget") {
                        Text(Int64(diag.metalRecommendedWorkingSetBytes), format: .byteCount(style: .memory))
                    }
                    LabeledContent("MLX Active / Cache") {
                        Text("\(diag.mlxActiveBytes, format: .byteCount(style: .memory)) / \(diag.mlxCacheBytes, format: .byteCount(style: .memory))")
                    }
                    LabeledContent("Loaded Model") {
                        Text(diag.loadedModelID.map { "MLX \($0.uppercased())" } ?? String(localized: "None"))
                            .foregroundStyle(.secondary)
                    }
                    if diag.hasActiveSession {
                        LabeledContent("Active Continuation Session") {
                            Text("\(diag.activeSessionTokens, format: .number) tokens · \(diag.activeSessionKVBytes, format: .byteCount(style: .memory))")
                        }
                    }
                }
                HStack {
                    Button("Unload Model & Free RAM") {
                        workspace.unloadModelNow()
                    }
                    .disabled(workspace.working || workspace.diagnostics?.loadedModelID == nil)

                    Button("Refresh") {
                        Task { await workspace.refreshDiagnostics() }
                    }
                }
            }

            Section("History & Application Data") {
                Stepper(value: Binding(
                    get: { workspace.history.maxEntries },
                    set: { workspace.history.maxEntries = $0 }
                ), in: 10...250, step: 10) {
                    LabeledContent("History Capacity") {
                        Text("\(workspace.history.maxEntries, format: .number) snapshots")
                    }
                }
                Button("Clear Conversion History", role: .destructive) {
                    workspace.history.clearAll()
                }
                Button("Open Data Folder", action: workspace.openData)
                Button("Clear Download Cache", action: workspace.clearDownloads)
                Button("Clear All App Data…", role: .destructive) { confirmingClear = true }
            }

            Section("Updates") {
                LabeledContent("Version") {
                    Text(verbatim: Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0.4.0")
                }
                HStack {
                    Button("Check for Updates…") {
                        workspace.checkForUpdates()
                    }
                    .disabled(workspace.checkingUpdates)
                    if workspace.checkingUpdates {
                        ProgressView().controlSize(.small)
                    }
                }
                if let release = workspace.latestRelease {
                    if release.isNewer {
                        HStack {
                            Text("Update available: \(release.tagName)")
                            Spacer()
                            Button("Open Release") { openURL(release.htmlURL) }
                        }
                    } else {
                        Text("You are up to date (\(release.tagName)).")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                } else if let updateError = workspace.updateError {
                    Text(updateError)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            if let error = workspace.modelIssue {
                Label(workspace.display(error), systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .frame(width: 580, height: 600)
        .disabled(workspace.working)
        .task { await workspace.refreshDiagnostics() }
        .confirmationDialog("Clear All App Data?", isPresented: $confirmingClear) {
            Button("Clear All App Data", role: .destructive, action: workspace.clearData)
        } message: {
            Text("This removes managed models, partial downloads, and preferences. Imported folders are kept.")
        }
        .confirmationDialog("Remove This Model?", isPresented: Binding(
            get: { deleting != nil }, set: { if !$0 { deleting = nil } }
        ), presenting: deleting) { entry in
            Button("Remove Model", role: .destructive) { workspace.delete(entry); deleting = nil }
        } message: { _ in
            Text("The managed download or import reference will be removed.")
        }
    }
}
