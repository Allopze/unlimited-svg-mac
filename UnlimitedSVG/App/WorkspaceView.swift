import SwiftUI

struct WorkspaceView: View {
    @Bindable var workspace: Workspace
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var dropping = false
    @State private var compact = false

    var body: some View {
        let hasImage = workspace.image != nil
        let acceptsDrop = !workspace.busy && !workspace.readingImage
        let highlighted = dropping && acceptsDrop

        VStack(spacing: 0) {
            GenerationToolbar(workspace: workspace, hasImage: hasImage, compact: compact)
                // Leave the system window buttons and a drag area clear at every width.
                .padding(.horizontal, 84)
                .frame(height: 52)
                .padding(.top, 8)
                .zIndex(1)

            ZStack {
                if let image = workspace.image {
                    ImageComparisonView(workspace: workspace, image: image, compact: compact)
                        .transition(.opacity)
                } else {
                    EmptyCanvasView(open: workspace.openImage, opening: workspace.readingImage, dropping: highlighted)
                        .transition(.opacity)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .padding(.horizontal, compact ? 22 : 34)

            GenerationStatus(workspace: workspace)
                .padding(.horizontal, 22)
                .frame(minHeight: hasImage ? 34 : 0)
                .padding(.bottom, hasImage ? 5 : 0)

            if hasImage {
                CanvasControls(workspace: workspace, compact: compact)
                    .transition(.opacity)
            }
        }
        .padding(.bottom, 14)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background {
            Color(nsColor: .windowBackgroundColor)
                .ignoresSafeArea()
        }
        .background {
            if workspace.busy {
                GenerationEscapeKey(stop: workspace.stop)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
        }
        .contentShape(Rectangle())
        .overlay {
            if highlighted {
                RoundedRectangle(cornerRadius: 18)
                    .strokeBorder(Color.accentColor, lineWidth: 2)
                    .padding(7)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
        }
        .onGeometryChange(for: Bool.self) { $0.size.width < 840 } action: { compact = $0 }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.2), value: hasImage)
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
