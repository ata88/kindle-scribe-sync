import Foundation
#if canImport(FoundationXML)
import FoundationXML
#endif

// Sermons from Logos Bible Software's Sermon Builder.
//
// Logos keeps them in a local SQLite file per user profile:
//   ~/Library/Application Support/Logos4/Documents/<profile>/Documents/Sermon/Sermon.db
// (Verbum, the Catholic edition, under …/Verbum/…). Tables:
//   Documents(Id, Title, Series, SeriesNumber, Description, OccasionsJson, TagsJson, ModifiedDate,
//             IsDeleted, IsTemplate, …)
//   Blocks(DocumentId, Kind, Indent, Content, PassageJson, ClippingJson, Rank, IsDeleted, …)
// Content is XAML-like rich text (<Paragraph><Run Text="…" FontWeight="Bold"/></Paragraph>).
//
// The format is not documented and may change with a Logos update. The file belongs to Logos and
// may be written while we read: it is opened read-only, only columns that exist are asked for,
// and anything unexpected is reported as `LogosError` instead of guessed.

public struct InlineRun: Hashable, Sendable, Codable {
    public var text: String
    public var bold = false
    public var italic = false
    public var underline = false

    public init(_ text: String, bold: Bool = false, italic: Bool = false, underline: Bool = false) {
        self.text = text; self.bold = bold; self.italic = italic; self.underline = underline
    }
}

public struct SermonBlock: Hashable, Sendable {
    public enum Kind: Hashable, Sendable {
        case heading(Int)
        case paragraph, bullet, number, quote, passage, clipping, illustration, prompt
    }
    public var kind: Kind
    public var indent: Int
    /// Paragraphs of inline runs.
    public var paragraphs: [[InlineRun]]
    /// A Bible passage's reference, formatted ("Johannes 3,16–18").
    public var reference: String?
    /// Where a passage or clipping is from (a Bible edition or a book).
    public var source: String?
    /// The passage itself (for finding notes that mention it).
    public var passage: BibleRange?

    public init(kind: Kind, indent: Int = 0, paragraphs: [[InlineRun]], reference: String? = nil, source: String? = nil,
                passage: BibleRange? = nil) {
        self.kind = kind; self.indent = indent; self.paragraphs = paragraphs; self.reference = reference; self.source = source
        self.passage = passage
    }

    public var plainText: String { paragraphs.map { $0.map(\.text).joined() }.joined(separator: "\n") }

    public static func kind(_ raw: String) -> Kind {
        let k = raw.lowercased()
        if k.hasPrefix("heading"), let n = Int(k.dropFirst("heading".count)) { return .heading(max(1, min(n, 4))) }
        switch k {
        case "bullet", "bulletlist", "bulleted": return .bullet
        case "number", "numbered", "numberlist": return .number
        case "blockquote", "quote": return .quote
        case "passage", "scripture", "bible": return .passage
        case "clipping", "citation": return .clipping
        case "illustration": return .illustration
        case "prompt", "question": return .prompt
        default: return .paragraph
        }
    }
}

public struct SermonOccasion: Hashable, Sendable {
    public var date: Date?
    public var dateText: String?
    public var venue: String?
    public var service: String?
}

public struct Sermon: Hashable, Sendable, Identifiable {
    /// Stable across reads: profile folder + the row id.
    public var id: String
    public var title: String
    public var series: String?
    public var seriesNumber: Int?
    public var description: String?
    public var occasions: [SermonOccasion]
    public var tags: [String]
    public var modified: Date?
    public var blocks: [SermonBlock]

    public init(id: String, title: String, series: String? = nil, seriesNumber: Int? = nil, description: String? = nil,
                occasions: [SermonOccasion] = [], tags: [String] = [], modified: Date? = nil, blocks: [SermonBlock] = []) {
        self.id = id; self.title = title; self.series = series; self.seriesNumber = seriesNumber
        self.description = description; self.occasions = occasions; self.tags = tags; self.modified = modified
        self.blocks = blocks
    }

    public var isEmpty: Bool { blocks.allSatisfy { $0.plainText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty } }

    /// The Bible passages of the sermon: its passage blocks, its reference tags and references in its text.
    public var passages: [BibleRange] {
        var seen = Set<BibleRange>()
        let fromBlocks = blocks.compactMap(\.passage)
        let fromText = BibleRefs.passages(in: (tags + blocks.map(\.plainText)).joined(separator: "\n"))
        let all = (fromBlocks + fromText).filter { seen.insert($0).inserted }
        // the widest only: „Ps 23“ covers „Ps 23,1–4“
        return all.enumerated().filter { i, r in
            !all.enumerated().contains { j, o in j != i && r.isWithin(o) && !(o.isWithin(r) && j > i) }
        }.map(\.element)
    }
}

public enum LogosError: Error, LocalizedError, Equatable {
    case notInstalled
    case unknownFormat(String)
    case unreadable(String)
    /// Logos is writing the file right now.
    case busy

    public var errorDescription: String? {
        switch self {
        case .notInstalled: return L("Logos wurde auf diesem Mac nicht gefunden.")
        case .unknownFormat(let d): return L("Das Predigt-Format dieser Logos-Version ist unbekannt (%@).", d)
        case .unreadable(let d): return L("Die Predigten von Logos konnten nicht gelesen werden: %@", d)
        case .busy: return L("Logos speichert gerade – nächster Versuch gleich.")
        }
    }
}

public enum LogosSermons {
    /// Where Logos and Verbum keep their data on this Mac.
    public static func defaultRoots(home: URL = FileManager.default.homeDirectoryForCurrentUser) -> [URL] {
        let support = home.appendingPathComponent("Library/Application Support", isDirectory: true)
        return ["Logos4", "Verbum"].map { support.appendingPathComponent($0, isDirectory: true) }
    }

    /// The sermon databases under a Logos data folder (one per profile), newest first.
    public static func databases(root: URL) -> [URL] {
        let fm = FileManager.default
        let docs = root.appendingPathComponent("Documents", isDirectory: true)
        let profiles = (try? fm.contentsOfDirectory(at: docs, includingPropertiesForKeys: nil)) ?? []
        return profiles.map { $0.appendingPathComponent("Documents/Sermon/Sermon.db") }
            .filter { fm.fileExists(atPath: $0.path) }
            .sorted { modificationDate($0) > modificationDate($1) }
    }

    /// Latest change to a database, including its write-ahead log (Logos writes there first).
    public static func modificationDate(_ db: URL) -> Date {
        [db.path, db.path + "-wal"].compactMap {
            (try? FileManager.default.attributesOfItem(atPath: $0))?[.modificationDate] as? Date
        }.max() ?? .distantPast
    }

