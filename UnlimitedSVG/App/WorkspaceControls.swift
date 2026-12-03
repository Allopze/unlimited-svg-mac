import SwiftUI
import UnlimitedSVGCore

struct GenerationToolbar: View {
    @Bindable var workspace: Workspace
    let hasImage: Bool
    let compact: Bool

    var body: some View {
        GlassEffectContainer(spacing: 8) {
            HStack(spacing: 10) {
                HStack(spacing: 3) {
                    if hasImage {
                        Button("Open Image…", systemImage: "photo.badge.plus", action: workspace.openImage)
                            .labelStyle(CompactLabelStyle(compact: compact))
                            .buttonStyle(IslandButtonStyle())
                            .help("Open Image…")
                            .disabled(workspace.busy || workspace.readingImage)
                    }
                    modelMenu
                    if hasImage { modeMenu }
                }
                .modifier(GlassIsland())

                if hasImage { GenerationControl(workspace: workspace, compact: compact) }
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

    private var modeTitle: LocalizedStringKey {
        switch workspace.mode {
        case .fast: "Fast"
        case .adaptive: "Adaptive"
        case .refine: "Refine"
        }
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

struct CanvasControls: View {
    @Bindable var workspace: Workspace
    let compact: Bool

    var body: some View {
        HStack(spacing: 3) {
            if workspace.canPreview || workspace.showsSource {
                ForEach(CanvasMode.allCases) { mode in
                    if mode != .slider || workspace.canPreview {
                        Button(mode.title, systemImage: mode.symbol) { workspace.selectComparison(mode) }
                            .labelStyle(.iconOnly)
                            .buttonStyle(IslandButtonStyle(selected: workspace.effectiveComparison == mode))
                            .accessibilityAddTraits(workspace.effectiveComparison == mode ? .isSelected : [])
                            .help(Text(mode.title))
                    }
                }
                islandSeparator
            }

            Button("Zoom Out", systemImage: "minus") { workspace.setCanvasZoom(workspace.zoom / 1.25) }
                .labelStyle(.iconOnly)
                .buttonStyle(IslandButtonStyle())
                .help("Zoom Out")
                .disabled(workspace.zoom <= 0.25 || !workspace.showsArtwork)

            if !compact {
                Slider(value: Binding(get: { workspace.zoom }, set: workspace.setCanvasZoom), in: 0.25...4) {
                    Text("Zoom")
                }
                .labelsHidden()
                .controlSize(.small)
                .frame(width: 82)
                .help("Zoom")
                .accessibilityValue(workspace.zoom.formatted(.percent.precision(.fractionLength(0))))
                .disabled(!workspace.showsArtwork)
            }

            Text(workspace.zoom, format: .percent.precision(.fractionLength(0)))
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
                .frame(minWidth: 35)
                .accessibilityLabel(Text("Zoom"))
                .accessibilityValue(Text(workspace.zoom, format: .percent.precision(.fractionLength(0))))

            Button("Zoom In", systemImage: "plus") { workspace.setCanvasZoom(workspace.zoom * 1.25) }
                .labelStyle(.iconOnly)
                .buttonStyle(IslandButtonStyle())
                .help("Zoom In")
                .disabled(workspace.zoom >= 4 || !workspace.showsArtwork)

            islandSeparator

            Button("Fit to Window", systemImage: "arrow.up.left.and.arrow.down.right", action: workspace.fitCanvas)
                .labelStyle(.iconOnly)
                .buttonStyle(IslandButtonStyle())
                .help("Fit to Window")
                .disabled(!workspace.showsArtwork)

            Button("Transparency Grid", systemImage: "checkerboard.rectangle") { workspace.checkerboard.toggle() }
                .labelStyle(.iconOnly)
                .buttonStyle(IslandButtonStyle(selected: workspace.checkerboard))
                .accessibilityAddTraits(workspace.checkerboard ? .isSelected : [])
                .help("Transparency Grid")
                .disabled(!workspace.showsArtwork)
        }
        .modifier(GlassIsland(height: 34))
        .fixedSize()
    }
}

struct ResultActions: View {
    let workspace: Workspace
    let compact: Bool
    @State private var copied = false

    var body: some View {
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
                .buttonStyle(IslandButtonStyle(selected: workspace.showSource))
                .accessibilityAddTraits(workspace.showSource ? .isSelected : [])
                .help("SVG Source")

            }

            if workspace.canCopy {
                islandSeparator
                Button(copied ? "SVG Source Copied" : "Copy SVG Source",
                       systemImage: copied ? "checkmark" : "document.on.document", action: workspace.copy)
                    .labelStyle(.iconOnly)
                    .buttonStyle(IslandButtonStyle())
                    .help(copied ? "SVG Source Copied" : "Copy SVG Source")
            }

            if workspace.exportable != nil && !workspace.busy {
                Button("Export SVG…", systemImage: "square.and.arrow.up", action: workspace.export)
                    .labelStyle(.iconOnly)
                    .buttonStyle(IslandButtonStyle())
                    .help("Export SVG…")
            }
        }
        .modifier(GlassIsland(height: 32))
        .fixedSize()
        .task(id: workspace.copyConfirmation) {
            copied = workspace.copyConfirmation != nil
            guard copied else { return }
            do { try await Task.sleep(for: .seconds(1.4)) } catch { return }
            copied = false
        }
    }
}

struct GenerationStatus: View {
    let workspace: Workspace

    var body: some View {
        if let issue = workspace.issue {
            errorIsland(issue)
        } else if workspace.readingImage, workspace.image != nil {
            Label("Opening Image…", systemImage: "photo")
                .font(.caption)
                .padding(.horizontal, 8)
                .modifier(GlassIsland(height: 28))
        } else if workspace.activity == .ready, !workspace.managing, workspace.supported, !workspace.entries.isEmpty,
                  workspace.entry.flatMap({ workspace.readyModels[$0.id] }) == nil {
            Button("Choose a model to get started", systemImage: "square.stack.3d.up") { workspace.showingModels = true }
                .buttonStyle(IslandButtonStyle())
                .modifier(GlassIsland(height: 30))
        } else if workspace.activity != .ready || workspace.managing {
            activityIsland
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
                    Text("\(metrics.tokens, format: .number) tokens")
                    Text("\(metrics.tps, format: .number.precision(.fractionLength(1))) TPS")
                        .accessibilityLabel(Text("Tokens per second"))
                        .accessibilityValue(Text(metrics.tps, format: .number.precision(.fractionLength(1))))
                    Text("\(metrics.elapsed, format: .number.precision(.fractionLength(1))) s")
                        .accessibilityLabel(Text("Generation time"))
                        .accessibilityValue(Text("\(metrics.elapsed, format: .number.precision(.fractionLength(1))) s"))
                    if let bytes = workspace.exportBytes {
                        let format = ByteCountFormatStyle(style: .file, spellsOutZero: false)
                        Text(Int64(bytes), format: format)
                            .accessibilityLabel(Text("SVG file size"))
                            .accessibilityValue(Text(Int64(bytes), format: format))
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
        case .stopping, .repeated, .incomplete, .stopped: Color(nsColor: .systemOrange)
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

    var showsArtwork: Bool { effectiveComparison != .preview || !showsSource }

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
        default: nil
        }
    }
}
