import AppKit
import KSSCore
import WebKit

/// Loads a web page like Safari would (scripts on, so pages that build themselves work), but in a
/// private session that keeps no cookies, and lets Mozilla Readability find the article in it.
@MainActor
final class WebArticleFetcher: NSObject, WKNavigationDelegate {
    enum FetchError: LocalizedError {
        case noArticle, timeout, notWeb, http(Int)
        var errorDescription: String? {
            switch self {
            case .noArticle: return L("Auf dieser Seite wurde kein Artikel gefunden.")
            case .timeout: return L("Die Seite hat zu lange gebraucht.")
            case .notWeb: return L("Das ist keine Webseite.")
            case .http(let code): return L("Die Seite antwortet mit Fehler %ld.", code)
            }
        }
    }

    private var loaded: CheckedContinuation<Void, Error>?
    private var status = 200

    /// The article, or a PDF that is already a document (sent as it is).
    enum Result {
        case article(ReaderArticle)
        case pdf(Data, title: String)
    }

    static func fetch(_ url: URL) async throws -> Result {
        guard let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" else { throw FetchError.notWeb }
        if url.pathExtension.lowercased() == "pdf" {
            let (data, response) = try await URLSession.shared.data(from: url)
            if let http = response as? HTTPURLResponse, http.statusCode >= 400 { throw FetchError.http(http.statusCode) }
            if data.starts(with: Array("%PDF".utf8)) {
                return .pdf(data, title: url.deletingPathExtension().lastPathComponent.removingPercentEncoding ?? "PDF")
            }
        }
        return try await WebArticleFetcher().run(url, html: nil)
    }

    /// The same for HTML at hand (self-test).
    static func extract(html: String, baseURL: URL) async throws -> ReaderArticle {
        guard case .article(let a) = try await WebArticleFetcher().run(baseURL, html: html) else { throw FetchError.noArticle }
        return a
    }

    private static let readability: String? = Bundle.main.url(forResource: "Readability", withExtension: "js")
        .flatMap { try? String(contentsOf: $0, encoding: .utf8) }

    private func run(_ url: URL, html: String?) async throws -> Result {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()   // no cookies or storage stay behind
        config.mediaTypesRequiringUserActionForPlayback = .all
        let web = WKWebView(frame: NSRect(x: 0, y: 0, width: 1024, height: 1400), configuration: config)
        web.navigationDelegate = self
        web.customUserAgent = nil
        let timeout = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 35_000_000_000)
            self?.loaded?.resume(throwing: FetchError.timeout); self?.loaded = nil
        }
        defer { timeout.cancel() }
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
            loaded = c
            if let html { web.loadHTMLString(html, baseURL: url) } else { web.load(URLRequest(url: url, timeoutInterval: 30)) }
        }
        if status >= 400 { throw FetchError.http(status) }
        // pages that fill themselves in after loading
        if html == nil { try? await Task.sleep(nanoseconds: 1_200_000_000) }
        guard let readability = Self.readability else { throw FetchError.noArticle }
        let script = readability + """

        const doc = document.cloneNode(true);
        const r = new Readability(doc, { charThreshold: 250, keepClasses: false }).parse();
        if (!r || !r.content) { return null; }
        return JSON.stringify({ title: r.title || document.title || '', byline: r.byline || '', site: r.siteName || '',
                                excerpt: r.excerpt || '', published: r.publishedTime || '', content: r.content,
                                url: document.location.href });
        """
        // in its own world: the page's scripts can't see or change it
        let raw = try await web.callAsyncJavaScript(script, arguments: [:], in: nil, contentWorld: .defaultClient)
        guard let json = raw as? String, let data = json.data(using: .utf8),
              let obj = try JSONSerialization.jsonObject(with: data) as? [String: String],
              let content = obj["content"], !content.isEmpty else { throw FetchError.noArticle }
        func value(_ k: String) -> String? { obj[k].flatMap { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : $0 } }
        let final = value("url").flatMap(URL.init(string:)) ?? url
        let title = value("title").map { ReadingPlan.cleanTitle($0, siteName: value("site"), url: final) }
        return .article(ReaderArticle(title: title.flatMap { $0.isEmpty ? nil : $0 } ?? ReadingPlan.site(of: final), byline: value("byline"),
                                      siteName: value("site"), excerpt: value("excerpt"), published: value("published"),
                                      content: content, url: final))
    }

    func webView(_ webView: WKWebView, decidePolicyFor navigationResponse: WKNavigationResponse) async -> WKNavigationResponsePolicy {
        if navigationResponse.isForMainFrame, let http = navigationResponse.response as? HTTPURLResponse { status = http.statusCode }
        return .allow
    }

    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction) async -> WKNavigationActionPolicy {
        // only web pages – no app links, downloads or pop-ups
        guard let s = navigationAction.request.url?.scheme?.lowercased() else { return .cancel }
        return ["http", "https", "about", "data", "blob"].contains(s) ? .allow : .cancel
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { loaded?.resume(); loaded = nil }
    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        loaded?.resume(throwing: error); loaded = nil
    }
    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        loaded?.resume(throwing: error); loaded = nil
    }
}
