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
                // Keep a native title-bar drag target beside the traffic lights at every zoom.
                Color.clear
                    .frame(width: 76, height: 28)
                    .contentShape(Rectangle())
                    .gesture(WindowDragGesture())
                    .accessibilityHidden(true)
                    .padding(.leading, 86)
            }
            .overlay(alignment: .top) {
                if showsControls {
                    GenerationIsland(workspace: workspace, compact: compact)
                        .padding(.top, 10)
                }
            }
            .overlay(alignment: .topTrailing) {
                if showsControls, workspace.canCopy || workspace.showsSource || workspace.canPreview {
                    ResultActions(workspace: workspace, compact: compact)
                        .padding(.top, 62)
                        .padding(.trailing, 14)
                }
            }
            .overlay(alignment: .bottom) {
                GenerationStatus(workspace: workspace)
                    .padding(.horizontal, 14)
                    .padding(.bottom, hasArtwork ? 56 : 14)
            }
            .overlay(alignment: .bottom) {
                if showsControls, hasArtwork {
                    CanvasControls(workspace: workspace, compact: compact)
                        .padding(.bottom, 12)
                }
            }
            .overlay(alignment: .bottomLeading) {
                if showsControls, let image = workspace.image,
                   !workspace.hasResultRegion || workspace.effectiveComparison != .preview {
                    ImageInfo(image: image, width: compact ? 160 : 224)
                        .padding(.leading, 14)
                        .padding(.bottom, 12)
                }
            }
            .overlay(alignment: .bottomTrailing) {
                if showsControls, workspace.showsSource || workspace.canPreview {
                    ResultInfo(workspace: workspace)
                        .padding(.trailing, 14)
                        .padding(.bottom, 12)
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
        .ignoresSafeArea(.container)
        .background {
            if workspace.busy {
                GenerationEscapeKey(stop: workspace.stop)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
        }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.2), value: workspace.image != nil)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.15), value: highlighted)
        .sheet(isPresented: $workspace.showingModels) {
            ModelSheet(workspace: workspace)
                .environment(\.locale, workspace.locale)
        }
        .dropDestination(for: URL.self) { files, _ in
            guard acceptsDrop, let url = files.first(where: \.isFileURL) else { return false }
            workspace.loadImage(url)
            return true
        } isTargeted: { dropping = $0 }
    }
}

private struct GenerationEscapeKey: NSViewRepresentable {
    let stop: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        // AppKit source text can consume Escape before SwiftUI receives a command.
        context.coordinator.monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak view] event in
            guard let window = view?.window, window === (event.window ?? NSApp.keyWindow),
                  window.attachedSheet == nil,
                  (window.firstResponder as? NSTextView)?.isFieldEditor != true,
                  event.charactersIgnoringModifiers == "\u{1B}",
                  event.modifierFlags.intersection([.command, .control, .option, .shift]).isEmpty
            else { return event }
            stop()
            return nil
        }
        return view
    }

    func updateNSView(_ view: NSView, context: Context) {}

    static func dismantleNSView(_ view: NSView, coordinator: Coordinator) {
        if let monitor = coordinator.monitor { NSEvent.removeMonitor(monitor) }
        coordinator.monitor = nil
    }

    final class Coordinator {
        var monitor: Any?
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
                Text(dropping ? "Drop an image" : "Drop an image or press ⌘V to paste")
                    .foregroundStyle(dropping ? Color.accentColor : .secondary)
            }
        }
        .font(.callout)
        .multilineTextAlignment(.center)
    }
}
