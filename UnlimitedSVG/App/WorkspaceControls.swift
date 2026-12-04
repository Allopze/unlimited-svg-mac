import SwiftUI
import UnlimitedSVGCore

struct GenerationIsland: View {
    @Bindable var workspace: Workspace
    let compact: Bool
    @State private var showingBudgetPopover = false

    var body: some View {
        let hasImage = workspace.image != nil
        GlassEffectContainer(spacing: 8) {
            HStack(spacing: 10) {
                HStack(spacing: 3) {
                    Button("Open Image…", systemImage: "photo.badge.plus", action: workspace.openImage)
                        .labelStyle(CompactLabelStyle(compact: compact))
                        .buttonStyle(IslandButtonStyle())
                        .help("Open Image…")
                        .disabled(workspace.busy || workspace.readingImage)

                    Button {
                        workspace.showingBatch.toggle()
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "square.stack.3d.down.right")
                            if !workspace.batch.items.isEmpty {
                                Text("\(workspace.batch.items.count, format: .number)")
                                    .font(.caption2.monospacedDigit())
                            }
                        }
                    }
                    .buttonStyle(IslandButtonStyle(selected: workspace.showingBatch))
                    .help("Batch Queue")

                    modelMenu

                    if hasImage {
                        modeMenu
                        budgetButton
                        Button("Crop & Preprocess", systemImage: "crop") {
                            workspace.isCropping.toggle()
                        }
                        .labelStyle(.iconOnly)
                        .buttonStyle(IslandButtonStyle(selected: workspace.isCropping || !workspace.preprocessOptions.isIdentity))
                        .help("Crop & Preprocess")
                        .disabled(workspace.busy)
                    }
                }
                .modifier(GlassIsland())

                if hasImage {
                    GenerationControl(workspace: workspace, compact: compact)
                    if workspace.canContinue {
                        ContinueControl(workspace: workspace, compact: compact)
                    }
                }
            }
        }
        .fixedSize(horizontal: true, vertical: false)
    }

    private var modelMenu: some View {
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

            Button("Manage Models…", systemImage: "square.stack.3d.up") { workspace.showingModels = true }
                .disabled(!workspace.supported || workspace.busy || workspace.entries.isEmpty)

            if workspace.diagnostics?.loadedModelID != nil {
                Button("Unload Model from RAM", systemImage: "memorychip") {
                    workspace.unloadModelNow()
                }
                .disabled(workspace.working)
            }

            Divider()
            SettingsLink { Label("Settings…", systemImage: "gearshape") }
        } label: {
            IslandMenuLabel(symbol: "square.stack.3d.up") {
                if let entry = workspace.entry { Text(verbatim: "MLX \(entry.precision)") }
                else { Text("Models") }
            }
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .accessibilityLabel(Text("Model"))
        .accessibilityValue(workspace.entry.map { "MLX \($0.precision)" } ?? "")
        .help("Select or manage models")
    }

    private var modeMenu: some View {
        Menu {
            Picker("Generation Mode", selection: $workspace.mode) {
                Text("Fast").tag(GenerationMode.fast)
                Text("Adaptive").tag(GenerationMode.adaptive)
                Text("Refine (Experimental)").tag(GenerationMode.refine)
            }
        } label: {
            IslandMenuLabel(symbol: "slider.horizontal.3") {
                if !compact { Text(modeTitle) }
            }
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .accessibilityLabel(Text("Generation Mode"))
        .accessibilityValue(Text(modeTitle))
        .help(Text(modeTitle))
        .disabled(workspace.busy)
    }

    private var budgetButton: some View {
        Button {
            showingBudgetPopover.toggle()
        } label: {
            HStack(spacing: 4) {
                Image(systemName: "gauge.with.needle")
                if !compact {
                    Text(verbatim: budgetLabel)
                        .font(.caption.monospacedDigit())
                }
            }
        }
        .buttonStyle(IslandButtonStyle(selected: workspace.generationOptions.maxOutputTokens != nil || workspace.generationOptions.sampling.kind == .sampled))
        .help("Context & Sampling Options")
        .disabled(workspace.busy)
        .popover(isPresented: $showingBudgetPopover, arrowEdge: .bottom) {
            GenerationOptionsPopover(workspace: workspace)
        }
    }

    private var budgetLabel: String {
        if let max = workspace.generationOptions.maxOutputTokens {
            return max >= 1000 ? "\(max / 1000)K" : "\(max)"
        }
        if workspace.generationOptions.allowExtendedContext {
            return "\(workspace.generationOptions.extendedContextLimit / 1024)K"
        }
        return "32K"
    }

    private var modeTitle: LocalizedStringKey {
        switch workspace.mode {
        case .fast: "Fast"
        case .adaptive: "Adaptive"
        case .refine: "Refine"
        }
    }
}

