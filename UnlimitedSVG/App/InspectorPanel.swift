import AppKit
import SwiftUI
import UnlimitedSVGCore

enum InspectorTab: String, CaseIterable, Identifiable {
    case optimize
    case colors
    case elements

    var id: Self { self }
}

@MainActor
struct InspectorPanel: View {
    @Binding var options: SVGPostProcessOptions
    let result: SVGPostProcessResult?
    let inspection: SVGInspection?
    let canCropBounds: Bool
    let onClose: () -> Void
    let onReset: () -> Void

    @State private var selectedTab: InspectorTab = .optimize
    @State private var searchText = ""

    init(
        options: Binding<SVGPostProcessOptions>,
        result: SVGPostProcessResult?,
        inspection: SVGInspection?,
        canCropBounds: Bool,
        onClose: @escaping () -> Void,
        onReset: @escaping () -> Void
    ) {
        self._options = options
        self.result = result
        self.inspection = inspection
        self.canCropBounds = canCropBounds
        self.onClose = onClose
        self.onReset = onReset
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
                .padding(.horizontal, 14)
                .padding(.top, 12)
                .padding(.bottom, 10)

            Picker("Inspector Section", selection: $selectedTab) {
                Text("Optimize").tag(InspectorTab.optimize)
                Text("Colors").tag(InspectorTab.colors)
                Text("Elements").tag(InspectorTab.elements)
            }
            .labelsHidden()
            .pickerStyle(.segmented)
            .padding(.horizontal, 14)
            .padding(.bottom, 10)

            Divider()
                .opacity(0.6)

            Group {
                switch selectedTab {
                case .optimize:
                    optimizeTab
                case .colors:
                    colorsTab
                case .elements:
                    elementsTab
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        }
        .frame(width: 284)
        .modifier(InspectorPanelSurface())
    }

    private var header: some View {
        HStack(spacing: 8) {
            Text("Inspector")
                .font(.headline)

            Spacer(minLength: 8)

            Button("Reset", action: onReset)
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(options == SVGPostProcessOptions())

            Button("Close", systemImage: "xmark", action: onClose)
                .labelStyle(.iconOnly)
                .buttonStyle(.borderless)
                .controlSize(.small)
                .help("Close")
        }
    }

    // MARK: - Optimize Tab

    private var optimizeTab: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                if let result {
                    byteSummaryCard(result)
                }

                VStack(alignment: .leading, spacing: 10) {
                    toggleRow(
                        title: "Crop ViewBox to Image",
                        isOn: $options.cropToContentBounds,
                        disabled: !canCropBounds
                    )

                    VStack(alignment: .leading, spacing: 4) {
                        toggleRow(
                            title: "Strip Background Layer",
                            isOn: $options.stripBackground
                        )
                        if inspection?.hasDetectedBackground == true {
                            Text("Background layer detected")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    }

                    toggleRow(
                        title: "Validate & Repair Paths",
                        isOn: $options.validateAndRepairPaths
                    )

                    toggleRow(
                        title: "Minify SVG",
                        isOn: $options.minify
                    )

                    toggleRow(
                        title: "Prune Unused Defs",
                        isOn: $options.pruneUnusedDefs
                    )

                    toggleRow(
                        title: "Collapse Empty Groups",
                        isOn: $options.collapseEmptyGroups
                    )
                }

                Divider()
                    .opacity(0.5)

                HStack(spacing: 8) {
                    Text("Decimal Precision")
                        .font(.callout)

                    Spacer(minLength: 8)

                    Picker("Decimal Precision", selection: $options.decimalPrecision) {
                        Text("Auto").tag(Optional<Int>.none)
                        ForEach([0, 1, 2, 3], id: \.self) { precision in
                            Text(precision, format: .number).tag(Optional(precision))
                        }
                    }
                    .labelsHidden()
                    .pickerStyle(.menu)
                    .controlSize(.small)
                    .fixedSize()
                }
            }
            .padding(14)
        }
    }

    private func byteSummaryCard(_ result: SVGPostProcessResult) -> some View {
        let byteFormat = ByteCountFormatStyle(style: .file, spellsOutZero: false)

        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                HStack(spacing: 4) {
                    Text(Int64(result.originalBytes), format: byteFormat)
                    Image(systemName: "arrow.right")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .accessibilityHidden(true)
                    Text(Int64(result.outputBytes), format: byteFormat)
                }
                .font(.callout.weight(.medium).monospacedDigit())
                .accessibilityElement(children: .combine)

                Spacer(minLength: 4)

                savingsBadge(original: result.originalBytes, output: result.outputBytes)
            }

            if result.repairedPaths > 0 || result.strippedBackgroundCount > 0 {
                VStack(alignment: .leading, spacing: 4) {
                    if result.repairedPaths > 0 {
                        HStack(spacing: 5) {
                            Image(systemName: "wrench.and.screwdriver")
                                .font(.caption2)
                                .accessibilityHidden(true)
                            Text("\(result.repairedPaths) path(s) repaired")
                                .font(.caption)
                        }
                        .foregroundStyle(.secondary)
                    }

                    if result.strippedBackgroundCount > 0 {
                        HStack(spacing: 5) {
                            Image(systemName: "square.slash")
                                .font(.caption2)
                                .accessibilityHidden(true)
                            if result.strippedBackgroundCount == 1 {
                                Text("Background layer removed")
                                    .font(.caption)
                            } else {
                                Text("\(result.strippedBackgroundCount) background layers removed")
                                    .font(.caption)
                            }
                        }
                        .foregroundStyle(.secondary)
                    }
                }
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.08))
                .allowsHitTesting(false)
        }
    }

    @ViewBuilder
    private func savingsBadge(original: Int, output: Int) -> some View {
        if original > 0 {
            let delta = output - original
            let ratio = Double(delta) / Double(original)
            let isSmaller = delta < 0
            let roundedPercent = Int((abs(ratio) * 100.0).rounded())
            let precision = (delta != 0 && roundedPercent == 0) ? 1 : 0
            let color: Color = isSmaller ? Color(nsColor: .systemGreen) : .secondary

            Text(ratio, format: .percent.precision(.fractionLength(precision)).sign(strategy: .always(includingZero: false)))
                .font(.caption.weight(.semibold).monospacedDigit())
                .foregroundStyle(color)
                .padding(.horizontal, 7)
                .padding(.vertical, 2)
                .background(color.opacity(isSmaller ? 0.14 : 0.1), in: Capsule())
        }
    }

    private func toggleRow(
        title: LocalizedStringKey,
        isOn: Binding<Bool>,
        disabled: Bool = false
    ) -> some View {
        HStack(spacing: 8) {
            Text(title)
                .font(.callout)
                .foregroundStyle(disabled ? .tertiary : .primary)
                .frame(maxWidth: .infinity, alignment: .leading)

            Toggle(title, isOn: isOn)
                .labelsHidden()
                .toggleStyle(.switch)
                .controlSize(.small)
        }
        .disabled(disabled)
    }

    // MARK: - Colors Tab

    private var colorsTab: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 4) {
                toggleRow(
                    title: "Monochrome (currentColor)",
                    isOn: $options.monochromeCurrentColor
                )
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 12)

            Divider()
                .opacity(0.5)

            if let palette = inspection?.palette, !palette.isEmpty {
                ScrollView {
                    LazyVStack(spacing: 8) {
                        ForEach(palette) { color in
                            colorRow(color)
                        }
                    }
                    .padding(14)
                }
                .disabled(options.monochromeCurrentColor)
                .opacity(options.monochromeCurrentColor ? 0.55 : 1)

                if !options.colorOverrides.isEmpty {
                    Divider()
                        .opacity(0.5)

                    HStack {
                        Button("Reset Color Overrides") {
                            options.colorOverrides.removeAll()
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .frame(maxWidth: .infinity)
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
                }
            } else {
                emptyState(
                    symbol: "paintpalette",
                    message: "No vector colors detected"
                )
            }
        }
    }

    private func colorRow(_ item: SVGPaletteColor) -> some View {
        let overrideHex = options.colorOverrides[item.id]
        let baseHex = item.normalizedHex ?? SVGInspectorModel.normalizeColor(item.rawColor)
        let activeHex = overrideHex ?? baseHex
        let swatchColor = activeHex.flatMap(SVGColorCodec.color(fromHex:)) ?? Color.secondary.opacity(0.25)

        let pickerBinding = Binding<Color>(
            get: { swatchColor },
            set: { newColor in
                options.colorOverrides[item.id] = SVGColorCodec.hexString(from: newColor)
            }
        )

        return HStack(spacing: 8) {
            Circle()
                .fill(swatchColor)
                .frame(width: 18, height: 18)
                .overlay {
                    Circle()
                        .strokeBorder(Color.primary.opacity(0.22), lineWidth: 0.75)
                }
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 5) {
                    Text(verbatim: overrideHex ?? item.normalizedHex ?? item.rawColor)
                        .font(.caption.monospaced().weight(.medium))
                        .lineLimit(1)
                        .truncationMode(.middle)

                    Text(verbatim: "×\(item.usageCount)")
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(Color.primary.opacity(0.07), in: Capsule())
                        .fixedSize()
                }

                if overrideHex != nil {
                    Text(verbatim: item.normalizedHex ?? item.rawColor)
                        .font(.caption2.monospaced())
                        .strikethrough()
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                }
            }

            Spacer(minLength: 4)

            if overrideHex != nil {
                Button("Reset Color", systemImage: "arrow.uturn.backward") {
                    options.colorOverrides.removeValue(forKey: item.id)
                }
                .labelStyle(.iconOnly)
                .buttonStyle(.borderless)
                .controlSize(.small)
                .help("Reset Color")
            }

            ColorPicker("Override Color", selection: pickerBinding, supportsOpacity: false)
                .labelsHidden()
                .fixedSize()
                .accessibilityLabel(Text(verbatim: item.normalizedHex ?? item.rawColor))
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
    }

    // MARK: - Elements Tab

    private var elementsTab: some View {
        let allElements = inspection?.elements ?? []
        let filteredElements = filtered(allElements)

        return VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .accessibilityHidden(true)

                    TextField("Filter elements…", text: $searchText)
                        .textFieldStyle(.plain)
                        .font(.callout)

                    if !searchText.isEmpty {
                        Button("Clear Search", systemImage: "xmark.circle.fill") {
                            searchText = ""
                        }
                        .labelStyle(.iconOnly)
                        .buttonStyle(.borderless)
                        .foregroundStyle(.secondary)
                        .controlSize(.small)
                    }
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
                .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 8, style: .continuous))

                HStack(spacing: 6) {
                    Text("\(inspection?.drawableCount ?? 0) drawables · \(inspection?.totalElements ?? 0) nodes")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                        .lineLimit(1)

                    Spacer(minLength: 4)

                    if !options.hiddenElementIndices.isEmpty {
                        Button("Show All") {
                            options.hiddenElementIndices.removeAll()
                        }
                        .buttonStyle(.borderless)
                        .font(.caption.weight(.medium))
                        .controlSize(.small)
                    }
                }
            }
            .padding(.horizontal, 14)
            .padding(.top, 12)
            .padding(.bottom, 8)

            Divider()
                .opacity(0.5)

            if allElements.isEmpty {
                emptyState(
                    symbol: "square.stack.3d.up",
                    message: "No vector elements detected"
                )
            } else if filteredElements.isEmpty {
                emptyState(
                    symbol: "magnifyingglass",
                    message: "No matching elements"
                )
            } else {
                ScrollView {
                    LazyVStack(spacing: 4) {
                        ForEach(filteredElements) { item in
                            elementRow(item)
                        }
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 10)
                }
            }
        }
    }

    private func filtered(_ elements: [SVGElementItem]) -> [SVGElementItem] {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return elements }
        return elements.filter { item in
            item.tag.localizedCaseInsensitiveContains(query)
                || (item.elementID?.localizedCaseInsensitiveContains(query) ?? false)
                || item.summary.localizedCaseInsensitiveContains(query)
                || (item.fill?.localizedCaseInsensitiveContains(query) ?? false)
                || (item.stroke?.localizedCaseInsensitiveContains(query) ?? false)
        }
    }

    private func elementRow(_ item: SVGElementItem) -> some View {
        let isHidden = options.hiddenElementIndices.contains(item.id)
        let indent = CGFloat(min(item.depth, 4) * 6)
        let fillColor = item.fill
            .flatMap(SVGInspectorModel.normalizeColor)
            .flatMap(SVGColorCodec.color(fromHex:))
        let strokeColor = item.stroke
            .flatMap(SVGInspectorModel.normalizeColor)
            .flatMap(SVGColorCodec.color(fromHex:))

        return HStack(spacing: 6) {
            Text(verbatim: item.tag)
                .font(.caption2.monospaced().weight(.semibold))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 5)
                .padding(.vertical, 2)
                .background(Color.primary.opacity(0.08), in: Capsule())
                .fixedSize()

            VStack(alignment: .leading, spacing: 1) {
                if let elementID = item.elementID {
                    Text(verbatim: "#\(elementID)")
                        .font(.caption.weight(.medium))
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Text(verbatim: item.summary)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                } else {
                    Text(verbatim: item.summary)
                        .font(.caption)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
            }
            .opacity(isHidden ? 0.45 : 1)

            Spacer(minLength: 4)

            if fillColor != nil || strokeColor != nil {
                HStack(spacing: 4) {
                    if let fillColor {
                        Circle()
                            .fill(fillColor)
                            .frame(width: 8, height: 8)
                            .overlay {
                                Circle()
                                    .strokeBorder(Color.primary.opacity(0.25), lineWidth: 0.5)
                            }
                            .accessibilityHidden(true)
                    }
                    if let strokeColor {
                        Circle()
                            .strokeBorder(strokeColor, lineWidth: 1.75)
                            .frame(width: 8, height: 8)
                            .accessibilityHidden(true)
                    }
                }
                .opacity(isHidden ? 0.45 : 1)
            }

            Button(
                isHidden ? "Show Element" : "Hide Element",
                systemImage: isHidden ? "eye.slash" : "eye"
            ) {
                if isHidden {
                    options.hiddenElementIndices.remove(item.id)
                } else {
                    options.hiddenElementIndices.insert(item.id)
                }
            }
            .labelStyle(.iconOnly)
            .buttonStyle(.borderless)
            .controlSize(.small)
            .foregroundStyle(isHidden ? .tertiary : .secondary)
            .help(isHidden ? "Show Element" : "Hide Element")
        }
        .padding(.leading, 6 + indent)
        .padding(.trailing, 6)
        .padding(.vertical, 5)
        .background(Color.primary.opacity(0.035), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
    }

    private func emptyState(symbol: String, message: LocalizedStringKey) -> some View {
        VStack(spacing: 8) {
            Image(systemName: symbol)
                .font(.title3)
                .foregroundStyle(.tertiary)
                .accessibilityHidden(true)
            Text(message)
                .font(.callout)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(24)
    }
}

private struct InspectorPanelSurface: ViewModifier {
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var contrast

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: 16, style: .continuous)
        if reduceTransparency {
            content
                .background(Color(nsColor: .controlBackgroundColor), in: shape)
                .overlay {
                    shape
                        .strokeBorder(Color.primary.opacity(contrast == .increased ? 0.45 : 0.18))
                        .allowsHitTesting(false)
                }
        } else {
            content
                .glassEffect(.regular, in: .rect(cornerRadius: 16))
                .overlay {
                    if contrast == .increased {
                        shape
                            .strokeBorder(Color.primary.opacity(0.35))
                            .allowsHitTesting(false)
                    }
                }
        }
    }
}

