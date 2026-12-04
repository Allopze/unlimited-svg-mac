import AppKit
import SwiftUI
import UniformTypeIdentifiers
import UnlimitedSVGCore

enum CanvasMode: String, CaseIterable, Identifiable {
    case sideBySide, slider, preview

    var id: Self { self }

    var title: LocalizedStringKey {
        switch self {
        case .sideBySide: "Side by Side"
        case .slider: "Slider Comparison"
        case .preview: "Independent Preview"
        }
    }

    var symbol: String {
        switch self {
        case .sideBySide: "rectangle.split.2x1"
        case .slider: "rectangle.lefthalf.inset.filled"
        case .preview: "rectangle"
        }
    }
}

struct SVGTransferable: Transferable {
    let filename: String
    let svgData: Data

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(exportedContentType: .svg) { item in
            let safeName = item.filename.isEmpty ? "UnlimitedSVG" : item.filename
            let url = FileManager.default.temporaryDirectory
                .appending(path: "\(safeName)-\(UUID().uuidString.prefix(6)).svg")
            try item.svgData.write(to: url, options: .atomic)
            return SentTransferredFile(url)
        }
        DataRepresentation(exportedContentType: .svg) { item in
            item.svgData
        }
    }
}

struct CanvasSVG {
    let source: String
    let aspect: CGFloat

    @MainActor init(source: String) {
        self.source = source
        aspect = SVGPreview.aspectRatio(of: source)
    }

    func comparisonCrop(for image: InputImage) -> CGRect? {
        let inputAspect = CGFloat(image.pixelWidth) / CGFloat(image.pixelHeight)
        let squareError = abs(aspect - 1)
        // Generated SVGs can use the square model canvas or the input image's aspect ratio.
        guard squareError <= 0.025, squareError < abs(aspect / inputAspect - 1) else { return nil }
        return InferenceEngine.normalizedInputBounds(pixelWidth: image.pixelWidth, pixelHeight: image.pixelHeight)
    }
}

struct ImageComparisonView: View {
    @Bindable var workspace: Workspace
    let image: InputImage
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @GestureState private var drag: CGSize = .zero
    @GestureState private var magnification: MagnifyGesture.Value?
    @State private var selectionStart: CGPoint?
    @State private var selectionCurrent: CGPoint?
    @State private var selectedNormalizedRect: CGRect?