private struct GenerationOptionsPopover: View {
    @Bindable var workspace: Workspace

    private var presets: [(label: String, tokens: Int?)] {
        var list: [(String, Int?)] = [
            ("2K", 2_048),
            ("4K", 4_096),
            ("8K", 8_192),
            ("16K", 16_384),
            ("Max (31.7K)", nil)
        ]
        if workspace.generationOptions.allowExtendedContext {
            let cap = workspace.generationOptions.extendedContextLimit - 1_060
            list.append(("Ext (\(cap / 1000)K)", cap))
        }
        return list
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 6) {
                Text("Output Token Budget")
                    .font(.headline)
                HStack(spacing: 6) {
                    ForEach(presets, id: \.label) { preset in
                        let selected = workspace.generationOptions.maxOutputTokens == preset.tokens
                        Button(preset.label) {
                            workspace.generationOptions.maxOutputTokens = preset.tokens
                        }
                        .buttonStyle(.bordered)
                        .tint(selected ? .accentColor : nil)
                        .controlSize(.small)
                    }
                }
                HStack {
                    Text("Custom Limit")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    TextField("Max", value: $workspace.generationOptions.maxOutputTokens, format: .number)
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 90)
                        .multilineTextAlignment(.trailing)
                }
            }

            Divider()

            VStack(alignment: .leading, spacing: 8) {
                Text("Sampling")
                    .font(.headline)
                Picker("Sampling", selection: $workspace.generationOptions.sampling.kind) {
                    Text("Deterministic (Greedy)").tag(SamplingConfig.Kind.greedy)
                    Text("Variation (Sampled)").tag(SamplingConfig.Kind.sampled)
                }
                .labelsHidden()
                .pickerStyle(.segmented)

                if workspace.generationOptions.sampling.kind == .sampled {
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text("Temperature")
                                .font(.caption)
                            Spacer()
                            Text(workspace.generationOptions.sampling.temperature, format: .number.precision(.fractionLength(2)))
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                        Slider(value: $workspace.generationOptions.sampling.temperature, in: 0.05...1.2, step: 0.05)
                            .controlSize(.small)

                        HStack {
                            Text("Seed (0 = random)")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            Spacer()
                            TextField("0", value: $workspace.generationOptions.sampling.seed, format: .number)
                                .textFieldStyle(.roundedBorder)
                                .frame(width: 84)
                                .multilineTextAlignment(.trailing)
                            Button("Randomize", systemImage: "dice") {
                                workspace.generationOptions.sampling.seed = UInt64.random(in: 1...999_999)
                            }
                            .labelStyle(.iconOnly)
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                        }
                    }
                }
            }
        }
        .padding(14)
        .frame(width: 340)
    }
}

private struct GenerationControl: View {
    let workspace: Workspace
    let compact: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let title: LocalizedStringKey = if workspace.busy {
            compact ? "Stop" : "Stop Generation"
        } else if workspace.hasAttemptedConversion {
            "Generate Again"
        } else {
            "Generate SVG"
        }
        let symbol = workspace.busy ? "stop.fill" : workspace.hasAttemptedConversion ? "arrow.clockwise" : "play.fill"

