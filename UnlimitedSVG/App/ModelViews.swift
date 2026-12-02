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

    var body: some View {
        Form {
            Section("General") {
                Picker("Language", selection: $workspace.language) {
                    Text("System").tag(Workspace.Language.system)
                    Text(verbatim: "English").tag(Workspace.Language.en)
                    Text(verbatim: "简体中文").tag(Workspace.Language.zhHans)
                }
                Picker("Download Source", selection: $workspace.downloadSource) {
                    Text("Auto").tag(DownloadSource.auto)
                    Text(verbatim: DownloadSource.huggingFace.label).tag(DownloadSource.huggingFace)
                    Text(verbatim: DownloadSource.modelScope.label).tag(DownloadSource.modelScope)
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
            Section("Application Data") {
                Button("Open Data Folder", action: workspace.openData)
                Button("Clear Download Cache", action: workspace.clearDownloads)
                Button("Clear All App Data…", role: .destructive) { confirmingClear = true }
            }
            if let error = workspace.modelIssue {
                Label(workspace.display(error), systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .frame(width: 550, height: 500)
        .disabled(workspace.working)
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