    /// All sermons of one profile's database (no templates, nothing deleted).
    public static func read(db: URL, english: Bool = false) throws -> [Sermon] {
        let conn: SQLiteDB
        do { conn = try SQLiteDB(path: db.path) } catch let e as SQLiteDB.SQLiteError {
            throw e.isBusy ? LogosError.busy : LogosError.unreadable(e.message)
        }
        do {
            let dc = try conn.columns(of: "Documents"), bc = try conn.columns(of: "Blocks")
            for need in ["Id", "Title"] where !dc.contains(need) { throw LogosError.unknownFormat("Documents.\(need)") }
            for need in ["DocumentId", "Content"] where !bc.contains(need) { throw LogosError.unknownFormat("Blocks.\(need)") }
            let optional = ["Series", "SeriesNumber", "Description", "OccasionsJson", "TagsJson", "ModifiedDate"].filter(dc.contains)
            var sql = "SELECT " + (["Id", "Title"] + optional).joined(separator: ", ") + " FROM Documents WHERE 1=1"
            if dc.contains("IsDeleted") { sql += " AND IsDeleted = 0" }
            if dc.contains("IsTemplate") { sql += " AND IsTemplate = 0" }
            let docs = try conn.query(sql)

            let blockCols = ["DocumentId", "Content"] + ["Kind", "Indent", "PassageJson", "ClippingJson"].filter(bc.contains)
            var bsql = "SELECT " + blockCols.joined(separator: ", ") + " FROM Blocks WHERE 1=1"
            if bc.contains("IsDeleted") { bsql += " AND IsDeleted = 0" }
            bsql += bc.contains("Rank") ? " ORDER BY DocumentId, Rank" : " ORDER BY DocumentId, rowid"
            var blocksByDoc: [Int64: [SermonBlock]] = [:]
            for r in try conn.query(bsql) {
                guard let doc = r["DocumentId"]?.int else { continue }
                blocksByDoc[doc, default: []].append(block(from: r, english: english))
            }
            let profile = db.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().lastPathComponent
            return docs.compactMap { r -> Sermon? in
                guard let id = r["Id"]?.int else { return nil }
                let title = (r["Title"]?.string ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                return Sermon(id: "\(profile)/\(id)", title: title.isEmpty ? L("Ohne Titel") : title,
                              series: nonEmpty(r["Series"]?.string), seriesNumber: r["SeriesNumber"]?.int.map(Int.init),
                              description: nonEmpty(r["Description"]?.string),
                              occasions: occasions(r["OccasionsJson"]?.string), tags: tags(r["TagsJson"]?.string),
                              modified: r["ModifiedDate"].flatMap(date), blocks: blocksByDoc[id] ?? [])
            }
            .sorted { ($0.modified ?? .distantPast) > ($1.modified ?? .distantPast) }
        } catch let e as SQLiteDB.SQLiteError {
            throw e.isBusy ? LogosError.busy : LogosError.unreadable(e.message)
        }
    }

    static func block(from r: [String: SQLiteDB.Value], english: Bool) -> SermonBlock {
        var b = SermonBlock(kind: SermonBlock.kind(r["Kind"]?.string ?? ""), indent: Int(r["Indent"]?.int ?? 0),
                            paragraphs: RichText.parse(r["Content"]?.string ?? ""))
        if let pj = r["PassageJson"]?.string, let obj = json(pj) as? [String: Any] {
            if let raw = (obj["reference"] as? [String: Any])?["raw"] as? String ?? obj["reference"] as? String {
                b.reference = BibleReference.format(raw, english: english) ?? raw
                b.passage = BibleRefs.fromLogos(raw)
            }
            b.source = resourceTitle(obj["resource"])
            if b.kind == .paragraph { b.kind = .passage }
        }
        if let cj = r["ClippingJson"]?.string, let obj = json(cj) as? [String: Any] {
            b.source = b.source ?? resourceTitle(obj["resource"])
            if b.reference == nil, let raw = (obj["reference"] as? [String: Any])?["raw"] as? String {
                b.reference = BibleReference.format(raw, english: english)
            }
            if b.kind == .paragraph { b.kind = .clipping }
        }
        return b
    }

    private static func resourceTitle(_ any: Any?) -> String? {
        guard let r = any as? [String: Any] else { return nil }
        return (r["abbreviatedTitle"] as? String) ?? (r["title"] as? String)
    }

    private static func json(_ s: String) -> Any? { try? JSONSerialization.jsonObject(with: Data(s.utf8)) }

    private static func nonEmpty(_ s: String?) -> String? {
        let t = s?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return t.isEmpty ? nil : t
    }

    static func occasions(_ s: String?) -> [SermonOccasion] {
        guard let s, let list = json(s) as? [[String: Any]] else { return [] }
        return list.map { o in
            func str(_ keys: String...) -> String? { keys.lazy.compactMap { o[$0] as? String }.first.flatMap(nonEmpty) }
            let d = str("date", "Date")
            return SermonOccasion(date: d.flatMap { date(.text($0)) }, dateText: d, venue: str("venue", "Venue", "location", "Location"),
                                  service: str("service", "Service"))
        }
    }

    static func tags(_ s: String?) -> [String] {
        guard let s, let obj = json(s) as? [String: Any] else { return [] }
        var out: [String] = []
        for key in obj.keys.sorted() {
            for t in obj[key] as? [Any] ?? [] {
                if let str = t as? String { out.append(str) }
                else if let o = t as? [String: Any], let l = (o["title"] ?? o["name"] ?? o["text"] ?? o["reference"]) as? String { out.append(l) }
            }
        }
        return out
    }

    /// Logos stores dates as ISO text (with or without fraction / zone) or as numbers.
    static func date(_ v: SQLiteDB.Value) -> Date? {
        switch v {
        case .int(let i): return numericDate(Double(i))
        case .double(let d): return numericDate(d)
        case .text(let s):
            let t = s.trimmingCharacters(in: .whitespaces)
            if let n = Double(t) { return numericDate(n) }
            let iso = ISO8601DateFormatter()
            for opts: ISO8601DateFormatter.Options in [[.withInternetDateTime, .withFractionalSeconds], [.withInternetDateTime]] {
                iso.formatOptions = opts
                if let d = iso.date(from: t) { return d }
            }
            let f = DateFormatter()
            f.locale = Locale(identifier: "en_US_POSIX")
            f.timeZone = TimeZone(identifier: "UTC")
            for fmt in ["yyyy-MM-dd'T'HH:mm:ss.SSSSSSS", "yyyy-MM-dd'T'HH:mm:ss.SSS", "yyyy-MM-dd'T'HH:mm:ss",
                        "yyyy-MM-dd HH:mm:ss.SSS", "yyyy-MM-dd HH:mm:ss", "yyyy-MM-dd"] {
                f.dateFormat = fmt
                if let d = f.date(from: t) { return d }
            }
            return nil
        default: return nil
        }
    }

    private static func numericDate(_ n: Double) -> Date? {
        if n > 6e17 { return Date(timeIntervalSince1970: (n - 621_355_968_000_000_000) / 10_000_000) }  // .NET ticks
        if n > 1e11 { return Date(timeIntervalSince1970: n / 1000) }                                       // milliseconds
        if n > 1e8 { return Date(timeIntervalSince1970: n) }
        return nil
    }
}

// MARK: - rich text

/// Logos' XAML-like rich text → paragraphs of styled runs.
public enum RichText {
    public static func parse(_ s: String) -> [[InlineRun]] {
        let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return [] }
        guard t.contains("<") else {   // plain text
            return t.components(separatedBy: "\n").map { [InlineRun($0)] }.filter { !$0[0].text.isEmpty }
        }
        if let parsed = XAMLParser.parse(t) { return parsed }
        return fallback(t)
    }