        Button {
            if workspace.busy { workspace.stop() }
            else { workspace.generate() }
        } label: {
            Label(title, systemImage: symbol)
                .font(.callout.weight(.semibold))
                .contentTransition(reduceMotion ? .identity : .symbolEffect(.replace))
                .frame(minWidth: compact ? 86 : 112)
                .padding(.horizontal, 2)
        }
        .buttonStyle(.glassProminent)
        .buttonBorderShape(.capsule)
        .controlSize(.large)
        .tint(workspace.busy ? Color(nsColor: .systemOrange) : .accentColor)
        .disabled(workspace.busy ? workspace.activity == .stopping : !workspace.canGenerate)
        .help(workspace.busy ? "Stop Generation" : title)
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.18), value: workspace.busy)
    }
}

private struct ContinueControl: View {
    let workspace: Workspace
    let compact: Bool

    var body: some View {
        Menu {
            Button("Continue to End", systemImage: "play.fill") {
                workspace.continueGeneration()
            }
            Button("Continue +2K Tokens") {
                workspace.continueGeneration(additionalTokens: 2_048)
            }
            Button("Continue +4K Tokens") {
                workspace.continueGeneration(additionalTokens: 4_096)
            }
            Button("Continue +8K Tokens") {
                workspace.continueGeneration(additionalTokens: 8_192)
            }
        } label: {
            Label(compact ? "Continue" : "Continue SVG", systemImage: "forward.frame.fill")
                .font(.callout.weight(.semibold))
                .padding(.horizontal, 4)
        } primaryAction: {
            workspace.continueGeneration()
        }
        .buttonStyle(.glass)
        .buttonBorderShape(.capsule)
        .controlSize(.large)
        .help("Continue generating from current SVG (⇧⌘↩)")
    }
}

struct CanvasControls: View {
    @Bindable var workspace: Workspace
    let compact: Bool
    private let percent: FloatingPointFormatStyle<Double>.Percent = .percent.precision(.fractionLength(0))
    @State private var customColor: Color = .white

    private var logZoomBinding: Binding<Double> {
        Binding(
            get: { log2(max(0.25, min(16, workspace.zoom))) },
            set: { workspace.setCanvasZoom(pow(2, $0)) }
        )
    }

