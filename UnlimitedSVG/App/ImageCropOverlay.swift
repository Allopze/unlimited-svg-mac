import AppKit
import CoreGraphics
import SwiftUI
import UnlimitedSVGCore

enum CropAspectPreset: String, CaseIterable, Identifiable {
    case free
    case square
    case fourThree
    case sixteenNine

    var id: Self { self }

    var ratio: CGFloat? {
        switch self {
        case .free: nil
        case .square: 1
        case .fourThree: 4.0 / 3.0
        case .sixteenNine: 16.0 / 9.0
        }
    }
}

@MainActor
struct ImageCropOverlay: View {
    let image: CGImage
    let pixelWidth: Int
    let pixelHeight: Int
    @Binding var options: ImagePreprocessOptions
    let isProcessing: Bool
    let errorMessage: String?
    let onApply: () -> Void
    let onRemoveBackground: () -> Void
    let onReset: () -> Void
    let onCancel: () -> Void

    @State private var aspectPreset: CropAspectPreset = .free
    @State private var customRGB: (r: UInt8, g: UInt8, b: UInt8) = (255, 255, 255)
    @State private var activeDrag: ActiveDrag?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    init(
        image: CGImage,
        pixelWidth: Int,
        pixelHeight: Int,
        options: Binding<ImagePreprocessOptions>,
        isProcessing: Bool,
        errorMessage: String?,
        onApply: @escaping () -> Void,
        onRemoveBackground: @escaping () -> Void,
        onReset: @escaping () -> Void,
        onCancel: @escaping () -> Void
    ) {
        self.image = image
        self.pixelWidth = pixelWidth
        self.pixelHeight = pixelHeight
        self._options = options
        self.isProcessing = isProcessing
        self.errorMessage = errorMessage
        self.onApply = onApply
        self.onRemoveBackground = onRemoveBackground
        self.onReset = onReset
        self.onCancel = onCancel
    }

    var body: some View {
        ZStack {
            Color.black.opacity(0.68)
                .ignoresSafeArea()

            VStack(spacing: 12) {
                cropCanvas
                    .frame(maxWidth: .infinity, maxHeight: .infinity)

                bottomControls
            }
            .padding(.horizontal, 16)
            .padding(.top, 20)
            .padding(.bottom, 14)
        }
    }

    // MARK: - Interactive Crop Canvas

    private var cropCanvas: some View {
        GeometryReader { geometry in
            let turns = normalizedQuarterTurns
            let swapsAxes = turns % 2 == 1
            let baseW = CGFloat(max(1, pixelWidth > 0 ? pixelWidth : image.width))
            let baseH = CGFloat(max(1, pixelHeight > 0 ? pixelHeight : image.height))
            let sourceAspect = baseW / baseH
            let displayAspect = swapsAxes ? (1.0 / sourceAspect) : sourceAspect

            let fitted = Self.fit(aspect: displayAspect, inside: CGSize(
                width: max(40, geometry.size.width - 40),
                height: max(40, geometry.size.height - 24)
            ))

            let sourceCrop = Self.clampedUnitRect(options.normalizedCrop ?? Self.fullUnitRect)
            let displayCrop = Self.displayRect(
                fromSource: sourceCrop,
                turns: turns,
                flipH: options.flipHorizontal,
                flipV: options.flipVertical
            )

            let cropFrame = CGRect(
                x: displayCrop.minX * fitted.width,
                y: displayCrop.minY * fitted.height,
                width: displayCrop.width * fitted.width,
                height: displayCrop.height * fitted.height
            )

            ZStack(alignment: .topLeading) {
                canvasBackground
                    .frame(width: fitted.width, height: fitted.height)

                transformedImage(
                    fittedSize: fitted,
                    turns: turns,
                    swapsAxes: swapsAxes
                )
                .frame(width: fitted.width, height: fitted.height)
                .clipped()
                .allowsHitTesting(false)

                // Darkened mask outside the active crop rectangle.
                CropOutsideMaskShape(cutout: cropFrame)
                    .fill(Color.black.opacity(0.56), style: FillStyle(eoFill: true))
                    .frame(width: fitted.width, height: fitted.height)
                    .allowsHitTesting(false)

                // Draggable interior pan target.
                Rectangle()
                    .fill(Color.clear)
                    .frame(width: max(12, cropFrame.width), height: max(12, cropFrame.height))
                    .contentShape(Rectangle())
                    .position(x: cropFrame.midX, y: cropFrame.midY)
                    .gesture(panGesture(
                        currentDisplayCrop: displayCrop,
                        fittedSize: fitted,
                        turns: turns
                    ))
                    .accessibilityLabel(Text("Crop Region"))

                // 1px white crop border and drag-only rule-of-thirds grid.
                ZStack {
                    if activeDrag != nil {
                        RuleOfThirdsGrid()
                            .stroke(Color.white.opacity(0.65), lineWidth: 0.75)
                            .transition(.opacity)
                    }

                    Rectangle()
                        .strokeBorder(Color.white, lineWidth: 1)
                        .shadow(color: .black.opacity(0.45), radius: 1)
                }
                .frame(width: cropFrame.width, height: cropFrame.height)
                .position(x: cropFrame.midX, y: cropFrame.midY)
                .allowsHitTesting(false)
                .animation(reduceMotion ? nil : .easeOut(duration: 0.14), value: activeDrag != nil)

                // Four corner drag handles.
                ForEach(CropCorner.allCases, id: \.self) { corner in
                    let point = corner.point(in: cropFrame)
                    CropCornerHandle(corner: corner)
                        .position(x: point.x, y: point.y)
                        .gesture(cornerGesture(
                            corner: corner,
                            currentDisplayCrop: displayCrop,
                            fittedSize: fitted,
                            displayAspect: displayAspect,
                            turns: turns
                        ))
                }
            }
            .frame(width: fitted.width, height: fitted.height)
            .coordinateSpace(.named("cropCanvas"))
            .position(x: geometry.size.width / 2, y: geometry.size.height / 2)
            .disabled(isProcessing)
        }
    }

