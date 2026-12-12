import Foundation

// MARK: - Web pages to read on the Scribe

/// A web page sent to the Scribe as a clean, margin-free reading PDF.
public struct ReadingItem: Codable, Hashable, Identifiable, Sendable {
    public enum State: String, Codable, Sendable {
        /// Loading the page and finding the article.
        case fetching
        /// Waiting in the send queue / uploading.
        case sending
        /// On the Kindle.
        case sent
        /// Taken off the Kindle (cleaned up or by hand).
        case removed
        case failed
    }

    public var id: String
    public var url: String
    public var title: String
    public var site: String
    public var byline: String?
    public var excerpt: String?
    public var words: Int?
    public var pages: Int?
    public var addedAt: Date
    public var sentAt: Date?
    public var removedAt: Date?
    /// The exact title it has on the Kindle – the only thing cleanup deletes by.
    public var kindleTitle: String?
    /// The PDF that was sent, in the app's reading list folder.
    public var fileName: String?
    public var state: State
    public var error: String?
    /// Kept on the Kindle, never cleaned up automatically.
    public var pinned: Bool

    public init(id: String = UUID().uuidString, url: String, title: String = "", site: String = "", addedAt: Date = Date(),
                state: State = .fetching, pinned: Bool = false) {
        self.id = id; self.url = url; self.title = title; self.site = site
        self.addedAt = addedAt; self.state = state; self.pinned = pinned
    }

    /// When cleanup takes it off the Kindle (nil: never).
    public func cleanupDate(keepDays: Int) -> Date? {
        guard keepDays > 0, !pinned, state == .sent, let sentAt else { return nil }
        return sentAt.addingTimeInterval(Double(keepDays) * 86_400)
    }
}

public struct ReadingListSettings: Codable, Equatable, Sendable {
    /// Days a page stays on the Kindle; 0 = keep until removed by hand.
    public var keepDays: Int = 14
    public var fontSize: Double = 12
    /// Pictures from the article (off: text only, smaller files).
    public var images = true

    public init() {}

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        keepDays = try c.decodeIfPresent(Int.self, forKey: .keepDays) ?? 14
        fontSize = try c.decodeIfPresent(Double.self, forKey: .fontSize) ?? 12
        images = try c.decodeIfPresent(Bool.self, forKey: .images) ?? true
    }

    public static let keepChoices = [7, 14, 30, 0]
}

public struct ReadingListState: Codable, Equatable, Sendable {
    public var items: [ReadingItem] = []
    public var settings = ReadingListSettings()
    public init() {}

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        items = try c.decodeIfPresent([ReadingItem].self, forKey: .items) ?? []
        settings = try c.decodeIfPresent(ReadingListSettings.self, forKey: .settings) ?? ReadingListSettings()
    }
}

/// `readinglist.json` in the app's folder.
public final class ReadingListStore: @unchecked Sendable {
    public let url: URL
    public let folder: URL
    private let lock = NSLock()

    public init(root: URL) {
        url = root.appendingPathComponent("readinglist.json")
        folder = root.appendingPathComponent("ReadingList", isDirectory: true)
    }

    public func load() -> ReadingListState {
        lock.lock(); defer { lock.unlock() }
        return Self.decode(try? Data(contentsOf: url))
    }

    @discardableResult
    public func update(_ change: (inout ReadingListState) -> Void) throws -> ReadingListState {
        lock.lock(); defer { lock.unlock() }
        var s = Self.decode(try? Data(contentsOf: url))
        change(&s)
        let e = JSONEncoder()
        e.outputFormatting = [.prettyPrinted, .sortedKeys]
        e.dateEncodingStrategy = .iso8601
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try e.encode(s).write(to: url, options: .atomic)
        return s
    }

    private static func decode(_ data: Data?) -> ReadingListState {
        guard let data else { return ReadingListState() }
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return (try? d.decode(ReadingListState.self, from: data)) ?? ReadingListState()
    }
}

// MARK: - what to do

public enum ReadingPlan {
    /// The author every page gets on the Kindle: sorting the library by author puts them together.
    public static let author = "Leseliste"

    /// Pages due to come off the Kindle.
    public static func due(_ items: [ReadingItem], keepDays: Int, now: Date = Date()) -> [ReadingItem] {
        items.filter { item in item.cleanupDate(keepDays: keepDays).map { $0 <= now } ?? false }
    }