    var body: some View {
        HStack(spacing: 3) {
            Button("Zoom Out", systemImage: "minus") { workspace.setCanvasZoom(workspace.zoom / 1.25) }
                .labelStyle(.iconOnly)
                .buttonStyle(IslandButtonStyle())
                .help("Zoom Out")
                .disabled(workspace.zoom <= 0.25 || !workspace.showsArtwork)

            if !compact {
                Slider(value: logZoomBinding, in: -2...4) {
                    Text("Zoom")
                }
                .labelsHidden()
                .controlSize(.small)
                .frame(width: 88)
                .help("Zoom")
                .accessibilityValue(workspace.zoom.formatted(.percent.precision(.fractionLength(0))))
                .disabled(!workspace.showsArtwork)
            }

            Menu {
                ForEach([0.25, 0.5, 1.0, 2.0, 4.0, 8.0, 16.0], id: \.self) { zoom in
                    Button { workspace.setCanvasZoom(zoom) } label: { Text(zoom, format: percent) }
                }
            } label: {
                IslandButtonLabel {
                    Text(workspace.zoom, format: percent)
                        .font(.caption.monospacedDigit())
                        .frame(minWidth: 38)
                }
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .help("Zoom")
            .accessibilityLabel(Text("Zoom"))
            .accessibilityValue(Text(workspace.zoom, format: percent))
            .disabled(!workspace.showsArtwork)

            Button("Zoom In", systemImage: "plus") { workspace.setCanvasZoom(workspace.zoom * 1.25) }
                .labelStyle(.iconOnly)
                .buttonStyle(IslandButtonStyle())
                .help("Zoom In")
                .disabled(workspace.zoom >= 16 || !workspace.showsArtwork)

            islandSeparator

            Button("Fit to Window", systemImage: "arrow.up.left.and.arrow.down.right", action: workspace.fitCanvas)
                .labelStyle(.iconOnly)
                .buttonStyle(IslandButtonStyle())
                .help("Fit to Window")
                .disabled(!workspace.showsArtwork)

            Menu {
                Button("Transparency Grid", systemImage: "checkerboard.rectangle") {
                    workspace.canvasBackground = .checkerboard
                }
                Button("White") { workspace.canvasBackground = .white }
                Button("Black") { workspace.canvasBackground = .black }
                Button("Neutral Gray") { workspace.canvasBackground = .neutralGray }
                Divider()
                Button("Use Dark Blue Backdrop") {
                    workspace.canvasBackground = .custom(r: 18, g: 26, b: 42)
                }
                Button("Use Warm Paper Backdrop") {
                    workspace.canvasBackground = .custom(r: 246, g: 243, b: 236)
                }
            } label: {
                IslandMenuLabel(symbol: "checkerboard.rectangle") {
                    EmptyView()
                }
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .help("Canvas Background")
            .disabled(!workspace.showsArtwork)
        }
        .modifier(GlassIsland(height: 34))
        .fixedSize()
    }
}

struct ResultActions: View {
    @Bindable var workspace: Workspace
    let compact: Bool
    @State private var copied = false

    var body: some View {
        HStack(spacing: 8) {
            if workspace.canPreview || workspace.showsSource {
                HStack(spacing: 3) {
                    ForEach(CanvasMode.allCases) { mode in
                        if mode != .slider || workspace.canPreview {
                            let selected = workspace.effectiveComparison == mode
                            Button(mode.title, systemImage: mode.symbol) { workspace.selectComparison(mode) }
                                .labelStyle(.iconOnly)
                                .buttonStyle(IslandButtonStyle(selected: selected))
                                .accessibilityAddTraits(selected ? .isSelected : [])
                                .help(Text(mode.title))
                        }
                    }

                    islandSeparator

                    Button("Wireframe", systemImage: "cube.transparent") {
                        workspace.wireframe.toggle()
                    }
                    .labelStyle(.iconOnly)
                    .buttonStyle(IslandButtonStyle(selected: workspace.wireframe))
                    .help("Wireframe Outline (⇧⌘W)")
                    .disabled(!workspace.canPreview || workspace.showsSource)

                    if workspace.visualEvaluation?.heatmapPNGData != nil {
                        Button("Difference Heatmap", systemImage: "flame") {
                            workspace.showHeatmap.toggle()
                        }
                        .labelStyle(.iconOnly)
                        .buttonStyle(IslandButtonStyle(selected: workspace.showHeatmap))
                        .help("Toggle Error Heatmap")
                        .disabled(!workspace.canPreview || workspace.showsSource)
                    }

                    if workspace.canPreview && !workspace.busy && !workspace.showsSource {
                        Button("Refine Region", systemImage: "viewfinder") {
                            workspace.isSelectingRefineRegion.toggle()
                        }
                        .labelStyle(.iconOnly)
                        .buttonStyle(IslandButtonStyle(selected: workspace.isSelectingRefineRegion))
                        .help("Select Region to Refine")
                    }

                    if workspace.canUndoManualRefine {
                        Button("Undo Region Refine", systemImage: "arrow.uturn.backward") {
                            workspace.undoManualRefine()
                        }
                        .labelStyle(.iconOnly)
                        .buttonStyle(IslandButtonStyle())
                        .help("Undo Region Refine")
                    }
                }
                .modifier(GlassIsland(height: 34))
            }

            outputActions

            HStack(spacing: 3) {
                Button("History", systemImage: "clock.arrow.circlepath") {
                    workspace.showingHistory.toggle()
                }
                .labelStyle(.iconOnly)
                .buttonStyle(IslandButtonStyle(selected: workspace.showingHistory))
                .help("Conversion History")
                .popover(isPresented: $workspace.showingHistory, arrowEdge: .bottom) {
                    HistoryPopoverView(
                        store: workspace.history,
                        currentImageData: workspace.image?.data,
                        comparingSnapshotID: workspace.comparingSnapshot?.id,
                        onRestore: { snap in
                            workspace.restoreSnapshot(snap)
                            workspace.showingHistory = false
                        },
                        onCompare: { snap in
                            workspace.comparingSnapshot = snap
                            if snap != nil && workspace.effectiveComparison == .preview {
                                workspace.comparisonMode = .sideBySide
                            }
                        },
                        onClose: { workspace.showingHistory = false }
                    )
                    .environment(\.locale, workspace.locale)
                }

                Button("Inspector", systemImage: "sidebar.trailing") {
                    workspace.showingInspector.toggle()
                }
                .labelStyle(.iconOnly)
                .buttonStyle(IslandButtonStyle(selected: workspace.showingInspector))
                .help("Toggle SVG Inspector (⌥⌘I)")
            }
            .modifier(GlassIsland(height: 34))
        }
        .fixedSize()
        .task(id: workspace.copyConfirmation) {
            copied = workspace.copyConfirmation != nil
            guard copied else { return }
            do { try await Task.sleep(for: .seconds(1.4)) } catch { return }
            copied = false
        }
    }

    private var outputActions: some View {
        HStack(spacing: 3) {
            if workspace.canPreview {
                Button("Preview", systemImage: "eye") { workspace.showSource = false }
                    .labelStyle(CompactLabelStyle(compact: compact))
                    .buttonStyle(IslandButtonStyle(selected: !workspace.showsSource))
                    .accessibilityAddTraits(workspace.showsSource ? [] : .isSelected)
                    .help("SVG Preview")
            }

            if workspace.canCopy || workspace.showsSource {
                Button("Source", systemImage: "chevron.left.forwardslash.chevron.right") {
                    workspace.showSource = workspace.canPreview || !workspace.showsSource
                }
                .labelStyle(CompactLabelStyle(compact: compact))
                .buttonStyle(IslandButtonStyle(selected: workspace.showsSource))
                .accessibilityAddTraits(workspace.showsSource ? .isSelected : [])
                .help("SVG Source")
            }

            if workspace.canCopy {
                islandSeparator
                Menu {
                    Button("Copy SVG Source") { workspace.copyAs(.svg) }
                    Divider()
                    Button("Copy as React JSX") { workspace.copyAs(.reactJSX) }
                    Button("Copy as React TSX") { workspace.copyAs(.reactTSX) }
                    Button("Copy as SwiftUI Shape") { workspace.copyAs(.swiftUIShape) }
                    Button("Copy as Data URI") { workspace.copyAs(.dataURI) }
                    Button("Copy as CSS Background") { workspace.copyAs(.cssBackground) }
                } label: {
                    IslandButtonLabel {
                        Image(systemName: copied ? "checkmark" : "document.on.document")
                    }
                } primaryAction: {
                    workspace.copy()
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
                .help(copied ? "SVG Source Copied" : "Copy SVG Source / Code")
            }

            if let svg = workspace.currentExportableSVG, !workspace.busy {
                Menu {
                    Button("Export SVG…") { workspace.exportAs(.svg) }
                    Button("Export Vector PDF…") { workspace.exportAs(.pdf) }
                    Divider()
                    Button("Export PNG (1×)…") { workspace.exportAs(.png1x) }
                    Button("Export PNG (2×)…") { workspace.exportAs(.png2x) }
                    Button("Export PNG (3×)…") { workspace.exportAs(.png3x) }
                } label: {
                    IslandButtonLabel {
                        Image(systemName: "square.and.arrow.up")
                    }
                } primaryAction: {
                    workspace.export()
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
                .help("Export SVG / PDF / PNG…")

                Image(systemName: "arrow.up.forward.square")
                    .font(.callout.weight(.medium))
                    .frame(minWidth: 26, minHeight: 27)
                    .help("Drag SVG file to Figma, Illustrator, or Finder")
                    .draggable(SVGTransferable(
                        filename: workspace.image?.name ?? "UnlimitedSVG",
                        svgData: Data(svg.utf8)
                    ))
            }
        }
        .modifier(GlassIsland(height: 34))
    }
}

struct ImageInfo: View {
    let image: InputImage
    let width: CGFloat

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "photo")
                .accessibilityHidden(true)
            Text(verbatim: image.fileName)
                .lineLimit(1)
                .truncationMode(.middle)
            Text("\(image.pixelWidth, format: .number.grouping(.never)) × \(image.pixelHeight, format: .number.grouping(.never)) px")
                .monospacedDigit()
                .fixedSize()
        }
        .frame(maxWidth: width, alignment: .leading)
        .fixedSize(horizontal: true, vertical: false)
        .modifier(CanvasInfoStyle())
    }
}

struct ResultInfo: View {
    @Bindable var workspace: Workspace

