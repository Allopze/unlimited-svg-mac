import AppKit
import SwiftUI

struct WorkspaceView: View {
    @Bindable var workspace: Workspace
    let showsControls: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var dropping = false

    var body: some View {
        let acceptsDrop = !workspace.busy && !workspace.readingImage
        let highlighted = dropping && acceptsDrop
        let hasArtwork = workspace.image != nil && workspace.showsArtwork

        HStack(spacing: 0) {
            if workspace.showingBatch {
                BatchSidebarView(
                    queue: workspace.batch,
                    readyModel: workspace.readyModelSelection,
                    generationOptions: workspace.effectiveGenerationOptions,
                    postProcessOptions: workspace.postProcessOptions,
                    preprocessOptions: workspace.preprocessOptions,
                    onSelectItem: { workspace.loadBatchItemResult($0) },
                    onClose: { workspace.showingBatch = false }
                )
                .padding(.leading, 10)
                .padding(.top, 42)
                .padding(.bottom, 10)
                .transition(.move(edge: .leading).combined(with: .opacity))
            }

            GeometryReader { window in
                let compact = window.size.width < 840
                ZStack {
                    Color(nsColor: .windowBackgroundColor)
                        .allowsHitTesting(false)
                    if let image = workspace.image {
                        ImageComparisonView(workspace: workspace, image: image)
                            .transition(.opacity)
                    } else {
                        EmptyCanvasView(open: workspace.openImage, opening: workspace.readingImage, dropping: highlighted)
                            .transition(.opacity)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .clipped()
                .contentShape(Rectangle())
                // Overlay proposals come from the canvas. Their contents never size the canvas.
                .overlay(alignment: .topLeading) {
                    if !workspace.showingBatch {
                        // Keep a native title-bar drag target beside the traffic lights at every zoom.
                        Color.clear
                            .frame(width: 76, height: 28)
                            .contentShape(Rectangle())
                            .gesture(WindowDragGesture())
                            .accessibilityHidden(true)
                            .padding(.leading, 86)
                    }
                }
                .overlay(alignment: .top) {
                    if showsControls && !workspace.isCropping {
                        GenerationIsland(workspace: workspace, compact: compact)
                            .padding(.top, 10)
                    }
                }
                .overlay(alignment: .topTrailing) {
                    if showsControls && !workspace.isCropping,
                       workspace.canCopy || workspace.showsSource || workspace.canPreview {
                        ResultActions(workspace: workspace, compact: compact)
                            .padding(.top, 62)
                            .padding(.trailing, 14)
                    }
                }
                .overlay(alignment: .bottom) {
                    if !workspace.isCropping {
                        GenerationStatus(workspace: workspace)
                            .padding(.horizontal, 14)
                            .padding(.bottom, hasArtwork ? 56 : 14)
                    }
                }
                .overlay(alignment: .bottom) {
                    if showsControls && !workspace.isCropping && hasArtwork {
                        CanvasControls(workspace: workspace, compact: compact)
                            .padding(.bottom, 12)
                    }
                }
                .overlay(alignment: .bottomLeading) {
                    if showsControls && !workspace.isCropping, let image = workspace.image,
                       !workspace.hasResultRegion || workspace.effectiveComparison != .preview {
                        ImageInfo(image: image, width: compact ? 160 : 224)
                            .padding(.leading, 14)
                            .padding(.bottom, 12)
                    }
                }
                .overlay(alignment: .bottomTrailing) {
                    if showsControls && !workspace.isCropping,
                       workspace.showsSource || workspace.canPreview {
                        ResultInfo(workspace: workspace)
                            .padding(.trailing, 14)
                            .padding(.bottom, 12)
                    }
                }
                .overlay {
                    if workspace.isCropping, let base = workspace.originalImage ?? workspace.image {
                        ImageCropOverlay(
                            image: base.preview,
                            pixelWidth: base.pixelWidth,
                            pixelHeight: base.pixelHeight,
                            options: $workspace.preprocessOptions,
                            isProcessing: workspace.applyingPreprocess,
                            errorMessage: workspace.preprocessError,
                            onApply: { workspace.applyPreprocessing(removeBackground: false) },
                            onRemoveBackground: { workspace.applyPreprocessing(removeBackground: true) },
                            onReset: { workspace.resetPreprocessing() },
                            onCancel: { workspace.isCropping = false }
                        )
                        .transition(.opacity)
                    }
                }
                .overlay {
                    if highlighted {
                        RoundedRectangle(cornerRadius: 18)
                            .strokeBorder(Color.accentColor, lineWidth: 2)
                            .padding(7)
                            .allowsHitTesting(false)
                            .accessibilityHidden(true)
                    }
                }
            }

            if workspace.showingInspector {
                InspectorPanel(
                    options: $workspace.postProcessOptions,
                    result: workspace.postProcessResult,
                    inspection: workspace.inspection,
                    canCropBounds: workspace.canCropExportBounds,
                    onClose: { workspace.showingInspector = false },
                    onReset: { workspace.resetPostProcessOptions() }
                )
                .padding(.trailing, 10)
                .padding(.top, 10)
                .padding(.bottom, 10)
                .transition(.move(edge: .trailing).combined(with: .opacity))
            }
        }
        .background(Color(nsColor: .windowBackgroundColor))
        .ignoresSafeArea(.container)
        .background {
            CanvasKeyMonitor(workspace: workspace)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.2), value: workspace.image != nil)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.15), value: highlighted)
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.2), value: workspace.showingBatch)
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.2), value: workspace.showingInspector)
        .sheet(isPresented: $workspace.showingModels) {
            ModelSheet(workspace: workspace)
                .environment(\.locale, workspace.locale)
        }
        .dropDestination(for: URL.self) { files, _ in
            guard acceptsDrop else { return false }
            let fileURLs = files.filter(\.isFileURL)
            guard !fileURLs.isEmpty else { return false }

            let hasDirectory = fileURLs.contains { url in
                var isDir: ObjCBool = false
                return FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir) && isDir.boolValue
            }
            if fileURLs.count > 1 || hasDirectory {
                workspace.batch.enqueue(urls: fileURLs)
                workspace.showingBatch = true
                return true
            }

            let url = fileURLs[0]
            if url.pathExtension.lowercased() == "svg", workspace.image != nil {
                workspace.loadPartialSVGFile(url)
                return true
            }
            workspace.loadImage(url)
            return true
        } isTargeted: { dropping = $0 }
    }
}