    /// Not well-formed: take the Text attributes / text nodes per paragraph, unstyled.
    static func fallback(_ s: String) -> [[InlineRun]] {
        let paras = s.components(separatedBy: "</Paragraph>")
        var out: [[InlineRun]] = []
        for p in paras {
            var pieces: [String] = []
            if let re = try? NSRegularExpression(pattern: #"Text=(?:"([^"]*)"|'([^']*)')"#) {
                let ns = p as NSString
                for m in re.matches(in: p, range: NSRange(location: 0, length: ns.length)) {
                    let r = m.range(at: 1).location != NSNotFound ? m.range(at: 1) : m.range(at: 2)
                    pieces.append(decodeEntities(ns.substring(with: r)))
                }
            }
            if pieces.isEmpty {
                pieces = [decodeEntities(p.replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression))]
            }
            let text = pieces.joined().trimmingCharacters(in: .whitespacesAndNewlines)
            if !text.isEmpty { out.append([InlineRun(text)]) }
        }
        return out
    }

    static func decodeEntities(_ s: String) -> String {
        var t = s
        for (e, c) in [("&lt;", "<"), ("&gt;", ">"), ("&quot;", "\""), ("&apos;", "'"), ("&#39;", "'"), ("&nbsp;", "\u{00A0}"), ("&amp;", "&")] {
            t = t.replacingOccurrences(of: e, with: c)
        }
        return t
    }
}

private final class XAMLParser: NSObject, XMLParserDelegate {
    private struct Style { var bold = false, italic = false, underline = false }
    private var styles: [Style] = [Style()]
    private var paragraphs: [[InlineRun]] = []
    private var current: [InlineRun] = []
    private var inRun = 0
    private var runHasTextAttribute: [Bool] = []
    private var failed = false

    static func parse(_ s: String) -> [[InlineRun]]? {
        // a fragment, possibly with HTML entities XML does not know
        let body = s.replacingOccurrences(of: "&nbsp;", with: "&#160;")
        let p = XAMLParser()
        let parser = XMLParser(data: Data(("<r>" + body + "</r>").utf8))
        parser.delegate = p
        guard parser.parse(), !p.failed else { return nil }
        p.endParagraph()
        return p.paragraphs
    }