    /// Removed pages leave the list after a while (the list is not an archive).
    public static func expired(_ items: [ReadingItem], now: Date = Date(), after days: Int = 60) -> [ReadingItem] {
        items.filter { i in
            (i.state == .removed && (i.removedAt ?? i.addedAt) < now.addingTimeInterval(-Double(days) * 86_400))
                || (i.state == .failed && i.addedAt < now.addingTimeInterval(-Double(days) * 86_400))
        }
    }

    /// What in the Kindle library is this page: same title, a personal document, with the author
    /// „Leseliste“ – or, where Amazon shows no author, added within two days of sending.
    public static func libraryMatches(_ item: ReadingItem, in docs: [KindleLibraryItem]) -> [KindleLibraryItem] {
        guard let title = item.kindleTitle else { return [] }
        let same = docs.filter { $0.kind == .document && $0.title == title }
        let byAuthor = same.filter { $0.author == author }
        if !byAuthor.isEmpty { return byAuthor }
        guard let sent = item.sentAt else { return [] }
        return same.filter { d in
            d.author.trimmingCharacters(in: .whitespaces).isEmpty
                && d.acquired.map { abs($0.timeIntervalSince(sent)) < 2 * 86_400 } ?? false
        }
    }

    /// A title for the Kindle that no other page on it has (cleanup deletes by exact title).
    public static func kindleTitle(_ title: String, site: String, taken: Set<String>) -> String {
        var base = title.trimmingCharacters(in: .whitespacesAndNewlines)
        if base.isEmpty { base = site.isEmpty ? "Webseite" : site }
        if base.count > 110 { base = String(base.prefix(108)).trimmingCharacters(in: .whitespaces) + "…" }
        var t = base, n = 2
        while taken.contains(t) { t = "\(base) (\(n))"; n += 1 }
        return t
    }

    /// The first web address in a text (pasted, dropped or from the Services menu); also bare
    /// addresses like "example.com/article".
    public static func webURL(in text: String) -> URL? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if let u = URL(string: trimmed), let s = u.scheme?.lowercased(), s == "http" || s == "https", u.host != nil { return u }
        if let r = trimmed.range(of: #"https?://[^\s<>"'“”]+"#, options: .regularExpression) {
            let raw = String(trimmed[r]).trimmingCharacters(in: CharacterSet(charactersIn: ".,;:!?)]}"))
            if let u = URL(string: raw), u.host != nil { return u }
        }
        // a bare domain with a path, nothing else
        if !trimmed.contains(" "), trimmed.range(of: #"^[a-z0-9-]+(\.[a-z0-9-]+)+(/\S*)?$"#, options: [.regularExpression, .caseInsensitive]) != nil {
            return URL(string: "https://" + trimmed)
        }
        return nil
    }

    /// `scribesync://read?url=…` (the bookmarklet and other apps).
    public static func urlFromScheme(_ url: URL) -> URL? {
        guard url.scheme?.lowercased() == "scribesync",
              let c = URLComponents(url: url, resolvingAgainstBaseURL: false),
              (c.host ?? "").lowercased() == "read" || c.path.lowercased().hasSuffix("read"),
              let raw = c.queryItems?.first(where: { $0.name == "url" })?.value else { return nil }
        return webURL(in: raw)
    }

    /// The bookmarklet: sends the page that is open in the browser.
    public static let bookmarklet = "javascript:location.href='scribesync://read?url='+encodeURIComponent(location.href)"

    /// „Langsam lesen | Beispielblog“ → „Langsam lesen“: the site's name is not part of the title.
    public static func cleanTitle(_ title: String, siteName: String?, url: URL) -> String {
        let t = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let host = site(of: url).lowercased()
        let hostName = host.split(separator: ".").first.map(String.init) ?? host
        func isSite(_ part: String) -> Bool {
            let p = part.trimmingCharacters(in: .whitespaces).lowercased()
            guard !p.isEmpty else { return false }
            let squeezed = p.replacingOccurrences(of: " ", with: "")
            return p == siteName?.lowercased().trimmingCharacters(in: .whitespaces) || p == host
                || squeezed == hostName || squeezed == host.replacingOccurrences(of: ".", with: "")
                || host.hasPrefix(squeezed + ".")
        }
        for sep in [" | ", " – ", " — ", " - ", " · ", " :: "] {
            let parts = t.components(separatedBy: sep)
            guard parts.count >= 2 else { continue }
            if isSite(parts.last!) { return parts.dropLast().joined(separator: sep).trimmingCharacters(in: .whitespaces) }
            if isSite(parts.first!) { return parts.dropFirst().joined(separator: sep).trimmingCharacters(in: .whitespaces) }
        }
        return t
    }

    public static func site(of url: URL) -> String {
        var host = url.host ?? ""
        if host.hasPrefix("www.") { host.removeFirst(4) }
        return host
    }
}