    var body: some View {
        let title: LocalizedStringKey = if workspace.showsSource { "SVG Source" }
            else if workspace.previousPreview != nil { "Previous SVG" }
            else { "SVG" }
        HStack(spacing: 6) {
            Text(title)
            if let sim = workspace.visualEvaluation?.similarity ?? workspace.metrics?.similarity {
                Text("·")
                Text(sim, format: .percent.precision(.fractionLength(1)))
                    .monospacedDigit()
            }
            if workspace.hasAttemptedConversion {
                Button("Metrics", systemImage: "info.circle") {
                    workspace.pinMetrics.toggle()
                }
                .labelStyle(.iconOnly)
                .buttonStyle(.borderless)
                .controlSize(.mini)
                .help("Pin or hide metrics bar")
            }
        }
        .font(.caption)
        .foregroundStyle(.secondary)
        .padding(.horizontal, 7)
        .modifier(GlassIsland(height: 24))
        .ifLetSVG(workspace.currentExportableSVG, name: workspace.image?.name)
    }
}

private extension View {
    @ViewBuilder
    func ifLetSVG(_ svg: String?, name: String?) -> some View {
        if let svg {
            self.draggable(SVGTransferable(filename: name ?? "UnlimitedSVG", svgData: Data(svg.utf8)))
        } else {
            self
        }
    }
}

private struct CanvasInfoStyle: ViewModifier {
    func body(content: Content) -> some View {
        content
            .font(.caption)
            .foregroundStyle(.secondary)
            .padding(.horizontal, 5)
            .modifier(GlassIsland(height: 24))
            .allowsHitTesting(false)
            .accessibilityElement(children: .combine)
    }
}

struct GenerationStatus: View {
    @Bindable var workspace: Workspace
    @State private var expiredSummary: Workspace.Activity?