    private func endParagraph() {
        let merged = Self.merge(current)
        if !merged.map(\.text).joined().trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            var m = merged
            if var first = m.first { first.text = String(first.text.drop { $0 == " " }); m[0] = first }
            if var last = m.last { last.text = String(last.text.reversed().drop { $0 == " " }.reversed()); m[m.count - 1] = last }
            paragraphs.append(m.filter { !$0.text.isEmpty })
        }
        current = []
    }

    private static func merge(_ runs: [InlineRun]) -> [InlineRun] {
        var out: [InlineRun] = []
        for r in runs where !r.text.isEmpty {
            if var last = out.last, last.bold == r.bold, last.italic == r.italic, last.underline == r.underline {
                last.text += r.text
                out[out.count - 1] = last
            } else {
                out.append(r)
            }
        }
        return out
    }

    func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?, qualifiedName: String?,
                attributes: [String: String] = [:]) {
        let local = name.split(separator: ":").last.map(String.init) ?? name
        var st = styles.last ?? Style()
        if let w = attributes["FontWeight"]?.lowercased() { st.bold = w.contains("bold") || w.contains("black") || w.contains("heavy") }
        if let s = attributes["FontStyle"]?.lowercased() { st.italic = s.contains("italic") || s.contains("oblique") }
        if let d = attributes["TextDecorations"]?.lowercased() { st.underline = d.contains("underline") }
        switch local {
        case "Bold": st.bold = true
        case "Italic": st.italic = true
        case "Underline": st.underline = true
        case "Paragraph", "ListItem": if !current.isEmpty { endParagraph() }
        case "LineBreak": current.append(InlineRun("\n"))
        default: break
        }
        styles.append(st)
        if local == "Run" {
            inRun += 1
            let text = attributes["Text"]
            runHasTextAttribute.append(text != nil)
            if let text { current.append(InlineRun(text, bold: st.bold, italic: st.italic, underline: st.underline)) }
        }
    }

    func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) {
        let local = name.split(separator: ":").last.map(String.init) ?? name
        if local == "Run" { inRun -= 1; _ = runHasTextAttribute.popLast() }
        if local == "Paragraph" || local == "ListItem" { endParagraph() }
        if styles.count > 1 { styles.removeLast() }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        // text inside <Run>…</Run> (when it has no Text attribute), or loose text in a paragraph
        if inRun > 0 && runHasTextAttribute.last == true { return }
        if inRun == 0 && string.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return }
        let st = styles.last ?? Style()
        current.append(InlineRun(string, bold: st.bold, italic: st.italic, underline: st.underline))
    }

    func parser(_ parser: XMLParser, parseErrorOccurred parseError: Error) { failed = true }
}

// MARK: - Bible references

