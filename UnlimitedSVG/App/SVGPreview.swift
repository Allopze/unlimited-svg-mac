import AppKit
import SwiftUI
import WebKit

enum CanvasBackground: Equatable, Hashable, Codable, Sendable {
    case checkerboard
    case white
    case black
    case neutralGray
    case custom(r: UInt8, g: UInt8, b: UInt8)

    var storageString: String {
        switch self {
        case .checkerboard: "checkerboard"
        case .white: "white"
        case .black: "black"
        case .neutralGray: "neutralGray"
        case .custom(let r, let g, let b): "custom:\(r),\(g),\(b)"
        }
    }

    init?(storageString: String) {
        switch storageString {
        case "checkerboard": self = .checkerboard
        case "white": self = .white
        case "black": self = .black
        case "neutralGray": self = .neutralGray
        default:
            guard storageString.hasPrefix("custom:") else { return nil }
            let parts = storageString.dropFirst(7).split(separator: ",").compactMap { UInt8($0) }
            guard parts.count == 3 else { return nil }
            self = .custom(r: parts[0], g: parts[1], b: parts[2])
        }
    }

    var swiftUIColor: Color {
        switch self {
        case .checkerboard: Color(nsColor: .windowBackgroundColor)
        case .white: .white
        case .black: .black
        case .neutralGray: Color(nsColor: NSColor(srgbRed: 0.5, green: 0.5, blue: 0.5, alpha: 1))
        case .custom(let r, let g, let b):
            Color(.sRGB, red: Double(r) / 255, green: Double(g) / 255, blue: Double(b) / 255, opacity: 1)
        }
    }
}

struct SVGPreview: NSViewRepresentable {
    let svg: String
    let background: CanvasBackground
    var crop: CGRect? = nil
    var viewportSize: CGSize = .zero
    var fitSize: CGSize = .zero
    var zoom: CGFloat = 1
    var pan: CGPoint = .zero
    var wireframe: Bool = false
    var heatmapPNG: Data? = nil
    var heatmapOpacity: Double = 0.55
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var contrast