    var body: some View {
        Group {
            if let issue = workspace.issue {
                errorIsland(issue)
            } else if workspace.readingImage, workspace.image != nil {
                Label("Opening Image…", systemImage: "photo")
                    .font(.caption)
                    .padding(.horizontal, 8)
                    .modifier(GlassIsland(height: 28))
                    .allowsHitTesting(false)
            } else if workspace.activity == .ready, !workspace.managing, workspace.supported, !workspace.entries.isEmpty,
                      workspace.entry.flatMap({ workspace.readyModels[$0.id] }) == nil {
                Button("Choose a model to get started", systemImage: "square.stack.3d.up") { workspace.showingModels = true }
                    .buttonStyle(IslandButtonStyle())
                    .modifier(GlassIsland(height: 30))
            } else if workspace.busy || workspace.managing || workspace.activity == .checking ||
                        workspace.pinMetrics ||
                        (workspace.hasAttemptedConversion && workspace.activity != .failed && workspace.activity != expiredSummary) {
                activityIsland
                    .onTapGesture {
                        if workspace.hasAttemptedConversion && !workspace.busy {
                            workspace.pinMetrics.toggle()
                        }
                    }
            }
        }
        .task(id: workspace.activity) {
            expiredSummary = nil
            let activity = workspace.activity
            let duration: Duration
            switch activity {
            case .complete, .stopped: duration = .seconds(5)
            case .incomplete, .repeated, .tokenLimitReached: duration = .seconds(10)
            default: return
            }
            do { try await Task.sleep(for: duration) } catch { return }
            expiredSummary = activity
        }
    }