private struct CanvasKeyMonitor: NSViewRepresentable {
    let workspace: Workspace

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        context.coordinator.workspace = workspace
        context.coordinator.attach(to: view)
        return view
    }

    func updateNSView(_ view: NSView, context: Context) {
        context.coordinator.workspace = workspace
    }

    static func dismantleNSView(_ view: NSView, coordinator: Coordinator) {
        coordinator.detach()
    }

    @MainActor
    final class Coordinator {
        weak var workspace: Workspace?
        private var keyDownMonitor: Any?
        private var keyUpMonitor: Any?

        func attach(to view: NSView) {
            keyDownMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self, weak view] event in
                guard let self, let workspace,
                      let window = view?.window, window === (event.window ?? NSApp.keyWindow),
                      window.attachedSheet == nil,
                      !(window.firstResponder is NSTextView) else {
                    return event
                }
                let modifiers = event.modifierFlags.intersection([.command, .control, .option, .shift])

                if event.charactersIgnoringModifiers == "\u{1B}", modifiers.isEmpty {
                    if workspace.busy {
                        workspace.stop()
                        return nil
                    }
                    if workspace.isSelectingRefineRegion {
                        workspace.isSelectingRefineRegion = false
                        return nil
                    }
                    if workspace.isCropping {
                        workspace.isCropping = false
                        return nil
                    }
                }

                if event.charactersIgnoringModifiers == " ", modifiers.isEmpty,
                   !event.isARepeat,
                   workspace.hasResultRegion, !workspace.showsSource, !workspace.isCropping {
                    workspace.isPeekingOriginal = true
                    return nil
                }

                if modifiers.isEmpty, workspace.canPreview || workspace.showsSource, !workspace.isCropping {
                    switch event.charactersIgnoringModifiers {
                    case "1":
                        workspace.selectComparison(.sideBySide)
                        return nil
                    case "2" where workspace.canPreview:
                        workspace.selectComparison(.slider)
                        return nil
                    case "3":
                        workspace.selectComparison(.preview)
                        return nil
                    default:
                        break
                    }
                }
                return event
            }

            keyUpMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyUp) { [weak self] event in
                if event.charactersIgnoringModifiers == " ", self?.workspace?.isPeekingOriginal == true {
                    self?.workspace?.isPeekingOriginal = false
                    return nil
                }
                return event
            }
        }

        func detach() {
            if let keyDownMonitor { NSEvent.removeMonitor(keyDownMonitor) }
            if let keyUpMonitor { NSEvent.removeMonitor(keyUpMonitor) }
            keyDownMonitor = nil
            keyUpMonitor = nil
        }
    }
}

private struct EmptyCanvasView: View {
    let open: () -> Void
    let opening: Bool
    let dropping: Bool

    var body: some View {
        VStack(spacing: 14) {
            Button(action: open) {
                Label("Choose an Image", systemImage: "photo.badge.plus")
                    .font(.headline)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 4)
            }
            .buttonStyle(.glass)
            .buttonBorderShape(.capsule)
            .controlSize(.large)
            .disabled(opening)
            .help("Open Image…")

            if opening {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("Opening Image…")
                }
                .foregroundStyle(.secondary)
            } else {
                Text(dropping ? "Drop an image or folder" : "Drop an image or folder, or press ⌘V to paste")
                    .foregroundStyle(dropping ? Color.accentColor : .secondary)
            }
        }
        .font(.callout)
        .multilineTextAlignment(.center)
    }
}