/// Logos' raw Bible references ("bible+esv.64.3.16-64.3.18") in readable form.
public enum BibleReference {
    static let german: [Int: String] = [
        1: "1. Mose", 2: "2. Mose", 3: "3. Mose", 4: "4. Mose", 5: "5. Mose", 6: "Josua", 7: "Richter", 8: "Rut",
        9: "1. Samuel", 10: "2. Samuel", 11: "1. Könige", 12: "2. Könige", 13: "1. Chronik", 14: "2. Chronik",
        15: "Esra", 16: "Nehemia", 17: "Ester", 18: "Hiob", 19: "Psalm", 20: "Sprüche", 21: "Prediger",
        22: "Hoheslied", 23: "Jesaja", 24: "Jeremia", 25: "Klagelieder", 26: "Hesekiel", 27: "Daniel", 28: "Hosea",
        29: "Joel", 30: "Amos", 31: "Obadja", 32: "Jona", 33: "Micha", 34: "Nahum", 35: "Habakuk", 36: "Zefanja",
        37: "Haggai", 38: "Sacharja", 39: "Maleachi", 40: "Tobit", 41: "Judit", 42: "Ester (griechisch)",
        43: "Weisheit", 44: "Jesus Sirach", 45: "Baruch", 46: "Brief des Jeremia", 47: "Gesang der drei Männer",
        48: "Susanna", 49: "Bel und der Drache", 50: "1. Makkabäer", 51: "2. Makkabäer", 52: "3. Esra",
        53: "Gebet Manasses", 54: "Psalm 151", 55: "3. Makkabäer", 56: "4. Esra", 57: "4. Makkabäer", 58: "Oden",
        59: "Psalmen Salomos", 60: "Laodizenerbrief", 61: "Matthäus", 62: "Markus", 63: "Lukas", 64: "Johannes",
        65: "Apostelgeschichte", 66: "Römer", 67: "1. Korinther", 68: "2. Korinther", 69: "Galater", 70: "Epheser",
        71: "Philipper", 72: "Kolosser", 73: "1. Thessalonicher", 74: "2. Thessalonicher", 75: "1. Timotheus",
        76: "2. Timotheus", 77: "Titus", 78: "Philemon", 79: "Hebräer", 80: "Jakobus", 81: "1. Petrus",
        82: "2. Petrus", 83: "1. Johannes", 84: "2. Johannes", 85: "3. Johannes", 86: "Judas", 87: "Offenbarung",
    ]
    static let english: [Int: String] = [
        1: "Genesis", 2: "Exodus", 3: "Leviticus", 4: "Numbers", 5: "Deuteronomy", 6: "Joshua", 7: "Judges", 8: "Ruth",
        9: "1 Samuel", 10: "2 Samuel", 11: "1 Kings", 12: "2 Kings", 13: "1 Chronicles", 14: "2 Chronicles",
        15: "Ezra", 16: "Nehemiah", 17: "Esther", 18: "Job", 19: "Psalm", 20: "Proverbs", 21: "Ecclesiastes",
        22: "Song of Solomon", 23: "Isaiah", 24: "Jeremiah", 25: "Lamentations", 26: "Ezekiel", 27: "Daniel",
        28: "Hosea", 29: "Joel", 30: "Amos", 31: "Obadiah", 32: "Jonah", 33: "Micah", 34: "Nahum", 35: "Habakkuk",
        36: "Zephaniah", 37: "Haggai", 38: "Zechariah", 39: "Malachi", 40: "Tobit", 41: "Judith", 42: "Greek Esther",
        43: "Wisdom", 44: "Sirach", 45: "Baruch", 46: "Letter of Jeremiah", 47: "Song of the Three Youths",
        48: "Susanna", 49: "Bel and the Dragon", 50: "1 Maccabees", 51: "2 Maccabees", 52: "1 Esdras",
        53: "Prayer of Manasseh", 54: "Psalm 151", 55: "3 Maccabees", 56: "2 Esdras", 57: "4 Maccabees", 58: "Odes",
        59: "Psalms of Solomon", 60: "Laodiceans", 61: "Matthew", 62: "Mark", 63: "Luke", 64: "John", 65: "Acts",
        66: "Romans", 67: "1 Corinthians", 68: "2 Corinthians", 69: "Galatians", 70: "Ephesians", 71: "Philippians",
        72: "Colossians", 73: "1 Thessalonians", 74: "2 Thessalonians", 75: "1 Timothy", 76: "2 Timothy", 77: "Titus",
        78: "Philemon", 79: "Hebrews", 80: "James", 81: "1 Peter", 82: "2 Peter", 83: "1 John", 84: "2 John",
        85: "3 John", 86: "Jude", 87: "Revelation",
    ]

    struct Point: Equatable { var book: Int; var chapter: Int?; var verse: Int? }

    /// nil when it is no Bible reference (or an unknown book).
    public static func format(_ raw: String, english: Bool) -> String? {
        let pattern = #"^bible(?:\+[a-z0-9]*)?\.(\d+)(?:\.(\d+))?(?:\.(\d+))?(?:-(\d+)(?:\.(\d+))?(?:\.(\d+))?)?$"#
        guard let re = try? NSRegularExpression(pattern: pattern, options: .caseInsensitive) else { return nil }
        let t = raw.trimmingCharacters(in: .whitespaces)
        let ns = t as NSString
        guard let m = re.firstMatch(in: t, range: NSRange(location: 0, length: ns.length)) else { return nil }
        func g(_ i: Int) -> Int? { m.range(at: i).location == NSNotFound ? nil : Int(ns.substring(with: m.range(at: i))) }
        guard let book = g(1) else { return nil }
        let start = Point(book: book, chapter: g(2), verse: g(3))
        let end = g(4).map { Point(book: $0, chapter: g(5), verse: g(6)) }
        let names = english ? Self.english : german
        guard let name = names[start.book] else { return nil }
        let sep = english ? ":" : ","
        func point(_ p: Point) -> String {
            guard let c = p.chapter else { return "" }
            return p.verse.map { "\(c)\(sep)\($0)" } ?? "\(c)"
        }
        var out = start.chapter == nil ? name : "\(name) \(point(start))"
        guard let end, end != start else { return out }
        if end.book != start.book {
            guard let endName = names[end.book] else { return out }
            return out + "–" + (end.chapter == nil ? endName : "\(endName) \(point(end))")
        }
        guard let ec = end.chapter else { return out }
        if end.verse == nil { return ec == start.chapter ? out : out + "–\(ec)" }
        if start.verse != nil && ec == start.chapter { out += "–\(end.verse!)" } else { out += "–" + point(end) }
        return out
    }
}

