import SwiftUI
import UnlimitedSVGCore

struct WorkspaceView: View {
    @Bindable var workspace: Workspace
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var dropping = false

    var body: some View {
        VStack(spacing: 0) {
            HSplitView {
                imagePane
                    .frame(minWidth: 310, idealWidth: 500, maxWidth: .infinity, maxHeight: .infinity)
                ResultPane(workspace: workspace)
                    .frame(minWidth: 330, idealWidth: 500, maxWidth: .infinity, maxHeight: .infinity)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .overlay(alignment: .bottom) {
                if let issue = workspace.issue { issueBanner(issue) }
            }

            Divider()
            WorkspaceStatusBar(workspace: workspace)
        }
        .toolbar { toolbar }
        .sheet(isPresented: $workspace.showingModels) {
            ModelSheet(workspace: workspace)
                .environment(\.locale, workspace.locale)
        }
        .dropDestination(for: URL.self) { files, _ in
            guard importEnabled, let url = files.first(where: \.isFileURL) else { return false }
            workspace.loadImage(url)
            return true
        } isTargeted: { dropping = $0 }
    }

    private var importEnabled: Bool { !workspace.busy && !workspace.readingImage }

    @ToolbarContentBuilder
    private var toolbar: some ToolbarContent {
        ToolbarItem(placement: .navigation) {
            Button("Open Image…", systemImage: "photo.badge.plus", action: workspace.openImage)
                .disabled(!importEnabled)
        }
        ToolbarItem(placement: .navigation) {
            Menu {
                Picker("Model", selection: Binding(
                    get: { workspace.entry?.id },
                    set: { id in
                        if let entry = workspace.entries.first(where: { $0.id == id }) {
                            workspace.choose(entry)
                        }
                    }
                )) {
                    ForEach(workspace.entries) { entry in
                        Text(verbatim: "MLX \(entry.precision)")
                            .tag(Optional(entry.id))
                            .disabled(workspace.readyModels[entry.id] == nil)
                    }
                }
                .disabled(workspace.working)
                Divider()
                Button("Manage Models…", systemImage: "square.stack.3d.up") { workspace.showingModels = true }
            } label: {
                Label {
                    if let entry = workspace.entry { Text(verbatim: "MLX \(entry.precision)") }
                    else { Text("Models") }
                } icon: {
                    Image(systemName: "square.stack.3d.up")
                }
            }
            .help("Select or manage models")
            .disabled(!workspace.supported || workspace.busy || workspace.entries.isEmpty)
        }
        ToolbarItem(placement: .primaryAction) {
            Menu {
                Picker("Generation Mode", selection: $workspace.mode) {
                    Text("Fast").tag(GenerationMode.fast)
                    Text("Adaptive").tag(GenerationMode.adaptive)
                    Text("Refine (Experimental)").tag(GenerationMode.refine)
                }
            } label: {
                Label(modeTitle, systemImage: "slider.horizontal.3")
            }
            .help("Generation Mode")
            .disabled(workspace.busy)
        }
        ToolbarItem(placement: .primaryAction) {
            Button("Export SVG…", systemImage: "square.and.arrow.up", action: workspace.export)
                .labelStyle(.iconOnly)
                .help("Export SVG…")
                .disabled(workspace.exportable == nil || workspace.busy)
        }
        .visibilityPriority(.low)
        ToolbarItem(placement: .primaryAction) {
            conversionButton
        }
        .visibilityPriority(.high)
    }

    private var modeTitle: LocalizedStringKey {
        switch workspace.mode {
        case .fast: "Fast"
        case .adaptive: "Adaptive"
        case .refine: "Refine (Experimental)"
        }
    }

    private var conversionButton: some View {
        let title: LocalizedStringKey
        let symbol: String
        if workspace.busy {
            (title, symbol) = ("Stop Generation", "stop.fill")
        } else if workspace.hasAttemptedConversion {
            (title, symbol) = ("Generate Again", "arrow.clockwise")
        } else {
            (title, symbol) = ("Generate SVG", "play.fill")
        }
        return Button(title, systemImage: symbol) {
            if workspace.busy { workspace.stop() }
            else { workspace.generate() }
        }
        .buttonStyle(.borderedProminent)
        .tint(Color.accentColor)
        .disabled(workspace.busy ? workspace.activity == .stopping : !workspace.canGenerate)
    }

    private var imagePane: some View {
        WorkspacePane {
            Text("Original Image").font(.headline).foregroundStyle(.primary).fixedSize()
                .accessibilityAddTraits(.isHeader)
            if let image = workspace.image {
                Spacer(minLength: 4)
                Text(verbatim: image.fileName)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(image.fileName)
                Text("\(image.pixelWidth, format: .number.grouping(.never)) × \(image.pixelHeight, format: .number.grouping(.never)) px")
                    .monospacedDigit()
                    .fixedSize()
            }
        } content: {
            let highlighted = dropping && importEnabled
            Group {
                if let image = workspace.image {
                    let size = CGSize(width: image.preview.width, height: image.preview.height)
                    ArtworkCanvas(aspect: size.width / size.height, zoom: workspace.zoom,
                                  maximumSize: CGSize(width: image.pixelWidth, height: image.pixelHeight)) {
                        Image(decorative: image.preview, scale: 1)
                            .resizable()
                            .scaledToFit()
                            .accessibilityLabel(Text("Original Image"))
                    }
                } else if workspace.readingImage {
                    WorkspacePlaceholder(symbol: "photo", title: "Opening Image…") {
                        ProgressView().controlSize(.small)
                    }
                } else {
                    WorkspacePlaceholder(symbol: "photo", title: "Drop an image",
                                         detail: "PNG, JPEG, HEIC, WebP, TIFF and more") {
                        Button("Choose Image…", action: workspace.openImage)
                        Text("or press ⌘V to paste an image")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .padding(18)
                    .frame(maxWidth: 360)
                    .background(highlighted ? Color.accentColor.opacity(0.08) : .clear,
                                in: RoundedRectangle(cornerRadius: 6))
                    .overlay {
                        RoundedRectangle(cornerRadius: 6)
                            .strokeBorder(highlighted ? Color.accentColor : Color(nsColor: .separatorColor),
                                          style: StrokeStyle(lineWidth: highlighted ? 2 : 1, dash: [5, 4]))
                            .allowsHitTesting(false)
                    }
                    .padding(18)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .overlay {
                if highlighted && workspace.image != nil {
                    Rectangle()
                        .strokeBorder(Color.accentColor, lineWidth: 2)
                        .background(Color.accentColor.opacity(0.08))
                        .padding(6)
                        .allowsHitTesting(false)
                }
            }
            .animation(reduceMotion ? nil : .easeInOut(duration: 0.15), value: highlighted)
        }
    }

    private func issueBanner(_ issue: any Error) -> some View {
        VStack(spacing: 0) {
            Divider()
            HStack(spacing: 8) {
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(Color(nsColor: .systemOrange))
                    .accessibilityHidden(true)
                Text(workspace.display(issue))
                    .frame(maxWidth: .infinity, alignment: .leading)
                Button("Dismiss", systemImage: "xmark", action: workspace.clearIssue)
                    .labelStyle(.iconOnly)
                    .buttonStyle(.borderless)
                    .help("Dismiss")
            }
            .font(.callout)
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
            .background(.background)
        }
    }
}

private struct WorkspacePane<Header: View, Content: View>: View {
    @ViewBuilder var header: Header
    @ViewBuilder var content: Content

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) { header }
                .font(.callout)
                .foregroundStyle(.secondary)
                .padding(.horizontal, 12)
                .frame(maxWidth: .infinity, alignment: .leading)
                .frame(height: 42)
                .background(Color(nsColor: .windowBackgroundColor))
            Divider()
            GeometryReader { _ in
                content.frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .background(Color(nsColor: .underPageBackgroundColor))
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }
}

private struct ArtworkCanvas<Artwork: View>: View {
    let aspect: CGFloat
    let zoom: CGFloat
    var maximumSize: CGSize? = nil
    @ViewBuilder var artwork: Artwork

    var body: some View {
        GeometryReader { proxy in
            let inset: CGFloat = 20
            let availableWidth = max(1, proxy.size.width - inset * 2)
            let availableHeight = max(1, proxy.size.height - inset * 2)
            let width = min(availableWidth, availableHeight * aspect,
                            maximumSize?.width ?? .infinity, (maximumSize?.height ?? .infinity) * aspect)
            ScrollView([.horizontal, .vertical]) {
                artwork
                    .frame(width: width * zoom, height: width / aspect * zoom)
                    .padding(inset)
                    .frame(minWidth: proxy.size.width, minHeight: proxy.size.height)
            }
            .defaultScrollAnchor(.center, for: .initialOffset)
            .defaultScrollAnchor(.center, for: .sizeChanges)
        }
    }
}

private struct WorkspacePlaceholder<Actions: View>: View {
    let symbol: String
    let title: LocalizedStringKey
    var detail: LocalizedStringKey? = nil
    @ViewBuilder var actions: Actions

    var body: some View {
        VStack(spacing: 8) {
            Image(systemName: symbol)
                .font(.system(size: 29, weight: .light))
                .foregroundStyle(.secondary)
                .frame(height: 34)
                .accessibilityHidden(true)
            Text(title)
                .font(.headline)
                .lineLimit(2)
            Text(detail ?? " ")
                .font(.callout)
                .foregroundStyle(.secondary)
                .lineLimit(2, reservesSpace: true)
                .accessibilityHidden(detail == nil)
            VStack(spacing: 7) { actions }
                .frame(height: 46, alignment: .top)
        }
        .multilineTextAlignment(.center)
    }
}

private struct ResultPane: View {
    @Bindable var workspace: Workspace
    @State private var copied = false

    var body: some View {
        WorkspacePane {
            Text("SVG Result").font(.headline).foregroundStyle(.primary).fixedSize()
                .accessibilityAddTraits(.isHeader)
            Spacer(minLength: 4)
            Picker("Result View", selection: $workspace.showSource) {
                Text("Preview").tag(false)
                Text("Source").tag(true)
            }
            .labelsHidden()
            .pickerStyle(.segmented)
            .fixedSize()
            Button(action: workspace.copy) {
                Label(copied ? "SVG Source Copied" : "Copy SVG Source",
                      systemImage: copied ? "checkmark" : "document.on.document")
            }
            .labelStyle(.iconOnly)
            .buttonStyle(.borderless)
            .frame(width: 24)
            .disabled(!workspace.canCopy)
            .help(copied ? "SVG Source Copied" : "Copy SVG Source")
            .task(id: workspace.copyConfirmation) {
                copied = workspace.copyConfirmation != nil
                guard copied else { return }
                do { try await Task.sleep(for: .seconds(1.4)) } catch { return }
                copied = false
            }
        } content: {
            if workspace.showSource, workspace.canCopy {
                SVGSourceView(source: workspace.exportable ?? workspace.raw, streaming: workspace.busy,
                              accessibilityTitle: workspace.text("SVG Source"))
            } else if !workspace.showSource, let svg = workspace.preview {
                let size = workspace.image.map { CGSize(width: $0.pixelWidth, height: $0.pixelHeight) }
                ArtworkCanvas(aspect: SVGPreview.aspectRatio(of: svg), zoom: workspace.zoom, maximumSize: size) {
                    SVGPreview(svg: svg, checkerboard: workspace.checkerboard)
                        .allowsHitTesting(false)
                        .accessibilityRepresentation {
                            Image(systemName: "point.topleft.down.to.point.bottomright.curvepath")
                                .accessibilityLabel(Text("SVG Preview"))
                        }
                }
                .overlay(alignment: .bottom) {
                    if workspace.issue == nil, let notice = workspace.resultNotice {
                        Label(notice, systemImage: "info.circle")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 5)
                            .background(.bar)
                    }
                }
            } else {
                WorkspacePlaceholder(symbol: "point.topleft.down.to.point.bottomright.curvepath",
                                     title: placeholderTitle, detail: placeholderDetail) {
                    if workspace.busy {
                        ProgressView().controlSize(.small)
                    } else if workspace.canCopy && !workspace.showSource {
                        Button("View Source") { workspace.showSource = true }
                    }
                }
                .padding(18)
                .frame(maxWidth: 360)
                .padding(.horizontal, 18)
            }
        }
    }

    private var placeholderTitle: LocalizedStringKey {
        if workspace.busy || workspace.hasAttemptedConversion { return workspace.statusTitle }
        if workspace.image == nil { return "Import an image to generate an SVG" }
        return "Ready to convert"
    }

    private var placeholderDetail: LocalizedStringKey? {
        switch workspace.activity {
        case .generating: workspace.showSource ? nil : "Switch to Source to follow the live output."
        case .incomplete, .repeated, .stopped: workspace.resultNotice
        case .failed: workspace.canCopy ? "The available source was kept." : nil
        case .checking, .ready:
            if workspace.image == nil { nil }
            else if workspace.entry.flatMap({ workspace.readyModels[$0.id] }) == nil {
                "Choose an available model to generate an SVG."
            } else { "Click Generate SVG to start converting." }
        default: nil
        }
    }
}

private struct WorkspaceStatusBar: View {
    @Bindable var workspace: Workspace

    var body: some View {
        HStack(spacing: 10) {
            HStack(spacing: 6) {
                Circle().fill(statusColor).frame(width: 6, height: 6).accessibilityHidden(true)
                Text(workspace.statusTitle)
                    .lineLimit(1)
                    .help(workspace.resultNotice ?? workspace.statusTitle)
            }
            .layoutPriority(1)
            if let metrics = workspace.metrics, metrics.tokens > 0 || metrics.elapsed > 0 {
                HStack(spacing: 10) {
                    Text("\(metrics.tokens, format: .number) tokens")
                        .frame(minWidth: 66, alignment: .leading)
                    Text("\(metrics.elapsed, format: .number.precision(.fractionLength(1))) s")
                        .frame(minWidth: 46, alignment: .trailing)
                        .accessibilityLabel(Text("Generation time"))
                        .accessibilityValue(Text("\(metrics.elapsed, format: .number.precision(.fractionLength(1))) s"))
                    Text("\(metrics.tps, format: .number.precision(.fractionLength(1))) TPS")
                        .frame(minWidth: 61, alignment: .trailing)
                        .accessibilityLabel(Text("Tokens per second"))
                        .accessibilityValue(Text(metrics.tps, format: .number.precision(.fractionLength(1))))
                }
                .fixedSize()
            }
            Spacer(minLength: 4)
            Divider().frame(height: 15)
            HStack(spacing: 9) {
                Button("Fit to Window", systemImage: "arrow.up.left.and.arrow.down.right") { workspace.zoom = 1 }
                    .labelStyle(.iconOnly)
                    .help("Fit to Window")
                Slider(value: $workspace.zoom, in: 0.25...4) { Text("Zoom") }
                    .labelsHidden()
                    .frame(width: 86)
                    .help("Zoom")
                Text(workspace.zoom, format: .percent.precision(.fractionLength(0)))
                    .frame(width: 38, alignment: .trailing)
            }
            .disabled(workspace.image == nil)
            Toggle("Transparency Grid", systemImage: "checkerboard.rectangle", isOn: $workspace.checkerboard)
                .toggleStyle(.button)
                .labelStyle(.iconOnly)
                .help("Transparency Grid")
        }
        .buttonStyle(.borderless)
        .controlSize(.small)
        .font(.caption)
        .foregroundStyle(.secondary)
        .monospacedDigit()
        .padding(.horizontal, 12)
        .frame(height: 34)
        .background(.bar)
    }

    private var statusColor: Color {
        switch workspace.activity {
        case .failed: Color(nsColor: .systemRed)
        case .stopping, .repeated, .incomplete, .stopped: Color(nsColor: .systemOrange)
        case .loading, .encoding, .generating, .recovering, .evaluating, .refining, .merging: .accentColor
        case .complete: Color(nsColor: .systemGreen)
        case .ready, .checking: .secondary
        }
    }
}

private extension Workspace {
    var hasAttemptedConversion: Bool {
        switch activity {
        case .complete, .incomplete, .repeated, .stopped: true
        case .failed: image != nil
        default: false
        }
    }

    var statusTitle: LocalizedStringKey {
        switch activity {
        case .checking: "Checking model files…"
        case .ready: entry.flatMap { readyModels[$0.id] } == nil ? "Choose a model to get started" : "Ready"
        case .loading: "Loading model…"
        case .encoding: "Encoding image…"
        case .generating: "Generating SVG…"
        case .recovering: "Recovering generation…"
        case .evaluating: "Evaluating SVG…"
        case .refining: "Refining a region…"
        case .merging: "Merging SVG…"
        case .stopping: "Stopping…"
        case .complete: "SVG generated"
        case .incomplete: "Incomplete SVG"
        case .repeated: "Repetition detected"
        case .stopped: "Generation stopped"
        case .failed: image == nil ? "Unavailable" : "Generation failed"
        }
    }

    var resultNotice: LocalizedStringKey? {
        switch activity {
        case .incomplete:
            canCopy ? "The SVG is incomplete. The available result was kept." : "No usable SVG was generated."
        case .repeated:
            canCopy ? "Repetition detected. The result before the loop was kept." : "Generation ended before a usable SVG was available."
        case .stopped:
            canCopy ? "Generation stopped. The available result was kept." : nil
        default: nil
        }
    }
}