    private func errorIsland(_ issue: any Error) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "exclamationmark.triangle")
                .foregroundStyle(.orange)
                .accessibilityHidden(true)
            Text(workspace.display(issue))
                .fixedSize(horizontal: false, vertical: true)
            if workspace.activity == .failed && workspace.canCopy {
                Text("The available source was kept.")
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Button("Dismiss", systemImage: "xmark", action: workspace.clearIssue)
                .labelStyle(.iconOnly)
                .buttonStyle(IslandButtonStyle())
                .help("Dismiss")
        }
        .font(.caption)
        .padding(.leading, 10)
        .modifier(GlassIsland(height: 30))
        .accessibilityElement(children: .contain)
    }

    private var activityIsland: some View {
        HStack(spacing: 9) {
            HStack(spacing: 7) {
                Circle().fill(statusColor).frame(width: 5, height: 5).accessibilityHidden(true)
                Text(workspace.statusTitle).fontWeight(.medium)
            }
            if let notice = workspace.resultNotice {
                Text(notice)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .help(Text(notice))
                    .layoutPriority(-1)
            }
            if let metrics = workspace.metrics, metrics.tokens > 0 || metrics.elapsed > 0 {
                islandSeparator
                HStack(spacing: 9) {
                    if let budget = metrics.tokenBudget, budget > 0 {
                        HStack(spacing: 4) {
                            Text("\(metrics.tokens, format: .number)/\(budget, format: .number)")
                            if workspace.busy {
                                ProgressView(value: Double(min(metrics.tokens, budget)), total: Double(budget))
                                    .frame(width: 36)
                                    .controlSize(.mini)
                            }
                        }
                    } else {
                        Text("\(metrics.tokens, format: .number) tokens")
                    }
                    if metrics.usedVisualCache {
                        Image(systemName: "bolt.fill")
                            .foregroundStyle(.yellow)
                            .help("Visual encoder cache reused")
                    }
                    Text("\(metrics.tps, format: .number.precision(.fractionLength(1))) TPS")
                        .accessibilityLabel(Text("Tokens per second"))
                        .accessibilityValue(Text(metrics.tps, format: .number.precision(.fractionLength(1))))
                    Text("\(metrics.elapsed, format: .number.precision(.fractionLength(1))) s")
                        .accessibilityLabel(Text("Generation time"))
                        .accessibilityValue(Text("\(metrics.elapsed, format: .number.precision(.fractionLength(1))) s"))
                    if let sim = workspace.visualEvaluation?.similarity ?? metrics.similarity {
                        Text(sim, format: .percent.precision(.fractionLength(1)))
                            .help("Visual similarity")
                    }
                    if let count = workspace.inspection?.drawableCount ?? (metrics.drawingCount > 0 ? metrics.drawingCount : nil) {
                        Text("\(count, format: .number) paths")
                    }
                    if let bytes = workspace.exportBytes {
                        let format = ByteCountFormatStyle(style: .file, spellsOutZero: false)
                        if let rawBytes = workspace.rawExportBytes, rawBytes != bytes {
                            Text("\(Int64(rawBytes), format: format) → \(Int64(bytes), format: format)")
                        } else {
                            Text(Int64(bytes), format: format)
                                .accessibilityLabel(Text("SVG file size"))
                                .accessibilityValue(Text(Int64(bytes), format: format))
                        }
                    }
                    if metrics.recoveries > 0 {
                        Text("\(metrics.recoveries, format: .number) rec")
                            .help("Loop/EOS recoveries")
                    }
                }
                .fixedSize()
                .foregroundStyle(.secondary)
                .monospacedDigit()
            }
        }
        .font(.caption)
        .padding(.horizontal, 7)
        .padding(.vertical, 2)
        .modifier(GlassIsland(height: 28))
        .accessibilityElement(children: .contain)
    }

    private var statusColor: Color {
        switch workspace.activity {
        case .failed: Color(nsColor: .systemRed)
        case .stopping, .repeated, .incomplete, .stopped, .tokenLimitReached: Color(nsColor: .systemOrange)
        case .loading, .encoding, .generating, .recovering, .evaluating, .refining, .merging: .accentColor
        case .complete: Color(nsColor: .systemGreen)
        case .ready, .checking: .secondary
        }
    }
}

