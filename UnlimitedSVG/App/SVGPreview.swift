import SwiftUI
import WebKit

struct SVGPreview: NSViewRepresentable {
    let svg: String
    let checkerboard: Bool
    var crop: CGRect? = nil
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
        context.coordinator.update(view, svg: svg, crop: crop, checkerboard: checkerboard,
                                   colorScheme: colorScheme, increasedContrast: contrast == .increased)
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
            let checkerboard: Bool
            let colorScheme: ColorScheme
            let increasedContrast: Bool

            var scheme: String { colorScheme == .dark ? "dark" : "light" }

            var colors: (background: NSColor, tile: NSColor) {
                let name: NSAppearance.Name = if colorScheme == .dark {
                    increasedContrast ? .accessibilityHighContrastDarkAqua : .darkAqua
                } else {
                    increasedContrast ? .accessibilityHighContrastAqua : .aqua
                }
                let appearance = NSAppearance(named: name)
                var background = NSColor.windowBackgroundColor
                appearance?.performAsCurrentDrawingAppearance {
                    background = NSColor.windowBackgroundColor.usingColorSpace(.sRGB) ?? background
                }
                let tile = (colorScheme == .dark ? NSColor.white : .black).withAlphaComponent(increasedContrast ? 0.20 : 0.095)
                return (background, tile)
            }
        }

        private struct Request: Equatable {
            let svg: String
            let crop: CGRect?
            let appearance: Appearance

            var imageStyle: String {
                guard let crop else { return "" }
                // Map the input bounds inside the model canvas onto the preview viewport.
                let width = 100 / crop.width, height = 100 / crop.height
                return "width: \(width)%; height: \(height)%; left: \(-crop.minX * width)%; top: \(-crop.minY * height)%; object-fit: fill;"
            }
        }

        private static let contentWorld = WKContentWorld.world(name: "SVGPreview")
        private static let updatePage = """
            if (appearance !== null) {
                const style = document.documentElement.style;
                style.colorScheme = appearance.scheme;
                style.setProperty('--background', appearance.background);
                style.setProperty('--tile', appearance.tile);
                document.body.classList.toggle('checkerboard', appearance.checkerboard);
            }
            const artwork = document.getElementById('artwork');
            if (imageData !== null) {
                const image = new Image();
                image.alt = '';
                image.src = 'data:image/svg+xml;base64,' + imageData;
                await image.decode();
                artwork.replaceChildren(image);
            }
            if (artwork.firstElementChild) artwork.firstElementChild.style.cssText = imageStyle;
            """

        private var latest: Request?
        private var submitted: Request?
        private var navigation: WKNavigation?
        private var isReady = false
        private var isRendering = false
        private var recovered = false

        func update(_ view: WKWebView, svg: String, crop: CGRect?, checkerboard: Bool,
                    colorScheme: ColorScheme, increasedContrast: Bool) {
            let request = Request(svg: svg, crop: crop, appearance: Appearance(
                checkerboard: checkerboard, colorScheme: colorScheme, increasedContrast: increasedContrast
            ))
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
            view.underPageBackgroundColor = colors.background
            navigation = view.loadHTMLString("""
                <!doctype html>
                <html><head><meta charset="utf-8">
                <meta http-equiv="Content-Security-Policy" content="default-src 'none'; img-src data:; style-src 'unsafe-inline'; base-uri 'none'; form-action 'none'">
                <style>
                  :root {
                    color-scheme: \(appearance.scheme);
                    --background: \(SVGPreview.cssColor(colors.background));
                    --tile: \(SVGPreview.cssColor(colors.tile));
                  }
                  html,body,#artwork { margin: 0; width: 100%; height: 100%; overflow: hidden; }
                  body { background-color: var(--background); }
                  body.checkerboard {
                    background-image: conic-gradient(var(--tile) 25%, transparent 0 50%, var(--tile) 0 75%, transparent 0);
                    background-size: 16px 16px;
                  }
                  img { position: absolute; inset: 0 auto auto 0; width: 100%; height: 100%; object-fit: contain; }
                </style></head><body class="\(appearance.checkerboard ? "checkerboard" : "")"><div id="artwork"></div></body></html>
                """, baseURL: nil)
        }

        private func renderNext(in view: WKWebView) {
            guard let navigation, isReady, !isRendering, let latest, latest != submitted else { return }
            var arguments: [String: Any] = ["imageData": NSNull(), "appearance": NSNull(), "imageStyle": latest.imageStyle]
            if latest.svg != submitted?.svg {
                arguments["imageData"] = Data(latest.svg.utf8).base64EncodedString()
            }
            if latest.appearance != submitted?.appearance {
                let appearance = latest.appearance
                let colors = appearance.colors
                view.underPageBackgroundColor = colors.background
                arguments["appearance"] = [
                    "scheme": appearance.scheme,
                    "checkerboard": appearance.checkerboard,
                    "background": SVGPreview.cssColor(colors.background),
                    "tile": SVGPreview.cssColor(colors.tile)
                ]
            }
            // Keep one render in flight. Updates replace the pending request while it decodes.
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