private enum SVGColorCodec {
    static func color(fromHex hex: String) -> Color? {
        let trimmed = hex.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("#") else { return nil }
        let raw = String(trimmed.dropFirst())
        guard raw.allSatisfy(\.isHexDigit) else { return nil }

        let expanded: String
        switch raw.count {
        case 3, 4:
            expanded = raw.map { "\($0)\($0)" }.joined()
        case 6, 8:
            expanded = raw
        default:
            return nil
        }

        let chars = Array(expanded)
        guard let r = UInt8(String(chars[0...1]), radix: 16),
              let g = UInt8(String(chars[2...3]), radix: 16),
              let b = UInt8(String(chars[4...5]), radix: 16) else {
            return nil
        }
        let a: UInt8
        if chars.count == 8 {
            guard let parsedAlpha = UInt8(String(chars[6...7]), radix: 16) else { return nil }
            a = parsedAlpha
        } else {
            a = 255
        }

        return Color(
            .sRGB,
            red: Double(r) / 255.0,
            green: Double(g) / 255.0,
            blue: Double(b) / 255.0,
            opacity: Double(a) / 255.0
        )
    }

    static func hexString(from color: Color) -> String {
        let srgb = NSColor(color).usingColorSpace(.sRGB)
            ?? NSColor(srgbRed: 0, green: 0, blue: 0, alpha: 1)
        let r = Int((min(1, max(0, srgb.redComponent)) * 255.0).rounded())
        let g = Int((min(1, max(0, srgb.greenComponent)) * 255.0).rounded())
        let b = Int((min(1, max(0, srgb.blueComponent)) * 255.0).rounded())
        return String(format: "#%02X%02X%02X", r, g, b)
    }
}
