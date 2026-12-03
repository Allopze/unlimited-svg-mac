import SwiftUI

@main
struct UnlimitedSVGApp: App {
    @State private var workspace = Workspace()
    @State private var showsControls = true

    var body: some Scene {
        Window("Unlimited SVG", id: "workspace") {
            WorkspaceView(workspace: workspace, showsControls: showsControls)
                .environment(\.locale, workspace.locale)
                .frame(minWidth: 760, minHeight: 460)
                .task { workspace.start() }
                .onOpenURL { workspace.loadImage($0) }
        }
        .defaultSize(width: 1_080, height: 670)
        .windowResizability(.contentMinSize)
        .windowStyle(.hiddenTitleBar)
        .windowBackgroundDragBehavior(.enabled)
        .commands {
            CommandGroup(replacing: .newItem) {
                Button(workspace.text("Open Image…"), action: workspace.openImage)
                    .keyboardShortcut("o")
                    .disabled(workspace.busy || workspace.readingImage)
                Button(workspace.text("Paste Image"), action: workspace.paste)
                    .keyboardShortcut("v")
                    .disabled(workspace.busy || workspace.readingImage)
            }
            CommandGroup(after: .saveItem) {
                Button(workspace.text("Export SVG…"), action: workspace.export)
                    .keyboardShortcut("s")
                    .disabled(workspace.exportable == nil || workspace.busy)
                Button(workspace.text("Copy SVG Source"), action: workspace.copy)
                    .keyboardShortcut("c", modifiers: [.command, .shift])
                    .disabled(!workspace.canCopy)
            }
            CommandMenu(workspace.text("Conversion")) {
                Button(workspace.text("Generate SVG"), action: workspace.generate)
                    .keyboardShortcut(.return, modifiers: .command)
                    .disabled(!workspace.canGenerate)
                Button(workspace.text("Stop Generation"), action: workspace.stop)
                    .keyboardShortcut(.escape, modifiers: [])
                    .disabled(!workspace.busy || workspace.activity == .stopping)
            }
            CommandMenu(workspace.text("Canvas")) {
                Toggle(workspace.text("Show Floating Controls"), isOn: $showsControls)
                    .keyboardShortcut("t", modifiers: [.command, .option])
                Divider()
                Picker("Comparison Mode", selection: Binding(
                    get: { workspace.effectiveComparison },
                    set: workspace.selectComparison
                )) {
                    Text("Side by Side").tag(CanvasMode.sideBySide)
                    Text("Slider Comparison").tag(CanvasMode.slider).disabled(!workspace.canPreview)
                    Text("Independent Preview").tag(CanvasMode.preview)
                }
                .disabled(!workspace.canPreview && !workspace.showsSource)
                Button(workspace.text("View Source")) { workspace.showSource = true }
                    .disabled(!workspace.canCopy || workspace.showsSource)
                Button(workspace.text("SVG Preview")) { workspace.showSource = false }
                    .disabled(!workspace.canPreview || !workspace.showsSource)
                Divider()
                Button(workspace.text("Fit to Window"), action: workspace.fitCanvas)
                    .keyboardShortcut("0")
                    .disabled(workspace.image == nil)
                Button(workspace.text("Zoom In")) { workspace.setCanvasZoom(workspace.zoom * 1.25) }
                    .keyboardShortcut("+")
                    .disabled(workspace.image == nil || workspace.zoom >= 4)
                Button(workspace.text("Zoom Out")) { workspace.setCanvasZoom(workspace.zoom / 1.25) }
                    .keyboardShortcut("-")
                    .disabled(workspace.image == nil || workspace.zoom <= 0.25)
                Toggle(workspace.text("Transparency Grid"), isOn: $workspace.checkerboard)
                    .disabled(workspace.image == nil)
            }
        }
        Settings {
            SettingsView(workspace: workspace)
                .environment(\.locale, workspace.locale)
        }
    }
}
