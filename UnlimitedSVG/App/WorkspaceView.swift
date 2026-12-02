import SwiftUI

struct WorkspaceView: View {
    @Bindable var workspace: Workspace
    @State private var dropping = false

    var body: some View {
        VStack(spacing: 0) {
            if let error = workspace.issue {
                HStack {
                    Label(workspace.display(error), systemImage: "exclamationmark.triangle")
                    Spacer()
                    Button("Dismiss", systemImage: "xmark", action: workspace.clearIssue).labelStyle(.iconOnly)
                }
                .padding(10)
                .background(.regularMaterial)
                Divider()
            }
            HSplitView {
                imagePane.frame(minWidth: 315, maxWidth: .infinity, maxHeight: .infinity)
                resultPane.frame(minWidth: 315, maxWidth: .infinity, maxHeight: .infinity)
            }
            Divider()
            statusBar
        }
        .toolbar {
            ToolbarItemGroup(placement: .navigation) {
                Button("Open Image…", systemImage: "photo.badge.plus", action: workspace.openImage)
                    .disabled(workspace.busy || workspace.readingImage)
                Button {
                    workspace.showingModels = true
                } label: {
                    Label {
                        if let entry = workspace.entry { Text(verbatim: entry.precision) }
                        else { Text("Models") }
                    } icon: {
                        Image(systemName: "square.stack.3d.up")
                    }
                }
                .help("Models")
                .disabled(!workspace.supported || workspace.busy || workspace.entries.isEmpty)
            }
            ToolbarItemGroup(placement: .primaryAction) {
                if workspace.busy {
                    Button("Stop Generation", systemImage: "stop.fill", action: workspace.stop)
                        .disabled(workspace.activity == .stopping)
                } else {
                    Button(action: workspace.generate) {
                        if workspace.exportable == nil {
                            Label("Generate SVG", systemImage: "play.fill")
                        } else {
                            Label("Generate Again", systemImage: "arrow.clockwise")
                        }
                    }
                    .disabled(!workspace.canGenerate)
                }
                Button("Export SVG…", systemImage: "square.and.arrow.up", action: workspace.export)
                    .disabled(workspace.exportable == nil || workspace.busy)
            }
        }
        .sheet(isPresented: $workspace.showingModels) {
            ModelSheet(workspace: workspace)
                .environment(\.locale, workspace.locale)
        }
        .dropDestination(for: URL.self) { files, _ in
            guard let url = files.first, !workspace.busy, !workspace.readingImage else { return false }
            workspace.loadImage(url)
            return true
        } isTargeted: { dropping = $0 && !workspace.busy }
    }

