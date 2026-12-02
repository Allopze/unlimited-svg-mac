import SwiftUI
import WebKit

struct SVGPreview: NSViewRepresentable {
    let svg: String
    let checkerboard: Bool

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> WKWebView {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        configuration.defaultWebpagePreferences.allowsContentJavaScript = false
        let view = WKWebView(frame: .zero, configuration: configuration)
        view.navigationDelegate = context.coordinator
        view.setAccessibilityLabel("SVG")
        return view
    }

    func updateNSView(_ view: WKWebView, context: Context) {
        guard context.coordinator.svg != svg || context.coordinator.checkerboard != checkerboard else { return }
        context.coordinator.svg = svg
        context.coordinator.checkerboard = checkerboard
        let image = Data(svg.utf8).base64EncodedString()
        let grid = checkerboard ? """
            background-image: conic-gradient(var(--tile) 25%, transparent 0 50%, var(--tile) 0 75%, transparent 0);
            background-size: 20px 20px;
            """ : ""
        view.loadHTMLString("""
            <!doctype html>
            <html><head><meta charset="utf-8">
            <meta http-equiv="Content-Security-Policy" content="default-src 'none'; img-src data:; style-src 'unsafe-inline'; base-uri 'none'; form-action 'none'">
            <style>
              :root { color-scheme: light dark; --tile: #ededed; }
              @media(prefers-color-scheme: dark) { :root { --tile: #292929; } }
              html,body { margin: 0; height: 100%; overflow: hidden; }
              body { display: grid; place-items: center; background-color: Canvas; \(grid) }
              img { width: 100%; height: 100%; min-height: 0; object-fit: contain; }
            </style></head><body><img alt="SVG" src="data:image/svg+xml;base64,\(image)"></body></html>
            """, baseURL: nil)
    }

    final class Coordinator: NSObject, WKNavigationDelegate {
        var svg: String?
        var checkerboard: Bool?

        func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
            action.targetFrame?.isMainFrame == true && action.request.url?.absoluteString == "about:blank" ? .allow : .cancel
        }
    }
}
