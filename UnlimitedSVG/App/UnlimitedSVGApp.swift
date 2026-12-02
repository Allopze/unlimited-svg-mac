import SwiftUI

@main
struct UnlimitedSVGApp: App {
    @State private var workspace = Workspace()

    var body: some Scene {
        Window("Unlimited SVG", id: "workspace") {
            WorkspaceView(workspace: workspace)
                .environment(\.locale, workspace.locale)
                .frame(minWidth: 760, minHeight: 460)
                .task { workspace.start() }
                .onOpenURL { workspace.loadImage($0) }
        }
        .defaultSize(width: 1_080, height: 670)
        .windowResizability(.contentMinSize)
        .windowToolbarLabelStyle(fixed: .titleAndIcon)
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
                Divider()
                Button(workspace.text("Fit to Window")) { workspace.zoom = 1 }
                    .keyboardShortcut("0")
                Button(workspace.text("Zoom In")) { workspace.zoom = min(4, workspace.zoom * 1.25) }
                    .keyboardShortcut("+")
                Button(workspace.text("Zoom Out")) { workspace.zoom = max(0.25, workspace.zoom / 1.25) }
                    .keyboardShortcut("-")
            }
        }
        Settings {
            SettingsView(workspace: workspace)
                .environment(\.locale, workspace.locale)
        }
    }
}
