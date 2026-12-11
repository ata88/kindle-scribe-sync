import AppKit
import CoreText
import KSSCore
import WebKit

/// Lays a sermon's HTML out in an off-screen web view at the Scribe's text width, cuts it into
/// pages between blocks and puts each page on a Scribe-sized PDF page with margins, ruled note
/// lines (if wanted) and a footer.
@MainActor
final class SermonPDF: NSObject, WKNavigationDelegate {
    enum RenderError: LocalizedError {
        case layout(String)
        var errorDescription: String? {
            switch self {
            case .layout(let d): return L("PDF konnte nicht erstellt werden: %@", d)
            }
        }
    }

    private var loaded: CheckedContinuation<Void, Error>?

    struct Output {
        var data: Data
        var pages: Int
    }

    /// `prepare` runs before the layout is measured; `baseURL` resolves pictures of a web page.
    /// With `pageScripts` off nothing in the HTML itself can run (web pages).
    static func render(html: String, layout: SermonLayout, footer: String, ruledMargin: Bool,
                       prepare: String? = nil, baseURL: URL? = nil, pageScripts: Bool = true) async throws -> Output {
        let r = SermonPDF()
        return try await r.run(html: html, layout: layout, footer: footer, ruledMargin: ruledMargin,
                               prepare: prepare, baseURL: baseURL, pageScripts: pageScripts)
    }

    private func run(html: String, layout: SermonLayout, footer: String, ruledMargin: Bool,
                     prepare: String?, baseURL: URL?, pageScripts: Bool) async throws -> Output {
        let width = ScribePage.contentWidth(layout.margin)
        let config = WKWebViewConfiguration()
        config.suppressesIncrementalRendering = true
        config.defaultWebpagePreferences.allowsContentJavaScript = pageScripts
        if baseURL != nil { config.websiteDataStore = .nonPersistent() }
        let web = WKWebView(frame: NSRect(x: 0, y: 0, width: width, height: 1000), configuration: config)
        web.navigationDelegate = self
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
            loaded = c
            web.loadHTMLString(html, baseURL: baseURL)
        }
        if let prepare {
            _ = try? await web.callAsyncJavaScript(prepare, arguments: [:], in: nil, contentWorld: .defaultClient)
        }
        // fonts and layout settled; measure every block and its lines
        let script = """
        if (document.fonts && document.fonts.ready) { await document.fonts.ready; }
        const out = [];
        for (const el of document.querySelectorAll('.blk')) {
          const r = el.getBoundingClientRect();
          let lines = [];
          if (r.height > 120) {
            const range = document.createRange();
            range.selectNodeContents(el);
            const seen = new Set();
            for (const rect of range.getClientRects()) {
              const b = Math.round((rect.bottom + window.scrollY) * 10) / 10;
              if (!seen.has(b)) { seen.add(b); lines.push(b); }
            }
          }
          out.push([r.top + window.scrollY, r.bottom + window.scrollY, el.classList.contains('h') ? 1 : 0, lines]);
        }
        return [Math.ceil(document.documentElement.scrollHeight), out];
        """
        guard let result = try await web.callAsyncJavaScript(script, arguments: [:], in: nil, contentWorld: pageScripts ? .page : .defaultClient) as? [Any],
              let total = (result.first as? NSNumber)?.doubleValue, let raw = result.last as? [[Any]] else {
            throw RenderError.layout("measure")
        }
        let blocks = raw.compactMap { a -> SermonPagination.Block? in
            guard a.count == 4, let t = (a[0] as? NSNumber)?.doubleValue, let b = (a[1] as? NSNumber)?.doubleValue else { return nil }
            let lines = (a[3] as? [Any] ?? []).compactMap { ($0 as? NSNumber)?.doubleValue }
            return SermonPagination.Block(top: t, bottom: b, isHeading: (a[2] as? NSNumber)?.intValue == 1, lineBottoms: lines)
        }
        web.frame = NSRect(x: 0, y: 0, width: width, height: max(total, 100))
        let ranges = SermonPagination.pages(blocks, total: total, pageHeight: ScribePage.contentHeight)