    private static let rootAttribute = /\s(width|height|viewBox)="([^"]*)"/
    private static let length = /([+-]?(?:\d*\.\d+|\d+\.?\d*)(?:[eE][+-]?\d+)?)(px|in|cm|mm|q|pt|pc)?/

    static func aspectRatio(of svg: String) -> CGFloat {
        // The sanitized SVG begins with its root tag, with any angle brackets in values escaped.
        let root = svg.prefix(while: { $0 != ">" })
        let attributes = Dictionary(root.matches(of: rootAttribute).map { ($0.1, $0.2) },
                                    uniquingKeysWith: { first, _ in first })
        if let width = attributes["width"].flatMap(pixelLength),
           let height = attributes["height"].flatMap(pixelLength) {
            return usableRatio(width / height) ?? 1
        }
        let bounds = attributes["viewBox"]?.split { $0 == "," || $0.isWhitespace }.compactMap { Double($0) }
        if let bounds, bounds.count == 4, bounds[2] > 0, bounds[3] > 0,
           let ratio = usableRatio(bounds[2] / bounds[3]) {
            return ratio
        }
        // An SVG without an intrinsic ratio uses the HTML replaced-element default.
        return 2
    }

    private static func usableRatio(_ ratio: Double) -> CGFloat? {
        ratio.isFinite && ratio > 0 ? CGFloat(ratio) : nil
    }

    private static func pixelLength(_ value: Substring) -> Double? {
        guard let match = value.trimmingCharacters(in: .whitespacesAndNewlines).wholeMatch(of: length),
              let number = Double(match.1), number.isFinite, number > 0 else { return nil }
        let factor: Double = switch match.2 {
        case "in": 96
        case "cm": 96 / 2.54
        case "mm": 96 / 25.4
        case "q": 96 / 101.6
        case "pt": 96 / 72
        case "pc": 16
        default: 1
        }
        return number * factor
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> WKWebView {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        configuration.defaultWebpagePreferences.allowsContentJavaScript = false
        let view = WKWebView(frame: .zero, configuration: configuration)
        view.navigationDelegate = context.coordinator
        view.allowsMagnification = false
        return view
    }

    func updateNSView(_ view: WKWebView, context: Context) {
        context.coordinator.update(
            view,
            svg: svg,
            crop: crop,
            background: background,
            viewportSize: viewportSize,
            fitSize: fitSize,
            zoom: zoom,
            pan: pan,
            wireframe: wireframe,
            heatmapPNG: heatmapPNG,
            heatmapOpacity: heatmapOpacity,
            colorScheme: colorScheme,
            increasedContrast: contrast == .increased
        )
    }

    static func dismantleNSView(_ view: WKWebView, coordinator: Coordinator) {
        coordinator.invalidate()
        view.navigationDelegate = nil
        view.stopLoading()
    }

    private static func cssColor(_ color: NSColor) -> String {
        let rgb = color.usingColorSpace(.sRGB) ?? .black
        return "rgba(\(Int((rgb.redComponent * 255).rounded())),\(Int((rgb.greenComponent * 255).rounded())),\(Int((rgb.blueComponent * 255).rounded())),\(rgb.alphaComponent))"
    }

    final class Coordinator: NSObject, WKNavigationDelegate {
        private struct Appearance: Equatable {
            let background: CanvasBackground
            let wireframe: Bool
            let colorScheme: ColorScheme
            let increasedContrast: Bool

            var scheme: String { colorScheme == .dark ? "dark" : "light" }

            var colors: (windowBackground: NSColor, stageBackground: NSColor, tile: NSColor, wireStroke: NSColor) {
                let name: NSAppearance.Name = if colorScheme == .dark {
                    increasedContrast ? .accessibilityHighContrastDarkAqua : .darkAqua
                } else {
                    increasedContrast ? .accessibilityHighContrastAqua : .aqua
                }
                let appearance = NSAppearance(named: name)
                var windowBg = NSColor.windowBackgroundColor
                appearance?.performAsCurrentDrawingAppearance {
                    windowBg = NSColor.windowBackgroundColor.usingColorSpace(.sRGB) ?? windowBg
                }
                let tile = (colorScheme == .dark ? NSColor.white : .black).withAlphaComponent(increasedContrast ? 0.20 : 0.095)
                let stageBg: NSColor
                let wireStroke: NSColor
                switch background {
                case .checkerboard:
                    stageBg = windowBg
                    wireStroke = colorScheme == .dark
                        ? NSColor(srgbRed: 0.38, green: 0.85, blue: 1, alpha: 1)
                        : NSColor(srgbRed: 0.05, green: 0.35, blue: 0.85, alpha: 1)
                case .white:
                    stageBg = .white
                    wireStroke = NSColor(srgbRed: 0.05, green: 0.35, blue: 0.85, alpha: 1)
                case .black:
                    stageBg = .black
                    wireStroke = NSColor(srgbRed: 0.38, green: 0.85, blue: 1, alpha: 1)
                case .neutralGray:
                    stageBg = NSColor(srgbRed: 0.5, green: 0.5, blue: 0.5, alpha: 1)
                    wireStroke = .white
                case .custom(let r, let g, let b):
                    stageBg = NSColor(srgbRed: CGFloat(r) / 255, green: CGFloat(g) / 255, blue: CGFloat(b) / 255, alpha: 1)
                    let lum = (0.2126 * Double(r) + 0.7152 * Double(g) + 0.0722 * Double(b)) / 255.0
                    wireStroke = lum < 0.5
                        ? NSColor(srgbRed: 0.38, green: 0.85, blue: 1, alpha: 1)
                        : NSColor(srgbRed: 0.05, green: 0.35, blue: 0.85, alpha: 1)
                }
                return (windowBg, stageBg, tile, wireStroke)
            }
        }

        private struct Layout: Equatable {
            let stageLeft: CGFloat
            let stageTop: CGFloat
            let stageWidth: CGFloat
            let stageHeight: CGFloat
            let crop: CGRect?
            let heatmapOpacity: Double

            var stageStyle: String {
                "left: \(stageLeft)px; top: \(stageTop)px; width: \(stageWidth)px; height: \(stageHeight)px;"
            }

            var artworkStyle: String {
                guard let crop else { return "" }
                let width = 100 / crop.width
                let height = 100 / crop.height
                return "width: \(width)%; height: \(height)%; left: \(-crop.minX * width)%; top: \(-crop.minY * height)%;"
            }
        }

        private struct Request: Equatable {
            let svg: String
            let heatmapPNG: Data?
            let layout: Layout
            let appearance: Appearance
        }

        private static let contentWorld = WKContentWorld.world(name: "SVGPreview")
        private static let updatePage = """
            if (appearance !== null) {
                const style = document.documentElement.style;
                style.colorScheme = appearance.scheme;
                style.setProperty('--window-bg', appearance.windowBackground);
                style.setProperty('--stage-bg', appearance.stageBackground);
                style.setProperty('--tile', appearance.tile);
                style.setProperty('--wire-stroke', appearance.wireStroke);
                document.getElementById('stage').classList.toggle('checkerboard', appearance.checkerboard);
                document.body.classList.toggle('wireframe', appearance.wireframe);
            }
            const stage = document.getElementById('stage');
            if (stageStyle !== null) stage.style.cssText = stageStyle;
            const artwork = document.getElementById('artwork');
            if (svgText !== null) {
                let inserted = false;
                try {
                    const parser = new DOMParser();
                    const parsed = parser.parseFromString(svgText, 'image/svg+xml');
                    const root = parsed && parsed.documentElement;
                    if (root && root.localName === 'svg' && !parsed.querySelector('parsererror')) {
                        const imported = document.importNode(root, true);
                        if (!imported.getAttribute('viewBox')) {
                            const w = parseFloat(imported.getAttribute('width')) || 2048;
                            const h = parseFloat(imported.getAttribute('height')) || 2048;
                            if (w > 0 && h > 0) imported.setAttribute('viewBox', '0 0 ' + w + ' ' + h);
                        }
                        imported.setAttribute('width', '100%');
                        imported.setAttribute('height', '100%');
                        if (!imported.getAttribute('preserveAspectRatio')) {
                            imported.setAttribute('preserveAspectRatio', hasCrop ? 'none' : 'xMidYMid meet');
                        }
                        artwork.replaceChildren(imported);
                        inserted = true;
                    }
                } catch (e) {}
                if (!inserted) {
                    const image = new Image();
                    image.alt = '';
                    image.src = 'data:image/svg+xml;base64,' + svgBase64;
                    await image.decode().catch(() => {});
                    artwork.replaceChildren(image);
                }
            }
            const svgEl = artwork.firstElementChild;
            if (svgEl && svgEl.localName === 'svg') {
                svgEl.setAttribute('preserveAspectRatio', hasCrop ? 'none' : 'xMidYMid meet');
            }
            if (artworkStyle !== null) artwork.style.cssText = artworkStyle;
            const heatmap = document.getElementById('heatmap');
            if (heatmapData !== null) {
                if (heatmapData === '') {
                    heatmap.removeAttribute('src');
                    heatmap.style.display = 'none';
                } else {
                    heatmap.src = 'data:image/png;base64,' + heatmapData;
                    heatmap.style.display = 'block';
                }
            }
            heatmap.style.opacity = heatmapOpacity;
            heatmap.style.cssText = (artwork.style.cssText || '') + '; opacity: ' + heatmapOpacity + '; display: ' + (heatmap.getAttribute('src') ? 'block' : 'none') + ';';
            """

        private var latest: Request?
        private var submitted: Request?
        private var navigation: WKNavigation?
        private var isReady = false
        private var isRendering = false
        private var recovered = false

        func update(
            _ view: WKWebView,
            svg: String,
            crop: CGRect?,
            background: CanvasBackground,
            viewportSize: CGSize,
            fitSize: CGSize,
            zoom: CGFloat,
            pan: CGPoint,
            wireframe: Bool,
            heatmapPNG: Data?,
            heatmapOpacity: Double,
            colorScheme: ColorScheme,
            increasedContrast: Bool
        ) {
            let vw = max(1, viewportSize.width)
            let vh = max(1, viewportSize.height)
            let fw = fitSize.width > 0 ? fitSize.width : vw
            let fh = fitSize.height > 0 ? fitSize.height : vh
            let stageW = max(1, fw * zoom)
            let stageH = max(1, fh * zoom)
            let stageLeft = (vw - stageW) * 0.5 + vw * pan.x
            let stageTop = (vh - stageH) * 0.5 + vh * pan.y

            let request = Request(
                svg: svg,
                heatmapPNG: heatmapPNG,
                layout: Layout(
                    stageLeft: stageLeft,
                    stageTop: stageTop,
                    stageWidth: stageW,
                    stageHeight: stageH,
                    crop: crop,
                    heatmapOpacity: heatmapOpacity
                ),
                appearance: Appearance(
                    background: background,
                    wireframe: wireframe,
                    colorScheme: colorScheme,
                    increasedContrast: increasedContrast
                )
            )
            guard request != latest else { return }
            latest = request
            if navigation == nil {
                loadPage(in: view, appearance: request.appearance)
            } else {
                renderNext(in: view)
            }
        }

        func invalidate() {
            navigation = nil
            latest = nil
            submitted = nil
            isReady = false
            isRendering = false
        }

        private func loadPage(in view: WKWebView, appearance: Appearance) {
            isReady = false
            isRendering = false
            submitted = nil
            let colors = appearance.colors
            view.underPageBackgroundColor = colors.windowBackground
            let stageClass = appearance.background == .checkerboard ? "checkerboard" : ""
            let bodyClass = appearance.wireframe ? "wireframe" : ""
            navigation = view.loadHTMLString("""
                <!doctype html>
                <html><head><meta charset="utf-8">
                <meta http-equiv="Content-Security-Policy" content="default-src 'none'; img-src data:; style-src 'unsafe-inline'; base-uri 'none'; form-action 'none'">
                <style>
                  :root {
                    color-scheme: \(appearance.scheme);
                    --window-bg: \(SVGPreview.cssColor(colors.windowBackground));
                    --stage-bg: \(SVGPreview.cssColor(colors.stageBackground));
                    --tile: \(SVGPreview.cssColor(colors.tile));
                    --wire-stroke: \(SVGPreview.cssColor(colors.wireStroke));
                  }
                  html, body { margin: 0; width: 100%; height: 100%; overflow: hidden; background-color: var(--window-bg); }
                  #stage { position: absolute; overflow: hidden; background-color: var(--stage-bg); }
                  #stage.checkerboard {
                    background-image: conic-gradient(var(--tile) 25%, transparent 0 50%, var(--tile) 0 75%, transparent 0);
                    background-size: 16px 16px;
                  }
                  #artwork { position: absolute; inset: 0; width: 100%; height: 100%; }
                  #artwork > svg, #artwork > img { display: block; width: 100%; height: 100%; }
                  #artwork > img { object-fit: contain; }
                  #heatmap { position: absolute; inset: 0; width: 100%; height: 100%; object-fit: fill; pointer-events: none; image-rendering: pixelated; display: none; }
                  body.wireframe #artwork svg :is(path, rect, circle, ellipse, line, polyline, polygon, text, tspan) {
                    fill: none !important;
                    stroke: var(--wire-stroke) !important;
                    stroke-width: 1.25px !important;
                    vector-effect: non-scaling-stroke !important;
                    opacity: 1 !important;
                  }
                </style></head>
                <body class="\(bodyClass)"><div id="stage" class="\(stageClass)"><div id="artwork"></div><img id="heatmap" alt=""/></div></body>
                </html>
                """, baseURL: nil)
        }

        private func renderNext(in view: WKWebView) {
            guard let navigation, isReady, !isRendering, let latest, latest != submitted else { return }
            var arguments: [String: Any] = [
                "svgText": NSNull(),
                "svgBase64": "",
                "hasCrop": latest.layout.crop != nil,
                "stageStyle": NSNull(),
                "artworkStyle": latest.layout.artworkStyle,
                "appearance": NSNull(),
                "heatmapData": NSNull(),
                "heatmapOpacity": latest.layout.heatmapOpacity
            ]

            if latest.svg != submitted?.svg {
                arguments["svgText"] = latest.svg
                arguments["svgBase64"] = Data(latest.svg.utf8).base64EncodedString()
            }
            if latest.layout.stageStyle != submitted?.layout.stageStyle {
                arguments["stageStyle"] = latest.layout.stageStyle
            }
            if latest.heatmapPNG != submitted?.heatmapPNG {
                arguments["heatmapData"] = latest.heatmapPNG?.base64EncodedString() ?? ""
            }
            if latest.appearance != submitted?.appearance {
                let appearance = latest.appearance
                let colors = appearance.colors
                view.underPageBackgroundColor = colors.windowBackground
                arguments["appearance"] = [
                    "scheme": appearance.scheme,
                    "checkerboard": appearance.background == .checkerboard,
                    "wireframe": appearance.wireframe,
                    "windowBackground": SVGPreview.cssColor(colors.windowBackground),
                    "stageBackground": SVGPreview.cssColor(colors.stageBackground),
                    "tile": SVGPreview.cssColor(colors.tile),
                    "wireStroke": SVGPreview.cssColor(colors.wireStroke)
                ]
            }

            submitted = latest
            isRendering = true
            view.callAsyncJavaScript(Self.updatePage, arguments: arguments, in: nil, in: Self.contentWorld) { [weak self, weak view] _ in
                guard let self, let view, self.navigation === navigation else { return }
                self.isRendering = false
                self.renderNext(in: view)
            }
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            guard let navigation, navigation === self.navigation else { return }
            isReady = true
            renderNext(in: webView)
        }

        func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
            guard navigation != nil, let latest else { return }
            navigation = nil
            if !recovered {
                recovered = true
                loadPage(in: webView, appearance: latest.appearance)
            }
        }

        func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
            action.targetFrame?.isMainFrame == true && action.request.url?.absoluteString == "about:blank" ? .allow : .cancel
        }
    }
}
