import AppKit
import WebKit

/// A picture of a page on this Mac — a dev server on localhost — the way a
/// phone would lay it out, for a phone that cannot reach it.
///
/// WebKit renders it in a view that is never put on screen: nothing flashes
/// on the Mac, and no browser has to be started and cleaned up after.
final class PageSnapshot: NSObject, WKNavigationDelegate {
    private static var running: Set<PageSnapshot> = []

    private let web: WKWebView
    private var done: ((Data?, String?) -> Void)?

    /// Calls `done` on the main queue with a PNG, or with why there is none.
    static func take(_ url: URL, width: CGFloat, done: @escaping (Data?, String?) -> Void) {
        let snapshot = PageSnapshot(url: url, width: width, done: done)
        running.insert(snapshot)
        // A page that never finishes loading still gets an answer.
        DispatchQueue.main.asyncAfter(deadline: .now() + 25) { [weak snapshot] in
            snapshot?.finish(nil, "The page took too long to load.")
        }
    }

    private init(url: URL, width: CGFloat, done: @escaping (Data?, String?) -> Void) {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        web = WKWebView(frame: NSRect(x: 0, y: 0, width: width, height: 900), configuration: config)
        if width < 700 {
            web.customUserAgent = "Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) AppleWebKit/605.1.15 "
                + "(KHTML, like Gecko) Version/18.0 Mobile/15E148 Safari/604.1"
        }
        self.done = done
        super.init()
        web.navigationDelegate = self
        web.load(URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 20))
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        // A moment for scripts to draw what they draw after load.
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak self] in
            guard let self else { return }
            let measure = "Math.max(document.documentElement.scrollHeight, document.body ? document.body.scrollHeight : 0)"
            self.web.evaluateJavaScript(measure) { value, _ in
                let height = min(max(CGFloat((value as? NSNumber)?.doubleValue ?? 900), 200), 10_000)
                self.web.setFrameSize(NSSize(width: self.web.frame.width, height: height))
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                    let config = WKSnapshotConfiguration()
                    config.rect = NSRect(x: 0, y: 0, width: self.web.frame.width, height: height)
                    self.web.takeSnapshot(with: config) { image, error in
                        guard let image, let tiff = image.tiffRepresentation,
                              let png = NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:]) else {
                            return self.finish(nil, error?.localizedDescription ?? "Could not take the picture.")
                        }
                        self.finish(png, nil)
                    }
                }
            }
        }
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        finish(nil, error.localizedDescription)
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        finish(nil, "Nothing answers there: \(error.localizedDescription)")
    }

    private func finish(_ png: Data?, _ problem: String?) {
        guard let done else { return }
        self.done = nil
        web.stopLoading()
        web.navigationDelegate = nil
        done(png, problem)
        Self.running.remove(self)
    }
}