    @ViewBuilder
    private func transformedImage(fittedSize: CGSize, turns: Int, swapsAxes: Bool) -> some View {
        let imageWidth = swapsAxes ? fittedSize.height : fittedSize.width
        let imageHeight = swapsAxes ? fittedSize.width : fittedSize.height

        Image(image, scale: 1, label: Text("Crop Preview"))
            .resizable()
            .interpolation(.high)
            .frame(width: imageWidth, height: imageHeight)
            .rotationEffect(.degrees(Double(turns * 90)))
            .frame(width: fittedSize.width, height: fittedSize.height)
            .scaleEffect(
                x: options.flipHorizontal ? -1 : 1,
                y: options.flipVertical ? -1 : 1
            )
    }

    @ViewBuilder
    private var canvasBackground: some View {
        switch options.background {
        case .auto:
            CropTransparencyGrid()
        case .white:
            Color.white
        case .black:
            Color.black
        case .custom(let r, let g, let b):
            Color(
                .sRGB,
                red: Double(r) / 255.0,
                green: Double(g) / 255.0,
                blue: Double(b) / 255.0,
                opacity: 1
            )
        }
    }

    // MARK: - Bottom Liquid Glass Control Bar

    private var bottomControls: some View {
        GlassEffectContainer(spacing: 8) {
            VStack(spacing: 8) {
                if let errorMessage, !errorMessage.isEmpty {
                    HStack(spacing: 8) {
                        Image(systemName: "exclamationmark.triangle")
                            .foregroundStyle(.orange)
                            .accessibilityHidden(true)
                        Text(errorMessage)
                            .font(.caption)
                            .lineLimit(2)
                    }
                    .padding(.horizontal, 10)
                    .modifier(GlassIsland(height: 30))
                }

                // Tool bar: aspect ratio, transforms, alpha background, Vision background removal.
                HStack(spacing: 6) {
                    aspectMenu

                    barSeparator

                    transformButtons

                    barSeparator

                    backgroundControls

                    barSeparator

                    Button {
                        onRemoveBackground()
                    } label: {
                        HStack(spacing: 6) {
                            if isProcessing {
                                ProgressView()
                                    .controlSize(.small)
                            } else {
                                Image(systemName: "person.and.background.dotted")
                            }
                            Text("Remove Background")
                        }
                        .font(.callout.weight(.medium))
                        .padding(.horizontal, 6)
                    }
                    .buttonStyle(.borderless)
                    .disabled(isProcessing)
                    .help("Remove Background")
                }
                .padding(.horizontal, 6)
                .modifier(GlassIsland(height: 38))
                .disabled(isProcessing)

                // Session bar: dimensions, reset, cancel, apply.
                HStack(spacing: 8) {
                    HStack(spacing: 6) {
                        Text("\(croppedOutputWidth, format: .number.grouping(.never)) × \(croppedOutputHeight, format: .number.grouping(.never)) px")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 6)

                        barSeparator

                        Button("Reset") {
                            aspectPreset = .free
                            onReset()
                        }
                        .buttonStyle(.borderless)
                        .padding(.horizontal, 6)
                        .disabled(isProcessing || (options.isIdentity && aspectPreset == .free))

                        Button("Cancel", role: .cancel, action: onCancel)
                            .buttonStyle(.borderless)
                            .padding(.horizontal, 6)
                            .keyboardShortcut(.escape, modifiers: [])
                    }
                    .padding(.horizontal, 6)
                    .modifier(GlassIsland(height: 38))

                    Button(action: onApply) {
                        Text("Apply")
                            .font(.callout.weight(.semibold))
                            .padding(.horizontal, 8)
                    }
                    .buttonStyle(.glassProminent)
                    .buttonBorderShape(.capsule)
                    .controlSize(.large)
                    .tint(.accentColor)
                    .keyboardShortcut(.defaultAction)
                    .disabled(isProcessing)
                }
            }
        }
    }

    private var aspectMenu: some View {
        let selection = Binding<CropAspectPreset>(
            get: { aspectPreset },
            set: { newPreset in
                aspectPreset = newPreset
                applyAspectPreset(newPreset)
            }
        )

        return Menu {
            Picker("Aspect Ratio", selection: selection) {
                Text("Free").tag(CropAspectPreset.free)
                Text("1:1").tag(CropAspectPreset.square)
                Text("4:3").tag(CropAspectPreset.fourThree)
                Text("16:9").tag(CropAspectPreset.sixteenNine)
            }
        } label: {
            HStack(spacing: 5) {
                Image(systemName: "aspectratio")
                aspectTitle(aspectPreset)
            }
            .font(.callout.weight(.medium))
            .padding(.horizontal, 6)
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .accessibilityLabel(Text("Aspect Ratio"))
        .help("Aspect Ratio")
    }

    @ViewBuilder
    private func aspectTitle(_ preset: CropAspectPreset) -> some View {
        switch preset {
        case .free: Text("Free")
        case .square: Text("1:1")
        case .fourThree: Text("4:3")
        case .sixteenNine: Text("16:9")
        }
    }

    private var transformButtons: some View {
        HStack(spacing: 4) {
            Button("Rotate Left", systemImage: "rotate.left") {
                options.quarterTurns = (options.quarterTurns + 3) % 4
            }
            .help("Rotate Left")

            Button("Rotate Right", systemImage: "rotate.right") {
                options.quarterTurns = (options.quarterTurns + 1) % 4
            }
            .help("Rotate Right")

            Button("Flip Horizontal", systemImage: "arrow.left.and.right.righttriangle.left.righttriangle.right") {
                options.flipHorizontal.toggle()
            }
            .foregroundStyle(options.flipHorizontal ? Color.accentColor : .primary)
            .help("Flip Horizontal")

            Button("Flip Vertical", systemImage: "arrow.up.and.down.righttriangle.up.righttriangle.down") {
                options.flipVertical.toggle()
            }
            .foregroundStyle(options.flipVertical ? Color.accentColor : .primary)
            .help("Flip Vertical")
        }
        .labelStyle(.iconOnly)
        .buttonStyle(.borderless)
        .padding(.horizontal, 2)
    }

    private var backgroundControls: some View {
        let choiceBinding = Binding<BackgroundChoice>(
            get: {
                switch options.background {
                case .auto: .auto
                case .white: .white
                case .black: .black
                case .custom: .custom
                }
            },
            set: { choice in
                switch choice {
                case .auto:
                    options.background = .auto
                case .white:
                    options.background = .white
                case .black:
                    options.background = .black
                case .custom:
                    if case .custom(let r, let g, let b) = options.background {
                        customRGB = (r, g, b)
                    } else {
                        options.background = .custom(r: customRGB.r, g: customRGB.g, b: customRGB.b)
                    }
                }
            }
        )

        return HStack(spacing: 6) {
            Image(systemName: "checkerboard.rectangle")
                .font(.callout)
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)

            Picker("Alpha Background", selection: choiceBinding) {
                Text("Auto").tag(BackgroundChoice.auto)
                Text("White").tag(BackgroundChoice.white)
                Text("Black").tag(BackgroundChoice.black)
                Text("Custom").tag(BackgroundChoice.custom)
            }
            .labelsHidden()
            .pickerStyle(.menu)
            .controlSize(.small)
            .fixedSize()
            .accessibilityLabel(Text("Alpha Background"))
            .help("Alpha Background")

            if case .custom(let r, let g, let b) = options.background {
                ColorPicker(
                    "Custom Background Color",
                    selection: customColorBinding(r: r, g: g, b: b),
                    supportsOpacity: false
                )
                .labelsHidden()
                .fixedSize()
            }
        }
        .padding(.horizontal, 4)
    }

    private func customColorBinding(r: UInt8, g: UInt8, b: UInt8) -> Binding<Color> {
        Binding(
            get: {
                Color(
                    .sRGB,
                    red: Double(r) / 255.0,
                    green: Double(g) / 255.0,
                    blue: Double(b) / 255.0,
                    opacity: 1
                )
            },
            set: { newColor in
                let srgb = NSColor(newColor).usingColorSpace(.sRGB)
                    ?? NSColor(srgbRed: 1, green: 1, blue: 1, alpha: 1)
                let nr = UInt8((min(1, max(0, srgb.redComponent)) * 255.0).rounded())
                let ng = UInt8((min(1, max(0, srgb.greenComponent)) * 255.0).rounded())
                let nb = UInt8((min(1, max(0, srgb.blueComponent)) * 255.0).rounded())
                customRGB = (nr, ng, nb)
                options.background = .custom(r: nr, g: ng, b: nb)
            }
        )
    }

    private var barSeparator: some View {
        Capsule()
            .fill(.quaternary)
            .frame(width: 1, height: 14)
            .padding(.horizontal, 2)
            .accessibilityHidden(true)
    }

    // MARK: - Gestures & Crop Math

    private var normalizedQuarterTurns: Int {
        ((options.quarterTurns % 4) + 4) % 4
    }

    private var croppedOutputWidth: Int {
        let baseW = max(2, pixelWidth > 0 ? pixelWidth : image.width)
        let baseH = max(2, pixelHeight > 0 ? pixelHeight : image.height)
        let crop = Self.clampedUnitRect(options.normalizedCrop ?? Self.fullUnitRect)
        let rawW = max(2, Int((crop.maxX * CGFloat(baseW)).rounded(.toNearestOrEven))
            - Int((crop.minX * CGFloat(baseW)).rounded(.toNearestOrEven)))
        let rawH = max(2, Int((crop.maxY * CGFloat(baseH)).rounded(.toNearestOrEven))
            - Int((crop.minY * CGFloat(baseH)).rounded(.toNearestOrEven)))
        return normalizedQuarterTurns % 2 == 1 ? rawH : rawW
    }

    private var croppedOutputHeight: Int {
        let baseW = max(2, pixelWidth > 0 ? pixelWidth : image.width)
        let baseH = max(2, pixelHeight > 0 ? pixelHeight : image.height)
        let crop = Self.clampedUnitRect(options.normalizedCrop ?? Self.fullUnitRect)
        let rawW = max(2, Int((crop.maxX * CGFloat(baseW)).rounded(.toNearestOrEven))
            - Int((crop.minX * CGFloat(baseW)).rounded(.toNearestOrEven)))
        let rawH = max(2, Int((crop.maxY * CGFloat(baseH)).rounded(.toNearestOrEven))
            - Int((crop.minY * CGFloat(baseH)).rounded(.toNearestOrEven)))
        return normalizedQuarterTurns % 2 == 1 ? rawW : rawH
    }

    private func panGesture(
        currentDisplayCrop: CGRect,
        fittedSize: CGSize,
        turns: Int
    ) -> some Gesture {
        DragGesture(minimumDistance: 1, coordinateSpace: .named("cropCanvas"))
            .onChanged { value in
                let drag = activeDrag ?? ActiveDrag(mode: .pan, initialDisplayCrop: currentDisplayCrop)
                if activeDrag == nil { activeDrag = drag }
                let dx = value.translation.width / max(1, fittedSize.width)
                let dy = value.translation.height / max(1, fittedSize.height)
                let moved = Self.pannedRect(drag.initialDisplayCrop, dx: dx, dy: dy)
                commitDisplayCrop(moved, turns: turns)
            }
            .onEnded { value in
                let drag = activeDrag ?? ActiveDrag(mode: .pan, initialDisplayCrop: currentDisplayCrop)
                let dx = value.translation.width / max(1, fittedSize.width)
                let dy = value.translation.height / max(1, fittedSize.height)
                let moved = Self.pannedRect(drag.initialDisplayCrop, dx: dx, dy: dy)
                commitDisplayCrop(moved, turns: turns)
                activeDrag = nil
            }
    }

    private func cornerGesture(
        corner: CropCorner,
        currentDisplayCrop: CGRect,
        fittedSize: CGSize,
        displayAspect: CGFloat,
        turns: Int
    ) -> some Gesture {
        DragGesture(minimumDistance: 0, coordinateSpace: .named("cropCanvas"))
            .onChanged { value in
                let mode = DragMode.corner(corner)
                let drag = activeDrag ?? ActiveDrag(mode: mode, initialDisplayCrop: currentDisplayCrop)
                if activeDrag == nil { activeDrag = drag }
                let dx = value.translation.width / max(1, fittedSize.width)
                let dy = value.translation.height / max(1, fittedSize.height)
                let resized = Self.resizedRect(
                    drag.initialDisplayCrop,
                    corner: corner,
                    dx: dx,
                    dy: dy,
                    targetAspect: aspectPreset.ratio,
                    displayAspect: displayAspect
                )
                commitDisplayCrop(resized, turns: turns)
            }
            .onEnded { value in
                let mode = DragMode.corner(corner)
                let drag = activeDrag ?? ActiveDrag(mode: mode, initialDisplayCrop: currentDisplayCrop)
                let dx = value.translation.width / max(1, fittedSize.width)
                let dy = value.translation.height / max(1, fittedSize.height)
                let resized = Self.resizedRect(
                    drag.initialDisplayCrop,
                    corner: corner,
                    dx: dx,
                    dy: dy,
                    targetAspect: aspectPreset.ratio,
                    displayAspect: displayAspect
                )
                commitDisplayCrop(resized, turns: turns)
                activeDrag = nil
            }
    }

    private func applyAspectPreset(_ preset: CropAspectPreset) {
        guard let targetAspect = preset.ratio else { return }
        let turns = normalizedQuarterTurns
        let baseW = CGFloat(max(1, pixelWidth > 0 ? pixelWidth : image.width))
        let baseH = CGFloat(max(1, pixelHeight > 0 ? pixelHeight : image.height))
        let sourceAspect = baseW / baseH
        let displayAspect = (turns % 2 == 1) ? (1.0 / sourceAspect) : sourceAspect

        let currentSource = Self.clampedUnitRect(options.normalizedCrop ?? Self.fullUnitRect)
        let currentDisplay = Self.displayRect(
            fromSource: currentSource,
            turns: turns,
            flipH: options.flipHorizontal,
            flipV: options.flipVertical
        )
        let fitted = Self.fittedAspectRect(
            inside: currentDisplay,
            targetAspect: targetAspect,
            displayAspect: displayAspect
        )
        commitDisplayCrop(fitted, turns: turns)
    }

    private func commitDisplayCrop(_ displayCrop: CGRect, turns: Int) {
        let sourceCrop = Self.clampedUnitRect(Self.sourceRect(
            fromDisplay: displayCrop,
            turns: turns,
            flipH: options.flipHorizontal,
            flipV: options.flipVertical
        ))
        if Self.isEffectivelyFull(sourceCrop) {
            options.normalizedCrop = nil
        } else {
            options.normalizedCrop = sourceCrop
        }
    }

    // MARK: - Pure Geometry Helpers

    private static let fullUnitRect = CGRect(x: 0, y: 0, width: 1, height: 1)
    private static let minNormalizedSpan: CGFloat = 0.05

    private static func fit(aspect: CGFloat, inside bounds: CGSize) -> CGSize {
        guard aspect.isFinite, aspect > 0, bounds.width > 0, bounds.height > 0 else {
            return CGSize(width: 1, height: 1)
        }
        let widthLimited = CGSize(width: bounds.width, height: bounds.width / aspect)
        if widthLimited.height <= bounds.height {
            return CGSize(width: max(1, widthLimited.width), height: max(1, widthLimited.height))
        }
        let heightLimited = CGSize(width: bounds.height * aspect, height: bounds.height)
        return CGSize(width: max(1, heightLimited.width), height: max(1, heightLimited.height))
    }

    private static func isEffectivelyFull(_ rect: CGRect) -> Bool {
        abs(rect.minX) < 0.002
            && abs(rect.minY) < 0.002
            && abs(rect.width - 1) < 0.002
            && abs(rect.height - 1) < 0.002
    }

    private static func clampedUnitRect(_ rect: CGRect) -> CGRect {
        let minX = min(1 - minNormalizedSpan, max(0, rect.minX))
        let minY = min(1 - minNormalizedSpan, max(0, rect.minY))
        let maxX = min(1, max(minX + minNormalizedSpan, rect.maxX))
        let maxY = min(1, max(minY + minNormalizedSpan, rect.maxY))
        return CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
    }

    private static func pannedRect(_ initial: CGRect, dx: CGFloat, dy: CGFloat) -> CGRect {
        let w = min(1, max(minNormalizedSpan, initial.width))
        let h = min(1, max(minNormalizedSpan, initial.height))
        let x = min(max(0, initial.minX + dx), max(0, 1 - w))
        let y = min(max(0, initial.minY + dy), max(0, 1 - h))
        return CGRect(x: x, y: y, width: w, height: h)
    }

    private static func resizedRect(
        _ initial: CGRect,
        corner: CropCorner,
        dx: CGFloat,
        dy: CGFloat,
        targetAspect: CGFloat?,
        displayAspect: CGFloat
    ) -> CGRect {
        let anchor: CGPoint
        let maxAvailW: CGFloat
        let maxAvailH: CGFloat
        let rawW: CGFloat
        let rawH: CGFloat

        switch corner {
        case .topLeft:
            anchor = CGPoint(x: initial.maxX, y: initial.maxY)
            maxAvailW = anchor.x
            maxAvailH = anchor.y
            rawW = max(0, anchor.x - (initial.minX + dx))
            rawH = max(0, anchor.y - (initial.minY + dy))
        case .topRight:
            anchor = CGPoint(x: initial.minX, y: initial.maxY)
            maxAvailW = 1 - anchor.x
            maxAvailH = anchor.y
            rawW = max(0, (initial.maxX + dx) - anchor.x)
            rawH = max(0, anchor.y - (initial.minY + dy))
        case .bottomLeft:
            anchor = CGPoint(x: initial.maxX, y: initial.minY)
            maxAvailW = anchor.x
            maxAvailH = 1 - anchor.y
            rawW = max(0, anchor.x - (initial.minX + dx))
            rawH = max(0, (initial.maxY + dy) - anchor.y)
        case .bottomRight:
            anchor = CGPoint(x: initial.minX, y: initial.minY)
            maxAvailW = 1 - anchor.x
            maxAvailH = 1 - anchor.y
            rawW = max(0, (initial.maxX + dx) - anchor.x)
            rawH = max(0, (initial.maxY + dy) - anchor.y)
        }

        let size: CGSize
        if let targetAspect {
            let normRatio = targetAspect / max(0.001, displayAspect)
            let maxW = min(maxAvailW, maxAvailH * normRatio)
            let effMinW = min(maxW, max(minNormalizedSpan, minNormalizedSpan * normRatio))
            let desiredW = max(rawW, rawH * normRatio)
            let w = min(maxW, max(effMinW, desiredW))
            let h = min(maxAvailH, max(min(maxAvailH, minNormalizedSpan), w / normRatio))
            size = CGSize(width: w, height: h)
        } else {
            let w = min(maxAvailW, max(min(maxAvailW, minNormalizedSpan), rawW))
            let h = min(maxAvailH, max(min(maxAvailH, minNormalizedSpan), rawH))
            size = CGSize(width: w, height: h)
        }

        switch corner {
        case .topLeft:
            return CGRect(x: anchor.x - size.width, y: anchor.y - size.height, width: size.width, height: size.height)
        case .topRight:
            return CGRect(x: anchor.x, y: anchor.y - size.height, width: size.width, height: size.height)
        case .bottomLeft:
            return CGRect(x: anchor.x - size.width, y: anchor.y, width: size.width, height: size.height)
        case .bottomRight:
            return CGRect(x: anchor.x, y: anchor.y, width: size.width, height: size.height)
        }
    }

    private static func fittedAspectRect(
        inside current: CGRect,
        targetAspect: CGFloat,
        displayAspect: CGFloat
    ) -> CGRect {
        let normRatio = targetAspect / max(0.001, displayAspect)
        let center = CGPoint(x: current.midX, y: current.midY)

        var w = current.width
        var h = w / normRatio
        if h > current.height {
            h = current.height
            w = h * normRatio
        }

        let maxW = min(1.0, 1.0 * normRatio)
        let effMinW = min(maxW, max(minNormalizedSpan, minNormalizedSpan * normRatio))
        w = min(maxW, max(effMinW, w))
        h = min(1.0, max(minNormalizedSpan, w / normRatio))

        let x = min(max(0, center.x - w / 2), max(0, 1 - w))
        let y = min(max(0, center.y - h / 2), max(0, 1 - h))
        return CGRect(x: x, y: y, width: w, height: h)
    }

    private static func displayRect(
        fromSource rect: CGRect,
        turns: Int,
        flipH: Bool,
        flipV: Bool
    ) -> CGRect {
        let p1 = forwardPoint(CGPoint(x: rect.minX, y: rect.minY), turns: turns, flipH: flipH, flipV: flipV)
        let p2 = forwardPoint(CGPoint(x: rect.maxX, y: rect.maxY), turns: turns, flipH: flipH, flipV: flipV)
        return CGRect(
            x: min(p1.x, p2.x),
            y: min(p1.y, p2.y),
            width: abs(p2.x - p1.x),
            height: abs(p2.y - p1.y)
        )
    }

    private static func sourceRect(
        fromDisplay rect: CGRect,
        turns: Int,
        flipH: Bool,
        flipV: Bool
    ) -> CGRect {
        let p1 = inversePoint(CGPoint(x: rect.minX, y: rect.minY), turns: turns, flipH: flipH, flipV: flipV)
        let p2 = inversePoint(CGPoint(x: rect.maxX, y: rect.maxY), turns: turns, flipH: flipH, flipV: flipV)
        return CGRect(
            x: min(p1.x, p2.x),
            y: min(p1.y, p2.y),
            width: abs(p2.x - p1.x),
            height: abs(p2.y - p1.y)
        )
    }

    private static func forwardPoint(
        _ p: CGPoint,
        turns: Int,
        flipH: Bool,
        flipV: Bool
    ) -> CGPoint {
        var x: CGFloat
        var y: CGFloat
        switch turns % 4 {
        case 1:
            x = 1 - p.y
            y = p.x
        case 2:
            x = 1 - p.x
            y = 1 - p.y
        case 3:
            x = p.y
            y = 1 - p.x
        default:
            x = p.x
            y = p.y
        }
        if flipH { x = 1 - x }
        if flipV { y = 1 - y }
        return CGPoint(x: x, y: y)
    }

    private static func inversePoint(
        _ p: CGPoint,
        turns: Int,
        flipH: Bool,
        flipV: Bool
    ) -> CGPoint {
        var x = flipH ? (1 - p.x) : p.x
        var y = flipV ? (1 - p.y) : p.y
        let invTurns = (4 - (turns % 4)) % 4
        switch invTurns {
        case 1:
            let nx = 1 - y
            let ny = x
            x = nx
            y = ny
        case 2:
            x = 1 - x
            y = 1 - y
        case 3:
            let nx = y
            let ny = 1 - x
            x = nx
            y = ny
        default:
            break
        }
        return CGPoint(x: x, y: y)
    }
}