struct GlassIsland: ViewModifier {
    var height: CGFloat = 38
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var contrast

    func body(content: Content) -> some View {
        let island = content.padding(.horizontal, 4).frame(minHeight: height)
            .contentShape(.interaction, Capsule())
        if reduceTransparency {
            island
                .background(Color(nsColor: .controlBackgroundColor), in: Capsule())
                .overlay {
                    Capsule().strokeBorder(Color.primary.opacity(contrast == .increased ? 0.45 : 0.18))
                        .allowsHitTesting(false)
                }
        } else {
            island.glassEffect(.regular, in: .capsule)
        }
    }
}

private struct IslandButtonStyle: ButtonStyle {
    var selected = false

    func makeBody(configuration: Configuration) -> some View {
        IslandButtonLabel(selected: selected, pressed: configuration.isPressed) { configuration.label }
    }
}

private struct IslandButtonLabel<Content: View>: View {
    var selected = false
    var pressed = false
    @ViewBuilder var content: Content
    @State private var hovering = false
    @Environment(\.isEnabled) private var enabled
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        let emphasis = pressed || (hovering && enabled) || selected
        content
            .font(.callout.weight(.medium))
            .padding(.horizontal, 7)
            .frame(minWidth: 29, minHeight: 27)
            .foregroundStyle(enabled ? .primary : .tertiary)
            .background {
                if emphasis {
                    Capsule().fill(Color.primary.opacity(contrast == .increased ? 0.19 : pressed ? 0.14 : 0.08))
                }
            }
            .contentShape(Capsule())
            .onHover { hovering = $0 }
            .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: emphasis)
    }
}

private struct IslandMenuLabel<Title: View>: View {
    let symbol: String
    @ViewBuilder var title: Title

    var body: some View {
        IslandButtonLabel {
            HStack(spacing: 6) {
                Image(systemName: symbol)
                title
            }
        }
    }
}

private struct CompactLabelStyle: LabelStyle {
    let compact: Bool

    func makeBody(configuration: Configuration) -> some View {
        if compact { configuration.icon }
        else {
            HStack(spacing: 5) {
                configuration.icon
                configuration.title
            }
        }
    }
}

private var islandSeparator: some View {
    Capsule()
        .fill(.quaternary)
        .frame(width: 1, height: 13)
        .padding(.horizontal, 3)
        .accessibilityHidden(true)
}

extension Workspace {
    var showsSource: Bool { showSource && (busy || canCopy) }
    var effectiveComparison: CanvasMode {
        switch comparisonMode {
        case .slider where showsSource || (!busy && !canPreview), .preview where !busy && !showsSource && !canPreview:
            .sideBySide
        default:
            comparisonMode
        }
    }

    var showsArtwork: Bool {
        !hasResultRegion || effectiveComparison != .preview || (!showsSource && canPreview)
    }

    var hasAttemptedConversion: Bool {
        switch activity {
        case .complete, .incomplete, .repeated, .stopped, .tokenLimitReached: true
        case .failed: image != nil
        default: false
        }
    }

    var statusTitle: LocalizedStringKey {
        switch activity {
        case .checking: "Checking model files…"
        case .ready:
            switch downloadState {
            case .downloading: "Downloading Model…"
            case .pausing: "Pausing…"
            case .cancelling: "Cancelling…"
            default: "Checking model files…"
            }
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
        case .tokenLimitReached: "Token limit reached"
        case .failed: image == nil ? "Unavailable" : "Generation failed"
        }
    }

    var resultNotice: LocalizedStringKey? {
        switch activity {
        case .incomplete:
            canCopy ? "The available result was kept." : "No usable SVG was generated."
        case .repeated:
            canCopy ? "The result before the loop was kept." : "No usable SVG was generated."
        case .stopped:
            canCopy ? "The available result was kept." : nil
        case .tokenLimitReached:
            "Continue to finish the SVG."
        default: nil
        }
    }
}