    private var imagePane: some View {
        VStack(spacing: 0) {
            HStack {
                Text("Original Image").font(.headline)
                Spacer()
                if let image = workspace.image {
                    Text(verbatim: image.name).lineLimit(1).truncationMode(.middle)
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 14)
            .frame(height: 44)
            Divider()
            ZStack {
                if let image = workspace.image {
                    canvas { size, scaled in
                        Image(decorative: image.preview, scale: 1)
                            .resizable()
                            .scaledToFit()
                            .frame(width: scaled.width, height: scaled.height)
                            .padding(12)
                    }
                } else if workspace.readingImage {
                    ProgressView("Opening Image…").frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    ContentUnavailableView {
                        Label("Choose an Image", systemImage: "photo")
                    } description: {
                        Text("Drag an image here or paste one from the clipboard.")
                    } actions: {
                        Button("Open Image…", action: workspace.openImage)
                    }
                }
            }
            .background(Color(nsColor: .textBackgroundColor))
            .overlay {
                if dropping {
                    RoundedRectangle(cornerRadius: 8)
                        .strokeBorder(Color.accentColor, lineWidth: 2)
                        .padding(8)
                        .allowsHitTesting(false)
                }
            }
        }
    }

    private var resultPane: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Text("SVG Result").font(.headline)
                Spacer(minLength: 4)
                Picker("Result View", selection: $workspace.showSource) {
                    Text("Preview").tag(false)
                    Text("Source").tag(true)
                }
                .labelsHidden()
                .pickerStyle(.segmented)
                .fixedSize()
                Button("Copy SVG Source", systemImage: "document.on.document", action: workspace.copy)
                    .labelStyle(.iconOnly)
                    .disabled(workspace.raw.isEmpty || workspace.busy)
            }
            .padding(.horizontal, 14)
            .frame(height: 44)
            Divider()
            ZStack {
                if let svg = workspace.preview {
                    canvas { _, scaled in
                        SVGPreview(svg: svg, checkerboard: workspace.checkerboard)
                            .frame(width: scaled.width, height: scaled.height)
                    }
                    .opacity(workspace.showSource ? 0 : 1)
                    .accessibilityHidden(workspace.showSource)
                    .allowsHitTesting(!workspace.showSource)
                } else if !workspace.showSource {
                    if workspace.busy {
                        ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
                    } else {
                        ContentUnavailableView("No SVG Preview", systemImage: "point.topleft.down.to.point.bottomright.curvepath")
                    }
                }
                if workspace.showSource {
                    if !workspace.raw.isEmpty {
                        ScrollView([.horizontal, .vertical]) {
                            Text(verbatim: workspace.busy ? workspace.raw : (workspace.exportable ?? workspace.raw))
                                .font(.system(.body, design: .monospaced))
                                .textSelection(.enabled)
                                .padding(14)
                        }
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                        .background(Color(nsColor: .textBackgroundColor))
                    } else {
                        ContentUnavailableView("No SVG Source", systemImage: "curlybraces")
                    }
                }
            }
            .background(Color(nsColor: .textBackgroundColor))
        }
    }

    private func canvas<Content: View>(@ViewBuilder content: @escaping (CGSize, CGSize) -> Content) -> some View {
        GeometryReader { proxy in
            let size = proxy.size
            let scaled = CGSize(width: max(1, size.width * workspace.zoom), height: max(1, size.height * workspace.zoom))
            ScrollView([.horizontal, .vertical]) {
                content(size, scaled)
                    .frame(minWidth: size.width, minHeight: size.height)
            }
            .defaultScrollAnchor(.center, for: .initialOffset)
        }
    }

    private var statusBar: some View {
        HStack(spacing: 12) {
            Text(status).lineLimit(2)
            Spacer(minLength: 8)
            if let metrics = workspace.metrics {
                Text("\(metrics.tokens, format: .number) tokens")
                Text("\(metrics.elapsed, format: .number.precision(.fractionLength(1))) s")
                Text("\(metrics.tps, format: .number.precision(.fractionLength(1))) TPS")
            }
            Divider().frame(height: 16)
            Button("Fit to Window", systemImage: "arrow.up.left.and.arrow.down.right") { workspace.zoom = 1 }
                .labelStyle(.iconOnly)
            Slider(value: $workspace.zoom, in: 0.25...4) { Text("Zoom") }.labelsHidden().frame(width: 80)
            Text(workspace.zoom, format: .percent.precision(.fractionLength(0)))
                .frame(minWidth: 42, alignment: .trailing)
            Toggle("Transparency Grid", systemImage: "checkerboard.rectangle", isOn: $workspace.checkerboard)
                .toggleStyle(.button)
                .labelStyle(.iconOnly)
                .help("Transparency Grid")
        }
        .buttonStyle(.borderless)
        .font(.callout)
        .monospacedDigit()
        .padding(.horizontal, 14)
        .frame(minHeight: 43)
        .background(.bar)
    }

    private var status: LocalizedStringKey {
        switch workspace.activity {
        case .checking: "Checking model files…"
        case .ready: workspace.entry.flatMap { workspace.readyModels[$0.id] } == nil ? "Choose a model to get started" : "Ready"
        case .loading: "Loading model…"
        case .encoding: "Encoding image…"
        case .generating: "Generating SVG…"
        case .stopping: "Stopping…"
        case .complete: "SVG generated"
        case .incomplete: "The SVG is incomplete. The available result was kept."
        case .repeated: "Repetition detected. The result before the loop was kept."
        case .stopped: "Generation stopped. The available result was kept."
        case .failed: "Unavailable"
        }
    }
}