// MARK: - Supporting Types & Shapes

private enum BackgroundChoice: String, CaseIterable, Identifiable {
    case auto
    case white
    case black
    case custom

    var id: Self { self }
}

private enum DragMode: Equatable {
    case pan
    case corner(CropCorner)
}

private struct ActiveDrag {
    let mode: DragMode
    let initialDisplayCrop: CGRect
}

private enum CropCorner: CaseIterable {
    case topLeft
    case topRight
    case bottomLeft
    case bottomRight

    func point(in rect: CGRect) -> CGPoint {
        switch self {
        case .topLeft: CGPoint(x: rect.minX, y: rect.minY)
        case .topRight: CGPoint(x: rect.maxX, y: rect.minY)
        case .bottomLeft: CGPoint(x: rect.minX, y: rect.maxY)
        case .bottomRight: CGPoint(x: rect.maxX, y: rect.maxY)
        }
    }

    var accessibilityTitle: LocalizedStringKey {
        switch self {
        case .topLeft: "Top Left Crop Handle"
        case .topRight: "Top Right Crop Handle"
        case .bottomLeft: "Bottom Left Crop Handle"
        case .bottomRight: "Bottom Right Crop Handle"
        }
    }
}

private struct CropOutsideMaskShape: Shape {
    let cutout: CGRect

