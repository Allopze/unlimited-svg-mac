import SwiftUI
import UnlimitedSVGCore

@MainActor
private final class AppServices {
    let store: ModelStore
    let engine: InferenceEngine
    let history: HistoryStore
    let batch: BatchQueue
    let primaryWorkspace: Workspace
    private var primaryClaimed = false

    init() {
        let store = ModelStore(data: .applicationSupportDirectory.appending(path: "UnlimitedSVG"))
        let engine = InferenceEngine()
        let history = HistoryStore(directory: store.data.appending(path: "History"))
        let batch = BatchQueue(engine: engine)
        self.store = store
        self.engine = engine
        self.history = history
        self.batch = batch
        self.primaryWorkspace = Workspace(store: store, engine: engine, history: history, batch: batch)
    }

    func acquireWorkspace() -> Workspace {
        if !primaryClaimed {
            primaryClaimed = true
            return primaryWorkspace
        }
        return Workspace(store: store, engine: engine, history: history, batch: batch)
    }
}

private struct FocusedWorkspaceKey: FocusedValueKey {
    typealias Value = Workspace
}

private extension FocusedValues {
    var workspace: Workspace? {
        get { self[FocusedWorkspaceKey.self] }
        set { self[FocusedWorkspaceKey.self] = newValue }
    }
}

private struct WorkspaceWindowHost: View {
    let services: AppServices
    let showsControls: Bool
    @State private var workspace: Workspace

    init(services: AppServices, showsControls: Bool) {
        self.services = services
        self.showsControls = showsControls
        _workspace = State(initialValue: services.acquireWorkspace())
    }

    var body: some View {
        WorkspaceView(workspace: workspace, showsControls: showsControls)
            .environment(\.locale, workspace.locale)
            .focusedSceneValue(\.workspace, workspace)
            .frame(minWidth: 760, minHeight: 460)
            .task { workspace.start() }
            .onOpenURL { workspace.loadImage($0) }
    }
}

@main
struct UnlimitedSVGApp: App {
    @State private var services = AppServices()
    @State private var showsControls = true
    @FocusedValue(\.workspace) private var focusedWorkspace

    private var active: Workspace {
        focusedWorkspace ?? services.primaryWorkspace
    }

