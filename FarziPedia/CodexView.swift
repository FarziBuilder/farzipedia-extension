import SwiftUI
@preconcurrency import WebKit

/// Renders a saved codex with the extension's own result page (Web/result.*).
struct CodexView: View {
    @EnvironmentObject private var store: CodexStore
    let id: String

    @StateObject private var page = CodexPage()
    @State private var shareItem: ShareItem?

    var body: some View {
        WebViewHost(webView: page.webView)
            .ignoresSafeArea(edges: .bottom)
            .background(Theme.parchment)
            .navigationTitle("")
            .navigationBarTitleDisplayMode(.inline)
            .toolbarBackground(Theme.parchment, for: .navigationBar)
            .toolbar {
                ToolbarItem(placement: .principal) { Wordmark(size: 18) }
                ToolbarItem(placement: .topBarTrailing) {
                    Menu {
                        Button("Share as PDF", systemImage: "doc.richtext") {
                            Task { if let url = await page.exportPDF() { shareItem = ShareItem(url: url) } }
                        }
                        Button("Share as Markdown", systemImage: "doc.plaintext") {
                            Task { if let url = await page.exportMarkdown() { shareItem = ShareItem(url: url) } }
                        }
                        if let s = store.summary(id) {
                            if let pub = s.publicURL, let url = URL(string: pub) {
                                Link(destination: url) { Label("Open on farzipedia.com", systemImage: "globe") }
                            }
                            if let url = URL(string: s.videoURL) {
                                Link(destination: url) { Label("Watch on YouTube", systemImage: "play.rectangle") }
                            }
                        }
                    } label: {
                        Image(systemName: "square.and.arrow.up")
                    }
                }
            }
            .sheet(item: $shareItem) { item in
                ActivityView(items: [item.url])
            }
            .onAppear {
                if let json = store.jobJSON(id) { page.load(jobJSON: json) }
            }
    }
}

private struct ShareItem: Identifiable {
    let url: URL
    var id: URL { url }
}

@MainActor
final class CodexPage: NSObject, ObservableObject, WKNavigationDelegate {
    let webView: WKWebView
    private var pendingJSON: String?
    private var title = "codex"

    override init() {
        webView = WKWebView(frame: .zero)
        webView.isOpaque = false
        webView.backgroundColor = UIColor(Theme.parchment)
        super.init()
        webView.navigationDelegate = self
    }

    func load(jobJSON: String) {
        guard pendingJSON == nil, let html = Bundle.main.url(forResource: "result", withExtension: "html") else { return }
        pendingJSON = jobJSON
        webView.loadFileURL(html, allowingReadAccessTo: html.deletingLastPathComponent())
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        guard let json = pendingJSON else { return }
        webView.callAsyncJavaScript("return window.fpRender(job);", arguments: ["job": json], in: nil, in: .page) { [weak self] result in
            if case .success(let t) = result, let t = t as? String { self?.title = t }
        }
    }

    // Links inside the codex (e.g. "Watch on YouTube") open outside the app.
    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                 decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        if let url = action.request.url, action.navigationType == .linkActivated,
           url.scheme == "http" || url.scheme == "https" {
            UIApplication.shared.open(url)
            decisionHandler(.cancel)
            return
        }
        decisionHandler(.allow)
    }

    func exportMarkdown() async -> URL? {
        let md: String? = await withCheckedContinuation { cont in
            webView.callAsyncJavaScript("return window.fpMarkdown();", arguments: [:], in: nil, in: .page) { result in
                if case .success(let v) = result { cont.resume(returning: v as? String) }
                else { cont.resume(returning: nil) }
            }
        }
        guard let md else { return nil }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(slug).md")
        do { try md.write(to: url, atomically: true, encoding: .utf8) } catch { return nil }
        return url
    }

    /// Paginated A4 PDF using the page's print stylesheet.
    func exportPDF() async -> URL? {
        let renderer = UIPrintPageRenderer()
        renderer.addPrintFormatter(webView.viewPrintFormatter(), startingAtPageAt: 0)
        let paper = CGRect(x: 0, y: 0, width: 595.2, height: 841.8)
        renderer.setValue(paper, forKey: "paperRect")
        renderer.setValue(paper.insetBy(dx: 40, dy: 44), forKey: "printableRect")

        let data = NSMutableData()
        UIGraphicsBeginPDFContextToData(data, paper, nil)
        renderer.prepare(forDrawingPages: NSRange(location: 0, length: renderer.numberOfPages))
        for i in 0..<renderer.numberOfPages {
            UIGraphicsBeginPDFPage()
            renderer.drawPage(at: i, in: UIGraphicsGetPDFContextBounds())
        }
        UIGraphicsEndPDFContext()

        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(slug).pdf")
        do { try data.write(to: url) } catch { return nil }
        return url
    }

    private var slug: String {
        let cleaned = title.components(separatedBy: CharacterSet.alphanumerics.union(.whitespaces).inverted).joined()
            .trimmingCharacters(in: .whitespaces)
            .components(separatedBy: .whitespaces).filter { !$0.isEmpty }.joined(separator: "-")
            .lowercased()
        return cleaned.isEmpty ? "codex" : String(cleaned.prefix(80))
    }
}

struct ActivityView: UIViewControllerRepresentable {
    let items: [Any]
    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: items, applicationActivities: nil)
    }
    func updateUIViewController(_ vc: UIActivityViewController, context: Context) {}
}