        // render each page's slice, then place it on a Scribe page
        let out = NSMutableData()
        var box = CGRect(x: 0, y: 0, width: ScribePage.width, height: ScribePage.height)
        guard let consumer = CGDataConsumer(data: out as CFMutableData),
              let ctx = CGContext(consumer: consumer, mediaBox: &box, nil) else { throw RenderError.layout("context") }
        for (n, range) in ranges.enumerated() {
            let cfg = WKPDFConfiguration()
            cfg.rect = CGRect(x: 0, y: range.0, width: width, height: max(1, range.1 - range.0))
            let slice = try await web.pdf(configuration: cfg)
            ctx.beginPDFPage(nil)
            ctx.setFillColor(NSColor.white.cgColor)
            ctx.fill(box)
            if let doc = CGPDFDocument(CGDataProvider(data: slice as CFData)!), let page = doc.page(at: 1) {
                let media = page.getBoxRect(.mediaBox)
                ctx.saveGState()
                // top-left of the slice at the top-left of the text area
                ctx.translateBy(x: ScribePage.left, y: ScribePage.height - ScribePage.top - media.height)
                ctx.drawPDFPage(page)
                ctx.restoreGState()
            }
            if ruledMargin { drawMarginLines(ctx, margin: layout.margin) }
            drawFooter(ctx, text: footer, page: n + 1, of: ranges.count)
            ctx.endPDFPage()
        }
        ctx.closePDF()
        return Output(data: out as Data, pages: ranges.count)
    }

    /// Thin lines to write on in the right margin.
    private func drawMarginLines(_ ctx: CGContext, margin: SermonLayout.Margin) {
        let right = ScribePage.right(margin)
        guard right > 60 else { return }
        let x0 = ScribePage.width - right + 14, x1 = ScribePage.width - 18
        ctx.saveGState()
        ctx.setStrokeColor(NSColor(white: 0.62, alpha: 1).cgColor)
        ctx.setLineWidth(0.5)
        var y = ScribePage.height - ScribePage.top - 20
        while y > ScribePage.bottom {
            ctx.move(to: CGPoint(x: x0, y: y))
            ctx.addLine(to: CGPoint(x: x1, y: y))
            y -= 20
        }
        ctx.strokePath()
        ctx.restoreGState()
    }

    private func drawFooter(_ ctx: CGContext, text: String, page: Int, of total: Int) {
        let font = CTFontCreateWithName("Avenir Next" as CFString, 7.5, nil)
        let attrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: NSColor(white: 0.25, alpha: 1)]
        func draw(_ s: String, x: CGFloat, alignRight: Bool) {
            let line = CTLineCreateWithAttributedString(NSAttributedString(string: s, attributes: attrs))
            let w = CTLineGetTypographicBounds(line, nil, nil, nil)
            ctx.textPosition = CGPoint(x: alignRight ? x - CGFloat(w) : x, y: 18)
            CTLineDraw(line, ctx)
        }
        ctx.saveGState()
        ctx.setStrokeColor(NSColor(white: 0.55, alpha: 1).cgColor)
        ctx.setLineWidth(0.4)
        ctx.move(to: CGPoint(x: ScribePage.left, y: 30))
        ctx.addLine(to: CGPoint(x: ScribePage.width - 32, y: 30))
        ctx.strokePath()
        let maxChars = 70
        draw(text.count > maxChars ? String(text.prefix(maxChars - 1)) + "…" : text, x: ScribePage.left, alignRight: false)
        draw("\(page) / \(total)", x: ScribePage.width - 32, alignRight: true)
        ctx.restoreGState()
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { loaded?.resume(); loaded = nil }
    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        loaded?.resume(throwing: error); loaded = nil
    }
    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        loaded?.resume(throwing: error); loaded = nil
    }
}
