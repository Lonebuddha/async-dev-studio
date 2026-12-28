import SwiftUI
import UniformTypeIdentifiers
import WebKit

struct HTMLPreview: View {
    @ObservedObject var document: EditorDocument
    @State private var renderedText: String?

    var body: some View {
        let text = document.text
        HTMLPreviewSurface(document: document, text: renderedText ?? text)
            .task(id: text) {
                if renderedText != nil {
                    do { try await Task.sleep(for: .milliseconds(150)) }
                    catch { return }
                }
                guard !Task.isCancelled else { return }
                renderedText = text
            }
    }
}

private struct HTMLPreviewSurface: NSViewRepresentable {
    let document: EditorDocument
    let text: String

    func makeNSView(context: Context) -> HTMLPreviewHost {
        HTMLPreviewHost(webView: document.htmlPreview.webView)
    }

    func updateNSView(_ host: HTMLPreviewHost, context: Context) {
        document.htmlPreview.page.load(text, file: document.url, in: host.webView)
    }
}

final class HTMLPreviewHost: NSView {
    let webView: WKWebView

    init(webView: WKWebView) {
        self.webView = webView
        super.init(frame: webView.frame)
        webView.autoresizingMask = []
        addSubview(webView)
    }

    required init?(coder: NSCoder) { return nil }

    override func layout() {
        super.layout()
        if !bounds.isEmpty && webView.frame != bounds { webView.frame = bounds }
    }
}

/// Serves the unsaved document and its relative assets to WebKit without writing
/// a copy of the document to disk or granting access outside its folder.
@MainActor
final class HTMLPreviewPage: NSObject, WKURLSchemeHandler {
    private static let scheme = "studio-html-preview"
    private var text: String?
    private var file: URL?

    func makePreview() -> (page: HTMLPreviewPage, webView: WKWebView) {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        configuration.setURLSchemeHandler(self, forURLScheme: Self.scheme)
        let webView = WKWebView(frame: .zero, configuration: configuration)
        webView.setAccessibilityLabel("HTML preview")
        return (self, webView)
    }

    func load(_ text: String, file: URL, in webView: WKWebView) {
        guard self.text != text || self.file != file else { return }
        self.text = text
        self.file = file
        var address = URLComponents()
        address.scheme = Self.scheme
        address.host = "document"
        address.path = "/" + file.lastPathComponent
        if let url = address.url {
            webView.load(URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData))
        }
    }

    func webView(_ webView: WKWebView, start task: WKURLSchemeTask) {
        guard let address = task.request.url, address.host == "document", let file, let text else {
            task.didFailWithError(URLError(.badURL))
            return
        }
        do {
            let isDocument = address.path == "/" + file.lastPathComponent
            let data: Data
            let type: String
            if isDocument {
                data = Data(text.utf8)
                type = "text/html"
            } else {
                let folder = file.deletingLastPathComponent().resolvingSymlinksInPath()
                let asset = folder.appendingPathComponent(String(address.path.dropFirst())).standardizedFileURL.resolvingSymlinksInPath()
                let prefix = folder.path == "/" ? "/" : folder.path + "/"
                guard asset.path.hasPrefix(prefix),
                      try asset.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else {
                    throw URLError(.fileDoesNotExist)
                }
                data = try Data(contentsOf: asset, options: .mappedIfSafe)
                type = UTType(filenameExtension: asset.pathExtension)?.preferredMIMEType ?? "application/octet-stream"
            }
            task.didReceive(URLResponse(url: address, mimeType: type, expectedContentLength: data.count,
                                        textEncodingName: isDocument ? "utf-8" : nil))
            task.didReceive(data)
            task.didFinish()
        } catch { task.didFailWithError(error) }
    }

    func webView(_ webView: WKWebView, stop task: WKURLSchemeTask) {}
}
