import SwiftUI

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

struct CanvasSVG {
    let source: String
    let aspect: CGFloat

    @MainActor init(source: String) {
        self.source = source
        aspect = SVGPreview.aspectRatio(of: source)
    }
}

struct ImageComparisonView: View {
    @Bindable var workspace: Workspace
    let image: InputImage
    let compact: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @GestureState private var drag: CGSize = .zero
    @GestureState private var magnification: CGFloat = 1

    var body: some View {
        let mode = workspace.effectiveComparison
        let hasResult = workspace.hasResultRegion
        let showsSource = workspace.showsSource
        let result = workspace.preview ?? workspace.previousPreview
        let showsOriginal = !hasResult || mode != .preview
        let compares = hasResult && mode == .slider
        let zoom = min(4, max(0.25, workspace.zoom * magnification))

        GeometryReader { geometry in
            let layout = CanvasGeometry(
                size: geometry.size, gap: compact ? 24 : 38,
                mode: hasResult ? mode : nil,
                originalAspect: CGFloat(image.pixelWidth) / CGFloat(image.pixelHeight),
                resultAspect: showsSource ? nil : result?.aspect
            )
            let pan = layout.panning(workspace.canvasPan, by: drag, at: zoom)
            let reveal = layout.revealBounds(at: zoom, pan: pan)
            let splitX = reveal.isNull ? layout.original.midX : reveal.minX + reveal.width * workspace.comparisonSplit
            let labelY = layout.labelPosition(showsOriginal: showsOriginal, showsSource: showsSource, zoom: zoom, pan: pan)

            ZStack(alignment: .topLeading) {
                if showsOriginal {
                    ArtworkViewport(region: layout.original, fit: layout.originalFit, zoom: zoom, pan: pan) {
                        Image(image.preview, scale: 1, label: Text("Original Image"))
                            .resizable()
                            .interpolation(.high)
                            .background {
                                if workspace.checkerboard && image.preview.hasTransparency {
                                    RasterTransparencyGrid()
                                } else if compares {
                                    Color(nsColor: .windowBackgroundColor)
                                }
                            }
                    }
                    .transition(.opacity)
                }

                if let result, !showsSource {
                    ArtworkViewport(region: layout.result, fit: layout.resultFit, zoom: zoom, pan: pan,
                                    revealFrom: compares ? splitX : nil) {
                        SVGPreview(svg: result.source, checkerboard: workspace.checkerboard)
                            .accessibilityRepresentation {
                                Image(systemName: "point.topleft.down.to.point.bottomright.curvepath")
                                    .accessibilityLabel(Text("SVG Preview"))
                            }
                    }
                    .transition(.opacity)
                }

                if showsSource {
                    CanvasSource(workspace: workspace)
                        .clipShape(.rect(cornerRadius: 10))
                        .frame(width: layout.source.width, height: layout.source.height)
                        .position(x: layout.source.midX, y: layout.source.midY)
                        .transition(.opacity)
                }

                if showsOriginal {
                    navigation(in: layout.original, layout: layout, zoom: zoom)
                }
                if !compares, !showsSource, result != nil {
                    navigation(in: layout.result, layout: layout, zoom: zoom)
                }

                if compares, result != nil, !reveal.isNull, reveal.width > 0 {
                    ComparisonHandle(fraction: $workspace.comparisonSplit, bounds: reveal)
                        .position(x: splitX, y: reveal.midY)
                        .transition(.opacity)
                }

                artworkLabels(layout: layout, y: labelY, showsOriginal: showsOriginal, compares: compares,
                              showsSource: showsSource, hasPreview: result != nil)

                if workspace.canCopy || showsSource || result != nil {
                    ResultActions(workspace: workspace, compact: compact)
                        .frame(width: layout.result.width, alignment: mode == .sideBySide ? .center : .trailing)
                        .position(x: layout.result.midX, y: 18)
                        .transition(.opacity)
                }
            }
            .coordinateSpace(.named("artwork"))
        }
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.24), value: hasResult)
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.22), value: mode)
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.16), value: showsSource)
    }

    private func navigation(in region: CGRect, layout: CanvasGeometry, zoom: CGFloat) -> some View {
        Color.clear
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 4)
                .updating($drag) { value, translation, _ in translation = value.translation }
                .onEnded { value in
                    workspace.canvasPan = layout.panning(workspace.canvasPan, by: value.translation, at: zoom)
                },
                isEnabled: zoom > 1
            )
            .simultaneousGesture(MagnifyGesture()
                .updating($magnification) { value, scale, _ in scale = value.magnification }
                .onEnded { value in
                    workspace.setCanvasZoom(workspace.zoom * value.magnification)
                    workspace.canvasPan = layout.panning(workspace.canvasPan, at: workspace.zoom)
                }
            )
            .frame(width: region.width, height: region.height)
            .position(x: region.midX, y: region.midY)
            .accessibilityHidden(true)
    }

    @ViewBuilder
    private func artworkLabels(layout: CanvasGeometry, y: CGFloat, showsOriginal: Bool, compares: Bool,
                               showsSource: Bool, hasPreview: Bool) -> some View {
        let resultTitle: LocalizedStringKey = if showsSource { "SVG Source" }
            else if workspace.previousPreview != nil { "Previous SVG" }
            else { "SVG" }

        if compares && hasPreview {
            HStack(spacing: 16) {
                Text("Original Image")
                Image(systemName: "arrow.left.and.right")
                    .font(.system(size: 9))
                    .foregroundStyle(.tertiary)
                    .accessibilityHidden(true)
                Text(resultTitle)
            }
            .modifier(ArtworkLabel())
            .frame(width: layout.original.width)
            .position(x: layout.original.midX, y: y)
        } else {
            if showsOriginal {
                HStack(spacing: 7) {
                    Text("Original Image")
                        .fontWeight(.medium)
                        .fixedSize()
                    Text(verbatim: image.fileName)
                        .truncationMode(.middle)
                        .help(image.fileName)
                    Text("\(image.pixelWidth, format: .number.grouping(.never)) × \(image.pixelHeight, format: .number.grouping(.never)) px")
                        .monospacedDigit()
                        .fixedSize()
                }
                .modifier(ArtworkLabel())
                .frame(width: layout.original.width)
                .position(x: layout.original.midX, y: y)
            }

            if hasPreview || showsSource {
                Text(resultTitle)
                    .fontWeight(.medium)
                    .modifier(ArtworkLabel())
                    .frame(width: layout.result.width)
                    .position(x: layout.result.midX, y: y)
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

    init(size: CGSize, gap: CGFloat, mode: CanvasMode?, originalAspect: CGFloat, resultAspect: CGFloat?) {
        let top: CGFloat = mode == nil ? 8 : 44
        let region = CGRect(x: 0, y: top, width: max(1, size.width), height: max(1, size.height - top - 30))
        if mode == .sideBySide {
            let width = max(1, (region.width - gap) / 2)
            original = CGRect(x: region.minX, y: top, width: width, height: region.height)
            result = CGRect(x: region.maxX - width, y: top, width: width, height: region.height)
        } else {
            original = region
            result = region
        }

        if mode == .sideBySide {
            let height = min(result.height, max(280, result.width * 1.15))
            source = CGRect(x: result.minX, y: result.midY - height / 2, width: result.width, height: height)
        } else {
            source = result
        }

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

    func labelPosition(showsOriginal: Bool, showsSource: Bool, zoom: CGFloat, pan: CGPoint) -> CGFloat {
        let artHeight = max(showsOriginal ? originalFit.height : 0, resultFit.height)
        let artBottom = original.midY + original.height * pan.y + artHeight * zoom / 2
        let bottom = showsSource ? max(source.maxY, artBottom) : artBottom
        return min(original.maxY, bottom) + 15
    }

    func panning(_ current: CGPoint, by translation: CGSize = .zero, at zoom: CGFloat) -> CGPoint {
        let limitX = max(0, (extent.width * zoom - original.width) / (2 * original.width))
        let limitY = max(0, (extent.height * zoom - original.height) / (2 * original.height))
        let x = min(limitX, max(-limitX, current.x)) + translation.width / original.width
        let y = min(limitY, max(-limitY, current.y)) + translation.height / original.height
        return CGPoint(x: min(limitX, max(-limitX, x)), y: min(limitY, max(-limitY, y)))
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

    private static func fit(aspect: CGFloat, in bounds: CGSize) -> CGSize {
        let width = min(bounds.width, bounds.height * aspect)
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
        Rectangle()
            .fill(.white)
            .frame(width: 1, height: bounds.height)
            .background {
                Rectangle().fill(.black.opacity(0.55)).frame(width: 3)
            }
            .frame(width: 34, height: max(34, bounds.height))
            .overlay {
                Image(systemName: "arrow.left.and.right")
                    .font(.system(size: 12, weight: .semibold))
                    .frame(width: 24)
                    .modifier(GlassIsland(height: 32))
            }
            .contentShape(Rectangle())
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

private struct CanvasSource: View {
    let workspace: Workspace

    var body: some View {
        SVGSourceView(source: workspace.exportable ?? workspace.raw, streaming: workspace.busy,
                      accessibilityTitle: workspace.text("SVG Source"))
    }
}

private struct ArtworkLabel: ViewModifier {
    func body(content: Content) -> some View {
        content
            .font(.caption)
            .foregroundStyle(.secondary)
            .lineLimit(1)
            .padding(.horizontal, 4)
            .accessibilityElement(children: .combine)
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