    var body: some View {
        let comparing = workspace.comparingSnapshot.flatMap { snap in
            (snap.sanitizedSVG ?? SVGDocument(raw: snap.rawSVG).preview).map { (snap, CanvasSVG(source: $0)) }
        }
        let mode = workspace.effectiveComparison
        let hasResult = workspace.hasResultRegion
        let showsSource = workspace.showsSource && !workspace.isPeekingOriginal
        let result = workspace.preview ?? workspace.previousPreview
        let showsOriginal = workspace.isPeekingOriginal || !hasResult || mode != .preview || comparing != nil
        let compares = !workspace.isPeekingOriginal && hasResult && mode == .slider
        let zoom = min(16, max(0.25, workspace.zoom * (magnification?.magnification ?? 1)))
        let heatmapData = workspace.showHeatmap ? workspace.visualEvaluation?.heatmapPNGData : nil

        GeometryReader { geometry in
            let layout = CanvasGeometry(
                size: geometry.size,
                mode: workspace.isPeekingOriginal ? nil : (hasResult ? mode : nil),
                originalAspect: comparing?.1.aspect ?? (CGFloat(image.pixelWidth) / CGFloat(image.pixelHeight)),
                resultAspect: showsSource ? nil : result?.aspect
            )
            let anchoredPan = magnification.map {
                layout.magnifiedPan(workspace.canvasPan, from: workspace.zoom, to: zoom, anchor: $0.startLocation)
            } ?? workspace.canvasPan
            let pan = layout.panning(anchoredPan, by: drag, at: zoom)
            let reveal = layout.revealBounds(at: zoom, pan: pan)
            let splitX = reveal.isNull ? layout.original.midX : reveal.minX + reveal.width * workspace.comparisonSplit

            ZStack(alignment: .topLeading) {
                if showsOriginal {
                    if let (snap, snapSVG) = comparing, !workspace.isPeekingOriginal {
                        SVGPreview(
                            svg: snapSVG.source,
                            background: workspace.canvasBackground,
                            crop: compares ? snapSVG.comparisonCrop(for: image) : nil,
                            viewportSize: layout.original.size,
                            fitSize: layout.originalFit,
                            zoom: zoom,
                            pan: pan,
                            wireframe: workspace.wireframe
                        )
                        .frame(width: layout.original.width, height: layout.original.height)
                        .position(x: layout.original.midX, y: layout.original.midY)
                        .allowsHitTesting(false)
                        .overlay(alignment: .topLeading) {
                            snapshotBanner(snap)
                                .padding(.top, 60)
                                .padding(.leading, 14)
                        }
                        .transition(.opacity)
                    } else {
                        ArtworkViewport(region: layout.original, fit: layout.originalFit, zoom: zoom, pan: pan) {
                            Image(image.preview, scale: 1, label: Text("Original Image"))
                                .resizable()
                                .interpolation(.high)
                                .background {
                                    rasterBackground(compares: compares)
                                }
                        }
                        .transition(.opacity)
                    }
                }

                if let result, !showsSource, !workspace.isPeekingOriginal {
                    let visibleWidth = max(0, layout.result.maxX - (compares ? splitX : layout.result.minX))
                    SVGPreview(
                        svg: result.source,
                        background: workspace.canvasBackground,
                        crop: compares ? result.comparisonCrop(for: image) : nil,
                        viewportSize: layout.result.size,
                        fitSize: layout.resultFit,
                        zoom: zoom,
                        pan: pan,
                        wireframe: workspace.wireframe,
                        heatmapPNG: heatmapData,
                        heatmapOpacity: workspace.heatmapOpacity
                    )
                    .frame(width: layout.result.width, height: layout.result.height)
                    .frame(width: visibleWidth, height: layout.result.height, alignment: .trailing)
                    .clipped()
                    .position(x: layout.result.maxX - visibleWidth / 2, y: layout.result.midY)
                    .allowsHitTesting(false)
                    .accessibilityRepresentation {
                        Image(systemName: "point.topleft.down.to.point.bottomright.curvepath")
                            .accessibilityLabel(Text("SVG Preview"))
                    }
                    .transition(.opacity)
                }

                if showsOriginal || (!showsSource && result != nil) {
                    navigation(layout: layout)
                }

                if workspace.isSelectingRefineRegion, !showsSource {
                    manualRefineOverlay(layout: layout, zoom: zoom, pan: pan)
                }

                if showsSource {
                    CanvasSource(workspace: workspace)
                        .clipShape(.rect(cornerRadius: 10))
                        .frame(width: layout.source.width, height: layout.source.height)
                        .contentShape(.rect(cornerRadius: 10))
                        .position(x: layout.source.midX, y: layout.source.midY)
                        .transition(.opacity)
                }

                if compares, result != nil, !reveal.isNull, reveal.width > 0 {
                    ComparisonHandle(fraction: $workspace.comparisonSplit, bounds: reveal)
                        .position(x: splitX, y: reveal.midY)
                        .transition(.opacity)
                }

                if workspace.isPeekingOriginal {
                    Text("Original Image")
                        .font(.caption.weight(.medium))
                        .padding(.horizontal, 10)
                        .modifier(GlassIsland(height: 26))
                        .position(x: geometry.size.width / 2, y: 74)
                        .allowsHitTesting(false)
                }
            }
            .coordinateSpace(.named("artwork"))
            .onChange(of: workspace.zoom) {
                workspace.canvasPan = layout.panning(workspace.canvasPan, at: workspace.zoom)
            }
            .onChange(of: workspace.isSelectingRefineRegion) { _, active in
                if !active {
                    selectionStart = nil
                    selectionCurrent = nil
                    selectedNormalizedRect = nil
                }
            }
        }
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.24), value: hasResult)
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.22), value: mode)
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.16), value: showsSource)
    }

    @ViewBuilder
    private func rasterBackground(compares: Bool) -> some View {
        switch workspace.canvasBackground {
        case .checkerboard:
            if image.preview.hasTransparency {
                RasterTransparencyGrid()
            } else if compares {
                Color(nsColor: .windowBackgroundColor)
            }
        default:
            if image.preview.hasTransparency || compares {
                workspace.canvasBackground.swiftUIColor
            }
        }
    }

    private func snapshotBanner(_ snapshot: ConversionSnapshot) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "clock.arrow.circlepath")
                .foregroundStyle(.secondary)
            Text(verbatim: "\(snapshot.modelID.uppercased()) · \(snapshot.mode.capitalized)")
                .font(.caption.weight(.medium))
            if let sim = snapshot.similarity {
                Text(sim, format: .percent.precision(.fractionLength(1)))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            Button("Exit", systemImage: "xmark") {
                workspace.comparingSnapshot = nil
            }
            .labelStyle(.iconOnly)
            .buttonStyle(.borderless)
            .controlSize(.small)
        }
        .padding(.horizontal, 8)
        .modifier(GlassIsland(height: 28))
    }

    private func manualRefineOverlay(layout: CanvasGeometry, zoom: CGFloat, pan: CGPoint) -> some View {
        let artworkRect = layout.artworkFrame(region: layout.original, fit: layout.originalFit, zoom: zoom, pan: pan)
        return ZStack(alignment: .topLeading) {
            Color.black.opacity(0.18)
                .contentShape(Rectangle())
                .gesture(
                    DragGesture(minimumDistance: 4, coordinateSpace: .named("artwork"))
                        .onChanged { value in
                            if selectionStart == nil {
                                selectionStart = value.startLocation
                            }
                            selectionCurrent = value.location
                        }
                        .onEnded { value in
                            let start = selectionStart ?? value.startLocation
                            let end = value.location
                            let rect = CGRect(
                                x: min(start.x, end.x),
                                y: min(start.y, end.y),
                                width: abs(end.x - start.x),
                                height: abs(end.y - start.y)
                            ).intersection(artworkRect)
                            selectionStart = nil
                            selectionCurrent = nil
                            guard rect.width >= 12, rect.height >= 12, artworkRect.width > 0, artworkRect.height > 0 else {
                                selectedNormalizedRect = nil
                                return
                            }
                            selectedNormalizedRect = CGRect(
                                x: (rect.minX - artworkRect.minX) / artworkRect.width,
                                y: (rect.minY - artworkRect.minY) / artworkRect.height,
                                width: rect.width / artworkRect.width,
                                height: rect.height / artworkRect.height
                            )
                        }
                )

            if let start = selectionStart, let current = selectionCurrent {
                let rect = CGRect(
                    x: min(start.x, current.x),
                    y: min(start.y, current.y),
                    width: abs(current.x - start.x),
                    height: abs(current.y - start.y)
                )
                Rectangle()
                    .strokeBorder(Color.accentColor, style: StrokeStyle(lineWidth: 2, dash: [6, 4]))
                    .background(Color.accentColor.opacity(0.14))
                    .frame(width: rect.width, height: rect.height)
                    .position(x: rect.midX, y: rect.midY)
                    .allowsHitTesting(false)
            } else if let norm = selectedNormalizedRect {
                let rect = CGRect(
                    x: artworkRect.minX + norm.minX * artworkRect.width,
                    y: artworkRect.minY + norm.minY * artworkRect.height,
                    width: norm.width * artworkRect.width,
                    height: norm.height * artworkRect.height
                )
                Rectangle()
                    .strokeBorder(Color.accentColor, lineWidth: 2)
                    .background(Color.accentColor.opacity(0.14))
                    .frame(width: rect.width, height: rect.height)
                    .position(x: rect.midX, y: rect.midY)
                    .allowsHitTesting(false)
            }

            HStack(spacing: 8) {
                Text(selectedNormalizedRect == nil ? "Drag over an area on the image to refine" : "Region selected")
                    .font(.caption.weight(.medium))
                if let norm = selectedNormalizedRect {
                    Button("Refine Region") {
                        workspace.refineManualRegion(norm)
                        selectedNormalizedRect = nil
                    }
                    .buttonStyle(.glassProminent)
                    .controlSize(.small)
                }
                Button("Cancel") {
                    workspace.isSelectingRefineRegion = false
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
            .padding(.horizontal, 10)
            .modifier(GlassIsland(height: 32))
            .frame(maxWidth: .infinity, alignment: .center)
            .padding(.top, 64)
        }
    }

    private func navigation(layout: CanvasGeometry) -> some View {
        CanvasScrollSurface(
            onScroll: { translation in
                guard workspace.zoom > 1 else { return }
                let pan = layout.panning(workspace.canvasPan, by: translation, at: workspace.zoom)
                if pan != workspace.canvasPan { workspace.canvasPan = pan }
            },
            onMagnifyScroll: { factor, anchor in
                let previousZoom = workspace.zoom
                let previousPan = workspace.canvasPan
                workspace.setCanvasZoom(previousZoom * factor)
                workspace.canvasPan = layout.magnifiedPan(
                    previousPan, from: previousZoom, to: workspace.zoom, anchor: anchor
                )
            }
        )
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .contentShape(Rectangle())
        .gesture(
            DragGesture(minimumDistance: 4)
                .updating($drag) { value, translation, _ in translation = value.translation }
                .onEnded { value in
                    workspace.canvasPan = layout.panning(workspace.canvasPan, by: value.translation, at: workspace.zoom)
                },
            isEnabled: workspace.zoom > 1 && !workspace.isSelectingRefineRegion
        )
        .simultaneousGesture(
            MagnifyGesture()
                .updating($magnification) { value, state, _ in state = value }
                .onEnded { value in
                    let previousZoom = workspace.zoom
                    let previousPan = workspace.canvasPan
                    workspace.setCanvasZoom(workspace.zoom * value.magnification)
                    workspace.canvasPan = layout.magnifiedPan(
                        previousPan, from: previousZoom, to: workspace.zoom, anchor: value.startLocation
                    )
                }
        )
        .accessibilityHidden(true)
    }
}

private struct CanvasScrollSurface: NSViewRepresentable {
    let onScroll: (CGSize) -> Void
    let onMagnifyScroll: (CGFloat, CGPoint) -> Void

    func makeNSView(context: Context) -> EventView { EventView() }

    func updateNSView(_ view: EventView, context: Context) {
        view.onScroll = onScroll
        view.onMagnifyScroll = onMagnifyScroll
    }

    final class EventView: NSView {
        var onScroll: ((CGSize) -> Void)?
        var onMagnifyScroll: ((CGFloat, CGPoint) -> Void)?

        override func scrollWheel(with event: NSEvent) {
            if event.modifierFlags.contains(.command) {
                let delta = event.hasPreciseScrollingDeltas ? event.scrollingDeltaY : event.scrollingDeltaY * 12
                guard delta != 0 else { return }
                let factor = max(0.75, min(1.35, 1 + delta * 0.008))
                let local = convert(event.locationInWindow, from: nil)
                let flipped = CGPoint(x: local.x, y: bounds.height - local.y)
                onMagnifyScroll?(factor, flipped)
                return
            }

            if event.hasPreciseScrollingDeltas {
                onScroll?(CGSize(width: event.scrollingDeltaX, height: event.scrollingDeltaY))
            } else {
                onScroll?(CGSize(width: event.scrollingDeltaX * 12, height: event.scrollingDeltaY * 12))
            }
        }
    }
}

private struct CanvasGeometry {
    let original: CGRect
    let result: CGRect
    let source: CGRect
    let originalFit: CGSize
    let resultFit: CGSize
    private let extent: CGSize

    init(size: CGSize, mode: CanvasMode?, originalAspect: CGFloat, resultAspect: CGFloat?) {
        let viewport = CGRect(origin: .zero, size: CGSize(width: max(2, size.width), height: max(1, size.height)))
        if mode == .sideBySide {
            original = CGRect(x: 0, y: 0, width: viewport.midX, height: viewport.height)
            result = original.offsetBy(dx: viewport.midX, dy: 0)
        } else {
            original = viewport
            result = viewport
        }
        source = result.insetBy(dx: result.width * 0.06, dy: result.height * 0.16)
            .offsetBy(dx: 0, dy: result.height * 0.04)

        originalFit = Self.fit(aspect: originalAspect, in: original.size)
        if mode == .slider {
            resultFit = originalFit
        } else if let resultAspect {
            resultFit = Self.fit(aspect: resultAspect, in: result.size)
        } else {
            resultFit = .zero
        }

        extent = CGSize(width: mode == .preview ? resultFit.width : max(originalFit.width, resultFit.width),
                        height: mode == .preview ? resultFit.height : max(originalFit.height, resultFit.height))
    }

    func artworkFrame(region: CGRect, fit: CGSize, zoom: CGFloat, pan: CGPoint) -> CGRect {
        let w = fit.width * zoom
        let h = fit.height * zoom
        return CGRect(
            x: region.midX + region.width * pan.x - w / 2,
            y: region.midY + region.height * pan.y - h / 2,
            width: w,
            height: h
        )
    }

    func panning(_ current: CGPoint, by translation: CGSize = .zero, at zoom: CGFloat) -> CGPoint {
        guard zoom > 1 else { return .zero }
        // A narrow or short image can still be dragged to either viewport edge.
        let limitX = abs(extent.width * zoom / original.width - 1) / 2
        let limitY = abs(extent.height * zoom / original.height - 1) / 2
        let x = min(limitX, max(-limitX, current.x)) + translation.width / original.width
        let y = min(limitY, max(-limitY, current.y)) + translation.height / original.height
        return CGPoint(x: min(limitX, max(-limitX, x)), y: min(limitY, max(-limitY, y)))
    }

    func magnifiedPan(_ current: CGPoint, from initialZoom: CGFloat, to zoom: CGFloat, anchor: CGPoint) -> CGPoint {
        let region = anchor.x < original.maxX ? original : result
        let x = (anchor.x - region.midX) / region.width
        let y = (anchor.y - region.midY) / region.height
        let scale = zoom / initialZoom
        let pan = panning(current, at: initialZoom)
        return panning(CGPoint(x: x + (pan.x - x) * scale, y: y + (pan.y - y) * scale), at: zoom)
    }

    func revealBounds(at zoom: CGFloat, pan: CGPoint) -> CGRect {
        let width = originalFit.width * zoom
        let height = originalFit.height * zoom
        return original.intersection(CGRect(
            x: original.midX + original.width * pan.x - width / 2,
            y: original.midY + original.height * pan.y - height / 2,
            width: width, height: height
        ))
    }

    private static func fit(aspect: CGFloat, in viewport: CGSize) -> CGSize {
        // Fit artwork with breathing room inside the full viewport. Zoom still clips at the viewport edges.
        let width = min(viewport.width * 0.86, viewport.height * 0.82 * aspect)
        return CGSize(width: max(1, width), height: max(1, width / aspect))
    }
}

private struct ArtworkViewport<Content: View>: View {
    let region: CGRect
    let fit: CGSize
    let zoom: CGFloat
    let pan: CGPoint
    var revealFrom: CGFloat? = nil
    @ViewBuilder var content: Content

    var body: some View {
        let visibleWidth = max(0, region.maxX - (revealFrom ?? region.minX))
        content
            .frame(width: fit.width * zoom, height: fit.height * zoom)
            .offset(x: region.width * pan.x, y: region.height * pan.y)
            .frame(width: region.width, height: region.height)
            .frame(width: visibleWidth, height: region.height, alignment: .trailing)
            .clipped()
            .position(x: region.maxX - visibleWidth / 2, y: region.midY)
            .allowsHitTesting(false)
    }
}

private struct ComparisonHandle: View {
    @Binding var fraction: Double
    let bounds: CGRect

    var body: some View {
        ZStack {
            Rectangle()
                .fill(.white)
                .frame(width: 1, height: bounds.height)
                .background {
                    Rectangle().fill(.black.opacity(0.55)).frame(width: 3)
                }
                .allowsHitTesting(false)
                .accessibilityHidden(true)

            Image(systemName: "arrow.left.and.right")
                .font(.system(size: 12, weight: .semibold))
                .frame(width: 24)
                .modifier(GlassIsland(height: 32))
                .gesture(DragGesture(minimumDistance: 0, coordinateSpace: .named("artwork"))
                    .onChanged { fraction = min(1, max(0, ($0.location.x - bounds.minX) / bounds.width)) })
                .focusable()
                .onMoveCommand { direction in
                    switch direction {
                    case .left: fraction = max(0, fraction - 0.05)
                    case .right: fraction = min(1, fraction + 0.05)
                    default: break
                    }
                }
                .accessibilityRepresentation {
                    Slider(value: $fraction, in: 0...1, step: 0.05) {
                        Text("Comparison Split")
                    }
                    .accessibilityValue(Text(fraction, format: .percent.precision(.fractionLength(0))))
                }
        }
    }
}

private struct CanvasSource: View {
    let workspace: Workspace

    var body: some View {
        VStack(spacing: 0) {
            if !workspace.busy {
                HStack(spacing: 8) {
                    if workspace.sourceEditError {
                        Label("Invalid XML — keeping last valid preview", systemImage: "exclamationmark.triangle")
                            .font(.caption)
                            .foregroundStyle(.orange)
                    } else if workspace.hasEditedSource {
                        Label("Edited", systemImage: "pencil")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else {
                        Text("SVG Source")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    if workspace.hasEditedSource, workspace.exportable != nil {
                        Button("Format") {
                            if let formatted = workspace.exportable {
                                workspace.applySourceEdit(formatted)
                                workspace.hasEditedSource = false
                            }
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.mini)
                    }
                    if workspace.canContinue {
                        Button("Continue from Here", systemImage: "play.fill") {
                            workspace.continueGeneration(fromEditedSource: true)
                        }
                        .buttonStyle(.glassProminent)
                        .controlSize(.mini)
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(.bar)
                Divider()
            }

            SVGSourceView(
                source: workspace.currentSourceForView,
                streaming: workspace.busy,
                editable: !workspace.busy,
                accessibilityTitle: workspace.text("SVG Source"),
                onEdit: { edited in
                    workspace.applySourceEdit(edited)
                }
            )
        }
    }
}

private struct RasterTransparencyGrid: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var contrast
    private static let light = tile(.black, alpha: 0.095)
    private static let dark = tile(.white, alpha: 0.095)
    private static let lightContrast = tile(.black, alpha: 0.20)
    private static let darkContrast = tile(.white, alpha: 0.20)

    var body: some View {
        let tile = if colorScheme == .dark {
            contrast == .increased ? Self.darkContrast : Self.dark
        } else {
            contrast == .increased ? Self.lightContrast : Self.light
        }
        Rectangle()
            .fill(ImagePaint(image: Image(nsImage: tile)))
            .background(Color(nsColor: .windowBackgroundColor))
    }

    private static func tile(_ ink: NSColor, alpha: CGFloat) -> NSImage {
        NSImage(size: NSSize(width: 16, height: 16), flipped: true) { _ in
            ink.withAlphaComponent(alpha).setFill()
            NSRect(x: 8, y: 0, width: 8, height: 8).fill()
            NSRect(x: 0, y: 8, width: 8, height: 8).fill()
            return true
        }
    }
}

private extension CGImage {
    var hasTransparency: Bool {
        switch alphaInfo {
        case .alphaOnly, .first, .last, .premultipliedFirst, .premultipliedLast: true
        default: false
        }
    }
}