    func path(in rect: CGRect) -> Path {
        var path = Path()
        path.addRect(rect)
        path.addRect(cutout)
        return path
    }
}

private struct RuleOfThirdsGrid: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path()
        for fraction in [1.0 / 3.0, 2.0 / 3.0] {
            let x = rect.minX + rect.width * fraction
            path.move(to: CGPoint(x: x, y: rect.minY))
            path.addLine(to: CGPoint(x: x, y: rect.maxY))

            let y = rect.minY + rect.height * fraction
            path.move(to: CGPoint(x: rect.minX, y: y))
            path.addLine(to: CGPoint(x: rect.maxX, y: y))
        }
        return path
    }
}

private struct CropCornerHandle: View {
    let corner: CropCorner

    var body: some View {
        CropCornerBracketShape(corner: corner)
            .stroke(Color.white, style: StrokeStyle(lineWidth: 2.5, lineCap: .round, lineJoin: .round))
            .shadow(color: .black.opacity(0.65), radius: 1.5)
            .frame(width: 28, height: 28)
            .contentShape(Rectangle())
            .accessibilityLabel(Text(corner.accessibilityTitle))
    }
}

private struct CropCornerBracketShape: Shape {
    let corner: CropCorner

    func path(in rect: CGRect) -> Path {
        let arm: CGFloat = 11
        let center = CGPoint(x: rect.midX, y: rect.midY)
        var path = Path()
        switch corner {
        case .topLeft:
            path.move(to: CGPoint(x: center.x, y: center.y + arm))
            path.addLine(to: center)
            path.addLine(to: CGPoint(x: center.x + arm, y: center.y))
        case .topRight:
            path.move(to: CGPoint(x: center.x - arm, y: center.y))
            path.addLine(to: center)
            path.addLine(to: CGPoint(x: center.x, y: center.y + arm))
        case .bottomLeft:
            path.move(to: CGPoint(x: center.x, y: center.y - arm))
            path.addLine(to: center)
            path.addLine(to: CGPoint(x: center.x + arm, y: center.y))
        case .bottomRight:
            path.move(to: CGPoint(x: center.x - arm, y: center.y))
            path.addLine(to: center)
            path.addLine(to: CGPoint(x: center.x, y: center.y - arm))
        }
        return path
    }
}

private struct CropTransparencyGrid: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var contrast
    private static let light = tile(.black, alpha: 0.095)
    private static let dark = tile(.white, alpha: 0.095)
    private static let lightContrast = tile(.black, alpha: 0.20)
    private static let darkContrast = tile(.white, alpha: 0.20)

    var body: some View {
        let tileImage = if colorScheme == .dark {
            contrast == .increased ? Self.darkContrast : Self.dark
        } else {
            contrast == .increased ? Self.lightContrast : Self.light
        }
        Rectangle()
            .fill(ImagePaint(image: Image(nsImage: tileImage)))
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