    var body: some Scene {
        WindowGroup("Unlimited SVG", id: "workspace") {
            WorkspaceWindowHost(services: services, showsControls: showsControls)
        }
        .defaultSize(width: 1_120, height: 700)
        .windowResizability(.contentMinSize)
        .windowStyle(.hiddenTitleBar)
        .windowBackgroundDragBehavior(.enabled)
        .commands {
            CommandGroup(replacing: .newItem) {
                Button(active.text("Open Image…"), action: active.openImage)
                    .keyboardShortcut("o")
                    .disabled(active.busy || active.readingImage)
                Button(active.text("Add Batch Files…")) {
                    active.batch.addFilesViaPanel()
                    active.showingBatch = true
                }
                .keyboardShortcut("o", modifiers: [.command, .shift])
                Button(active.text("Paste Image"), action: active.paste)
                    .keyboardShortcut("v")
                    .disabled(active.busy || active.readingImage)
            }
            CommandGroup(after: .saveItem) {
                Button(active.text("Export SVG…")) { active.exportAs(.svg) }
                    .keyboardShortcut("s")
                    .disabled(active.currentExportableSVG == nil || active.busy)
                Button(active.text("Export Vector PDF…")) { active.exportAs(.pdf) }
                    .disabled(active.currentExportableSVG == nil || active.busy)
                Button(active.text("Export PNG (2×)…")) { active.exportAs(.png2x) }
                    .disabled(active.currentExportableSVG == nil || active.busy)
                Divider()
                Button(active.text("Copy SVG Source")) { active.copyAs(.svg) }
                    .keyboardShortcut("c", modifiers: [.command, .shift])
                    .disabled(!active.canCopy)
                Button(active.text("Copy as React JSX")) { active.copyAs(.reactJSX) }
                    .disabled(!active.canCopy)
                Button(active.text("Copy as SwiftUI Shape")) { active.copyAs(.swiftUIShape) }
                    .disabled(!active.canCopy)
                Button(active.text("Copy as Data URI")) { active.copyAs(.dataURI) }
                    .disabled(!active.canCopy)
            }
            CommandMenu(active.text("Conversion")) {
                Button(active.text("Generate SVG"), action: active.generate)
                    .keyboardShortcut(.return, modifiers: .command)
                    .disabled(!active.canGenerate)
                Button(active.text("Continue SVG")) { active.continueGeneration() }
                    .keyboardShortcut(.return, modifiers: [.command, .shift])
                    .disabled(!active.canContinue)
                Button(active.text("Import Partial SVG & Continue…"), action: active.importPartialSVGAndContinue)
                    .disabled(active.busy || active.readingImage || active.image == nil)
                Button(active.text("Stop Generation"), action: active.stop)
                    .keyboardShortcut(.escape, modifiers: [])
                    .disabled(!active.busy || active.activity == .stopping)
                Divider()
                Button(active.text("Crop & Preprocess")) { active.isCropping.toggle() }
                    .disabled(active.image == nil || active.busy)
                Button(active.text("Unload Model from RAM"), action: active.unloadModelNow)
                    .disabled(active.working || active.diagnostics?.loadedModelID == nil)
            }
            CommandMenu(active.text("Canvas")) {
                Toggle(active.text("Show Floating Controls"), isOn: $showsControls)
                    .keyboardShortcut("t", modifiers: [.command, .option])
                Toggle(active.text("Show Inspector"), isOn: Binding(
                    get: { active.showingInspector },
                    set: { active.showingInspector = $0 }
                ))
                .keyboardShortcut("i", modifiers: [.command, .option])
                Toggle(active.text("Show Batch Queue"), isOn: Binding(
                    get: { active.showingBatch },
                    set: { active.showingBatch = $0 }
                ))
                .keyboardShortcut("b", modifiers: [.command, .option])
                Toggle(active.text("Show History"), isOn: Binding(
                    get: { active.showingHistory },
                    set: { active.showingHistory = $0 }
                ))
                .keyboardShortcut("h", modifiers: [.command, .option])
                Divider()
                Picker("Comparison Mode", selection: Binding(
                    get: { active.effectiveComparison },
                    set: active.selectComparison
                )) {
                    Text("Side by Side").tag(CanvasMode.sideBySide)
                    Text("Slider Comparison").tag(CanvasMode.slider).disabled(!active.canPreview)
                    Text("Independent Preview").tag(CanvasMode.preview)
                }
                .disabled(!active.canPreview && !active.showsSource)
                Button(active.text("View Source")) { active.showSource = true }
                    .keyboardShortcut("u", modifiers: .command)
                    .disabled(!active.canCopy || active.showsSource)
                Button(active.text("SVG Preview")) { active.showSource = false }
                    .disabled(!active.canPreview || !active.showsSource)
                Toggle(active.text("Wireframe Outline"), isOn: Binding(
                    get: { active.wireframe },
                    set: { active.wireframe = $0 }
                ))
                .keyboardShortcut("w", modifiers: [.command, .shift])
                .disabled(!active.canPreview || active.showsSource)
                Toggle(active.text("Difference Heatmap"), isOn: Binding(
                    get: { active.showHeatmap },
                    set: { active.showHeatmap = $0 }
                ))
                .disabled(active.visualEvaluation?.heatmapPNGData == nil || active.showsSource)
                Divider()
                Button(active.text("Fit to Window"), action: active.fitCanvas)
                    .keyboardShortcut("0")
                    .disabled(active.image == nil)
                Button(active.text("Zoom In")) { active.setCanvasZoom(active.zoom * 1.25) }
                    .keyboardShortcut("+")
                    .disabled(active.image == nil || active.zoom >= 16)
                Button(active.text("Zoom Out")) { active.setCanvasZoom(active.zoom / 1.25) }
                    .keyboardShortcut("-")
                    .disabled(active.image == nil || active.zoom <= 0.25)
                Toggle(active.text("Transparency Grid"), isOn: Binding(
                    get: { active.checkerboard },
                    set: { active.checkerboard = $0 }
                ))
                .disabled(active.image == nil)
            }
        }
        Settings {
            SettingsView(workspace: active)
                .environment(\.locale, active.locale)
        }
    }
}