// MARK: - the reading PDF's HTML

/// What Readability found on a page.
public struct ReaderArticle: Equatable, Sendable {
    public var title: String
    public var byline: String?
    public var siteName: String?
    public var excerpt: String?
    public var published: String?
    public var content: String
    public var url: URL

    public init(title: String, byline: String? = nil, siteName: String? = nil, excerpt: String? = nil,
                published: String? = nil, content: String, url: URL) {
        self.title = title; self.byline = byline; self.siteName = siteName; self.excerpt = excerpt
        self.published = published; self.content = content; self.url = url
    }

    public var words: Int {
        ReaderHTML.plainText(content).split(whereSeparator: { $0.isWhitespace }).count
    }
}

public enum ReaderHTML {
    /// The article as a page for the Scribe: big, calm serif text over the full width, no ruled
    /// margin, pictures fitted to the page. Every block carries `blk` so pages break between blocks.
    public static func document(_ a: ReaderArticle, fontSize: Double = 12, images: Bool = true, english: Bool = false) -> String {
        let site = a.siteName?.trimmingCharacters(in: .whitespacesAndNewlines).nonEmpty ?? ReadingPlan.site(of: a.url)
        let meta = [a.byline?.trimmingCharacters(in: .whitespacesAndNewlines).nonEmpty, site.nonEmpty,
                    formattedDate(a.published, english: english)].compactMap { $0 }
        let minutes = max(1, Int((Double(a.words) / 220).rounded()))
        let reading = english ? "\(minutes) min read" : "\(minutes) Min. Lesezeit"
        var body = sanitize(a.content)
        if !images { body = body.replacingOccurrences(of: #"<(img|picture|svg|video)\b[\s\S]*?(</\1>|/?>)"#, with: "", options: [.regularExpression, .caseInsensitive]) }
        return """
        <!doctype html>
        <html lang="\(english ? "en" : "de")"><head><meta charset="utf-8">
        <style>
        html, body { margin: 0; padding: 0; background: #fff; color: #000; }
        body { font-family: "Iowan Old Style", Charter, Georgia, serif; font-size: \(fmt(fontSize))px; line-height: 1.5;
               -webkit-hyphens: auto; hyphens: auto; text-rendering: optimizeLegibility; }
        .head { margin: 0 0 14px 0; padding-bottom: 10px; border-bottom: 0.6px solid #000; }
        .head .site { font: 600 \(fmt(fontSize * 0.68))px "Avenir Next", Helvetica, sans-serif; letter-spacing: 0.08em; text-transform: uppercase; }
        .head h1 { font-size: \(fmt(fontSize * 1.75))px; line-height: 1.18; margin: 4px 0 6px 0; font-weight: 700; -webkit-hyphens: manual; }
        .head .meta { font: \(fmt(fontSize * 0.78))px "Avenir Next", Helvetica, sans-serif; color: #222; }
        .head .lede { font-style: italic; margin-top: 8px; }
        p { margin: 0 0 0.75em 0; text-align: justify; }
        h1, h2, h3, h4, h5, h6 { line-height: 1.25; margin: 1.1em 0 0.4em 0; -webkit-hyphens: manual; }
        h2 { font-size: 1.32em; } h3 { font-size: 1.15em; } h4, h5, h6 { font-size: 1em; }
        a { color: #000; text-decoration: none; }
        img, svg, video, picture { max-width: 100% !important; height: auto !important; max-height: 470px; object-fit: contain;
               display: block; margin: 0.4em auto; }
        figure { margin: 0.8em 0; }
        figcaption { font: \(fmt(fontSize * 0.75))px "Avenir Next", Helvetica, sans-serif; color: #222; text-align: center; margin-top: 3px; }
        blockquote { margin: 0.8em 0; padding-left: 0.9em; border-left: 2px solid #000; font-style: italic; }
        pre, code { font-family: Menlo, monospace; font-size: 0.82em; }
        pre { white-space: pre-wrap; word-wrap: break-word; background: #f1f1f1; padding: 6px; }
        ul, ol { margin: 0 0 0.75em 0; padding-left: 1.3em; }
        li { margin: 0.15em 0; }
        table { border-collapse: collapse; width: 100%; font-size: 0.86em; margin: 0.6em 0; }
        td, th { border: 0.5px solid #444; padding: 3px 4px; vertical-align: top; }
        hr { border: 0; border-top: 0.6px solid #000; margin: 1em 0; }
        .src { margin-top: 18px; padding-top: 6px; border-top: 0.4px solid #000;
               font: \(fmt(fontSize * 0.7))px "Avenir Next", Helvetica, sans-serif; color: #222; word-break: break-all; }
        </style></head><body>
        <div class="head">
        <div class="site">\(escape(site))</div>
        <h1>\(escape(a.title))</h1>
        <div class="meta">\(escape((meta + [reading]).joined(separator: " · ")))</div>
        </div>
        \(body)
        <div class="src">\(escape(a.url.absoluteString))</div>
        </body></html>
        """
    }

    /// Readability already drops scripts; this makes sure nothing in the page can run or load
    /// frames when the PDF is laid out.
    public static func sanitize(_ html: String) -> String {
        var s = html
        let opts: String.CompareOptions = [.regularExpression, .caseInsensitive]
        for tag in ["script", "style", "iframe", "object", "embed", "form", "noscript", "template", "button", "select", "textarea"] {
            s = s.replacingOccurrences(of: "<\(tag)\\b[\\s\\S]*?</\(tag)\\s*>", with: "", options: opts)
            s = s.replacingOccurrences(of: "<\(tag)\\b[^>]*/?>", with: "", options: opts)
        }
        s = s.replacingOccurrences(of: #"<(input|link|meta|base)\b[^>]*>"#, with: "", options: opts)
        s = s.replacingOccurrences(of: #"\s+on[a-z]+\s*=\s*("[^"]*"|'[^']*'|[^\s>]+)"#, with: "", options: opts)
        s = s.replacingOccurrences(of: #"(href|src)\s*=\s*("|')\s*javascript:[^"']*\2"#, with: "$1=\"#\"", options: opts)
        s = s.replacingOccurrences(of: #"\sloading\s*=\s*("lazy"|'lazy'|lazy)"#, with: "", options: opts)
        return s
    }

    /// Run before the layout is measured (the page's own scripts are off): loads every picture,
    /// then puts `blk` on the innermost blocks so page breaks fall between paragraphs, never
    /// through a line; headings get `h` and stay with what follows.
    public static let prepareScript = """
    for (const i of document.images) { i.loading = 'eager'; i.decoding = 'sync'; }
    const waits = [...document.images].map(i => i.complete ? 0 : new Promise(r => { i.addEventListener('load', r); i.addEventListener('error', r); }));
    await Promise.race([Promise.all(waits), new Promise(r => setTimeout(r, 8000))]);
    for (const i of [...document.images]) { if (i.complete && i.naturalWidth < 40 && i.naturalHeight < 40) i.remove(); }
    const sel = 'p,h1,h2,h3,h4,h5,h6,li,blockquote,pre,figure,table,hr,dl,img,picture,.head,.src';
    const whole = 'table,figure,pre,picture,.head,.src';
    for (const el of document.querySelectorAll(sel)) {
      const outer = el.parentElement && el.parentElement.closest(whole);
      if (outer) continue;
      if (el.matches(whole) || !el.querySelector(sel)) {
        el.classList.add('blk');
        if (/^H[1-6]$/.test(el.tagName)) el.classList.add('h');
      }
    }
    return document.querySelectorAll('.blk').length;
    """

    public static func plainText(_ html: String) -> String {
        html.replacingOccurrences(of: "<[^>]+>", with: " ", options: .regularExpression)
            .replacingOccurrences(of: "&nbsp;", with: " ")
            .replacingOccurrences(of: "&[a-z]+;|&#[0-9]+;", with: "", options: .regularExpression)
    }

    static func formattedDate(_ raw: String?, english: Bool) -> String? {
        guard let raw, !raw.isEmpty else { return nil }
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let date = iso.date(from: raw) ?? { iso.formatOptions = [.withInternetDateTime]; return iso.date(from: raw) }()
            ?? { iso.formatOptions = [.withFullDate]; return iso.date(from: String(raw.prefix(10))) }()
        guard let date else { return nil }
        let f = DateFormatter()
        f.locale = Locale(identifier: english ? "en_US" : "de_DE")
        f.dateStyle = .long
        f.timeStyle = .none
        return f.string(from: date)
    }

    static func escape(_ s: String) -> String {
        s.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;").replacingOccurrences(of: "\"", with: "&quot;")
    }

    private static func fmt(_ v: Double) -> String { String(format: "%.1f", v) }
}

private extension String {
    var nonEmpty: String? { isEmpty ? nil : self }
}