// MARK: - writing a sermon database (tests, self-test, demo screenshots)

/// Writes a database in Logos' sermon layout – for tests and the app's self-test, never on Logos' files.
public enum LogosFixture {
    public struct Block {
        public var kind: String
        public var indent: Int
        public var xaml: String
        public var passageJSON: String?
        public var clippingJSON: String?
        public init(_ kind: String, _ xaml: String, indent: Int = 0, passage: String? = nil, clipping: String? = nil) {
            self.kind = kind; self.xaml = xaml; self.indent = indent; self.passageJSON = passage; self.clippingJSON = clipping
        }
    }
    public struct Document {
        public var id: Int
        public var title: String
        public var series: String?
        public var modified: String
        public var deleted = false
        public var template = false
        public var occasions: String?
        public var tags: String?
        public var blocks: [Block]
        public init(id: Int, title: String, series: String? = nil, modified: String, deleted: Bool = false, template: Bool = false,
                    occasions: String? = nil, tags: String? = nil, blocks: [Block]) {
            self.id = id; self.title = title; self.series = series; self.modified = modified; self.deleted = deleted
            self.template = template; self.occasions = occasions; self.tags = tags; self.blocks = blocks
        }
    }

    public static func write(_ docs: [Document], to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? FileManager.default.removeItem(at: url)
        let db = try SQLiteDB(path: url.path, readOnly: false)
        try db.execute("""
            CREATE TABLE Documents (Id INTEGER PRIMARY KEY, Title TEXT, Series TEXT, SeriesNumber INTEGER, Language TEXT,
              OccasionsJson TEXT, TagsJson TEXT, AudienceJson TEXT, Description TEXT, ModifiedDate TEXT,
              IsDeleted INTEGER NOT NULL DEFAULT 0, IsTemplate INTEGER NOT NULL DEFAULT 0)
            """)
        try db.execute("""
            CREATE TABLE Blocks (Id INTEGER PRIMARY KEY, DocumentId INTEGER, Rank INTEGER, Kind TEXT, Indent INTEGER,
              Content TEXT, PassageJson TEXT, ClippingJson TEXT, IsDeleted INTEGER NOT NULL DEFAULT 0)
            """)
        for d in docs {
            try db.execute("INSERT INTO Documents (Id, Title, Series, ModifiedDate, IsDeleted, IsTemplate, OccasionsJson, TagsJson) VALUES (?,?,?,?,?,?,?,?)",
                           [.int(Int64(d.id)), .text(d.title), d.series.map { .text($0) } ?? .null, .text(d.modified),
                            .int(d.deleted ? 1 : 0), .int(d.template ? 1 : 0), d.occasions.map { .text($0) } ?? .null,
                            d.tags.map { .text($0) } ?? .null])
            for (i, b) in d.blocks.enumerated() {
                try db.execute("INSERT INTO Blocks (DocumentId, Rank, Kind, Indent, Content, PassageJson, ClippingJson) VALUES (?,?,?,?,?,?,?)",
                               [.int(Int64(d.id)), .int(Int64(i)), .text(b.kind), .int(Int64(b.indent)), .text(b.xaml),
                                b.passageJSON.map { .text($0) } ?? .null, b.clippingJSON.map { .text($0) } ?? .null])
            }
        }
    }

    /// One paragraph of XAML with optional bold words: "Text **fett** Text".
    public static func xaml(_ text: String) -> String {
        var runs = ""
        for (i, part) in text.components(separatedBy: "**").enumerated() where !part.isEmpty {
            let esc = part.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "\"", with: "&quot;")
                .replacingOccurrences(of: "<", with: "&lt;")
            runs += i % 2 == 1 ? "<Run FontWeight=\"Bold\" Text=\"\(esc)\" />" : "<Run Text=\"\(esc)\" />"
        }
        return "<Paragraph>\(runs)</Paragraph>"
    }
}
