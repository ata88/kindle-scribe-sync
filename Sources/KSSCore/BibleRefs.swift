import Foundation

/// A Bible passage: book (Logos numbering), chapter, optional verse, optional end.
public struct BibleRange: Hashable, Sendable, Codable {
    public var book: Int
    public var chapter: Int
    public var verse: Int?
    public var endChapter: Int?
    public var endVerse: Int?

    public init(book: Int, chapter: Int, verse: Int? = nil, endChapter: Int? = nil, endVerse: Int? = nil) {
        self.book = book; self.chapter = chapter; self.verse = verse; self.endChapter = endChapter; self.endVerse = endVerse
    }

    /// Verses as comparable numbers (chapter × 1000 + verse); a whole chapter spans all its verses.
    var span: ClosedRange<Int> {
        let lo = chapter * 1000 + (verse ?? 0)
        let ec = endChapter ?? chapter
        let hi = ec * 1000 + (endVerse ?? (endChapter == nil && verse != nil ? verse! : 999))
        return lo...max(lo, hi)
    }

    public func overlaps(_ o: BibleRange) -> Bool { book == o.book && span.overlaps(o.span) }

    /// This passage lies wholly within `o` (Ps 23,1-4 within Ps 23).
    public func isWithin(_ o: BibleRange) -> Bool {
        book == o.book && o.span.lowerBound <= span.lowerBound && span.upperBound <= o.span.upperBound
    }

    /// "Johannes 10,11–14" / "John 10:11–14".
    public func display(english: Bool) -> String {
        let names = english ? BibleReference.english : BibleReference.german
        let name = names[book] ?? "?"
        let sep = english ? ":" : ","
        var s = "\(name) \(chapter)"
        if let v = verse { s += "\(sep)\(v)" }
        if let ec = endChapter {
            if let ev = endVerse { s += ec == chapter && verse != nil ? "–\(ev)" : "–\(ec)\(sep)\(ev)" } else { s += "–\(ec)" }
        }
        return s
    }

    /// Logos' own reference form ("Jn10.11-10.14").
    public var logosRef: String {
        let abbr = BibleRefs.logosAbbreviation[book] ?? "Ge"
        var s = "\(abbr)\(chapter)"
        if let v = verse { s += ".\(v)" }
        if let ec = endChapter {
            s += "-\(ec)"
            if let ev = endVerse { s += ".\(ev)" }
        }
        return s
    }

    /// Opens the passage in Logos on this Mac.
    public var logosURL: URL? { URL(string: "logosref:Bible.\(logosRef)") }
    /// Opens the passage in Logos on any device (or in the browser without Logos).
    public var reflyURL: URL? { URL(string: "https://ref.ly/\(logosRef)") }
}

/// Bible references written in notes ("Joh 10,11", "1. Kor 13", "Ps 23", "Röm 8,28ff", "John 3:16").
public enum BibleRefs {
    public struct Match: Hashable, Sendable {
        public var range: Range<String.Index>
        public var text: String
        public var ref: BibleRange
    }

    /// Logos' abbreviations (for links).
    static let logosAbbreviation: [Int: String] = [
        1: "Ge", 2: "Ex", 3: "Le", 4: "Nu", 5: "Dt", 6: "Jos", 7: "Jdg", 8: "Ru", 9: "1Sa", 10: "2Sa", 11: "1Ki", 12: "2Ki",
        13: "1Ch", 14: "2Ch", 15: "Ezr", 16: "Ne", 17: "Es", 18: "Job", 19: "Ps", 20: "Pr", 21: "Ec", 22: "So", 23: "Is",
        24: "Je", 25: "La", 26: "Eze", 27: "Da", 28: "Ho", 29: "Joe", 30: "Am", 31: "Ob", 32: "Jon", 33: "Mic", 34: "Na",
        35: "Hab", 36: "Zep", 37: "Hag", 38: "Zec", 39: "Mal", 40: "Tob", 41: "Jdt", 43: "Wis", 44: "Sir", 45: "Bar",
        50: "1Mac", 51: "2Mac", 61: "Mt", 62: "Mk", 63: "Lk", 64: "Jn", 65: "Ac", 66: "Ro", 67: "1Co", 68: "2Co", 69: "Ga",
        70: "Eph", 71: "Php", 72: "Col", 73: "1Th", 74: "2Th", 75: "1Ti", 76: "2Ti", 77: "Tt", 78: "Phm", 79: "Heb",
        80: "Jas", 81: "1Pe", 82: "2Pe", 83: "1Jn", 84: "2Jn", 85: "3Jn", 86: "Jud", 87: "Re",
    ]

    /// Chapters per book – a reference to a chapter that does not exist is no reference ("Mi 14:00" is a time).
    static let chapters: [Int: Int] = [
        1: 50, 2: 40, 3: 27, 4: 36, 5: 34, 6: 24, 7: 21, 8: 4, 9: 31, 10: 24, 11: 22, 12: 25, 13: 29, 14: 36, 15: 10,
        16: 13, 17: 10, 18: 42, 19: 150, 20: 31, 21: 12, 22: 8, 23: 66, 24: 52, 25: 5, 26: 48, 27: 12, 28: 14, 29: 4,
        30: 9, 31: 1, 32: 4, 33: 7, 34: 3, 35: 3, 36: 3, 37: 2, 38: 14, 39: 4, 40: 14, 41: 16, 43: 19, 44: 51, 45: 6,
        50: 16, 51: 15, 61: 28, 62: 16, 63: 24, 64: 21, 65: 28, 66: 16, 67: 16, 68: 13, 69: 6, 70: 6, 71: 4, 72: 4,
        73: 5, 74: 3, 75: 6, 76: 4, 77: 3, 78: 1, 79: 13, 80: 5, 81: 5, 82: 3, 83: 5, 84: 1, 85: 1, 86: 1, 87: 22,
    ]

    /// Names that are also ordinary words or names ("Am", "Mal", "Dan", "Jona") only count with a verse.
    static let needsVerse: Set<String> = ["Am", "Mi", "Mal", "Dan", "Jona", "Rut", "Ester", "Hos", "Tit", "Jud", "Joel",
                                          "Ob", "Na", "Hag", "Est", "Mark", "Job", "Ruth", "Amos", "Micha", "Judas",
                                          "Titus", "Daniel", "Hosea", "Nahum", "Jonah", "Jude", "Hi", "Bar", "Sir",
                                          "Song", "Off", "Lukas", "Markus", "Esra", "Ri"]

    /// Book names and abbreviations → book number.
    static let names: [String: Int] = {
        var m: [String: Int] = [:]
        func add(_ book: Int, _ list: [String]) { for n in list { m[n] = book } }
        // numbered books: "1. Mose", "1.Mose", "1 Mose", "1Mo" …
        func numbered(_ first: Int, _ count: Int, _ list: [String]) {
            for i in 0..<count {
                for n in list {
                    for p in ["\(i + 1). ", "\(i + 1).", "\(i + 1) ", "\(i + 1)"] { m[p + n] = first + i }
                }
            }
        }
        numbered(1, 5, ["Mose", "Mo", "Mos"])
        add(1, ["Genesis", "Gen", "Gn"]); add(2, ["Exodus", "Ex", "Exod"]); add(3, ["Levitikus", "Leviticus", "Lev"])
        add(4, ["Numeri", "Numbers", "Num"]); add(5, ["Deuteronomium", "Deuteronomy", "Dtn", "Deut", "Dt"])
        add(6, ["Josua", "Jos", "Joshua", "Josh"]); add(7, ["Richter", "Ri", "Judges", "Judg"]); add(8, ["Rut", "Ruth"])
        numbered(9, 2, ["Samuel", "Sam", "Sa"]); numbered(11, 2, ["Könige", "Kön", "Kings", "Kgs", "Kön."])
        numbered(13, 2, ["Chronik", "Chr", "Chronicles", "Chron"])
        add(15, ["Esra", "Esr", "Ezra"]); add(16, ["Nehemia", "Neh", "Nehemiah"]); add(17, ["Ester", "Est", "Esther"])
        add(18, ["Hiob", "Hi", "Ijob", "Job"]); add(19, ["Psalm", "Psalmen", "Ps", "Psalms"])
        add(20, ["Sprüche", "Spr", "Sprichwörter", "Proverbs", "Prov"]); add(21, ["Prediger", "Pred", "Kohelet", "Koh", "Ecclesiastes", "Eccl"])
        add(22, ["Hoheslied", "Hld", "Hohelied", "Song of Songs", "Song"]); add(23, ["Jesaja", "Jes", "Isaiah", "Isa"])
        add(24, ["Jeremia", "Jer", "Jeremiah"]); add(25, ["Klagelieder", "Klgl", "Lamentations", "Lam"])
        add(26, ["Hesekiel", "Hes", "Ezechiel", "Ez", "Ezekiel", "Ezek"]); add(27, ["Daniel", "Dan", "Dn"])
        add(28, ["Hosea", "Hos"]); add(29, ["Joel"]); add(30, ["Amos", "Am"]); add(31, ["Obadja", "Obd", "Ob", "Obadiah"])
        add(32, ["Jona", "Jonah"]); add(33, ["Micha", "Mi", "Micah", "Mic"]); add(34, ["Nahum", "Nah", "Na"])
        add(35, ["Habakuk", "Hab", "Habakkuk"]); add(36, ["Zefanja", "Zef", "Zephanja", "Zeph", "Zephaniah"])
        add(37, ["Haggai", "Hag"]); add(38, ["Sacharja", "Sach", "Zechariah", "Zech"]); add(39, ["Maleachi", "Mal", "Malachi"])
        add(40, ["Tobit", "Tob"]); add(41, ["Judit", "Jdt", "Judith"]); add(43, ["Weisheit", "Weish", "Wisdom"])
        add(44, ["Jesus Sirach", "Sirach", "Sir"]); add(45, ["Baruch", "Bar"])
        numbered(50, 2, ["Makkabäer", "Makk", "Maccabees", "Macc"])
        add(61, ["Matthäus", "Mt", "Matth", "Matthew", "Matt"]); add(62, ["Markus", "Mk", "Mark"])
        add(63, ["Lukas", "Lk", "Luk", "Luke"]); add(64, ["Johannes", "Joh", "John", "Jn"])
        add(65, ["Apostelgeschichte", "Apg", "Acts"]); add(66, ["Römer", "Röm", "Romans", "Rom"])
        numbered(67, 2, ["Korinther", "Kor", "Corinthians", "Cor"]); add(69, ["Galater", "Gal", "Galatians"])
        add(70, ["Epheser", "Eph", "Ephesians"]); add(71, ["Philipper", "Phil", "Philippians"])
        add(72, ["Kolosser", "Kol", "Colossians", "Col"]); numbered(73, 2, ["Thessalonicher", "Thess", "Thessalonians", "Thes"])
        numbered(75, 2, ["Timotheus", "Tim", "Timothy"]); add(77, ["Titus", "Tit"]); add(78, ["Philemon", "Phlm", "Philem", "Phm"])
        add(79, ["Hebräer", "Hebr", "Hebrews", "Heb"]); add(80, ["Jakobus", "Jak", "James", "Jas"])
        numbered(81, 2, ["Petrus", "Petr", "Peter", "Pet"]); numbered(83, 3, ["Johannes", "Joh", "John", "Jn"])
        add(86, ["Judas", "Jud", "Jude"]); add(87, ["Offenbarung", "Offb", "Off", "Apk", "Revelation", "Rev"])
        return m
    }()

    /// "PSALM 23", "JOH 3,16": the names as written in capitals.
    private static let capitals: [String: String] = {
        var m: [String: String] = [:]
        for n in names.keys.sorted() where n.uppercased() != n && names[n.uppercased()] == nil { m[n.uppercased()] = n }
        return m
    }()

    private static let regex: NSRegularExpression = {
        // any capitalised word in front of a number; whether it is a book is looked up afterwards – trying some
        // hundred names at every word took long enough to be felt
        let book = #"((?:[1-5](?:\. ?| )?)?(?:Song of Songs|Jesus Sirach|\p{Lu}\p{L}{1,17}))"#
        // everything within one line: a number at the start of the next line does not belong to it
        let s = #"[ \t\u00A0]{0,2}"#
        let verse = #"(\d{1,3})(?:[a-d](?![\p{L}\d]))?"#                                         // 11, 11b
        let comma = #"(?:"# + s + #"[,:]"# + s + #"|\.(?=\d{1,3}(?![\d]|\.\d))|"# + s + #"(?:Verse|Vers|Vv?\.|vv?\.|V)"# + s + #"(?=\d))"#
        // book, chapter (2); then a verse (3) with "ff" or an end (4)[,(5)] – or a chapter range (6)
        let pattern = #"(?<![\p{L}\d])(?<!\d\.)"# + book + #"\.?"# + s + #"(\d{1,3})(?:"# + comma + verse
            + #"(?:"# + s + #"ff?(?![\p{L}\d])\.?|"# + s + #"[–—-]"# + s + verse + #"(?:"# + s + #"[,:]"# + s + verse + #")?)?|"#
            + s + #"[–—-]"# + s + #"(\d{1,3})(?![,:]))?(?![\d\p{L}])"#
        return try! NSRegularExpression(pattern: pattern)
    }()

    /// What follows a passage and belongs to the same book: "; 4,2" (1, 2, end 3) or, in the same chapter, ".18", "+ 17" (4).
    private static let further = try! NSRegularExpression(pattern:
        #"\G(?:[ \t]?;[ \t]?(\d{1,3})[,:][ \t]?(\d{1,3})(?:[ \t]?[–—-][ \t]?(\d{1,3}))?(?![\d\p{L}]|[ \t]?[,:]\d)|(?:\.|[ \t]?\+[ \t]?)(\d{1,3})(?![\d\p{L}]|\.\d|,\d))"#)

    /// "Punkt 1 Joh 3,16": the number counts points, it is not part of the book.
    private static let counted = try! NSRegularExpression(pattern:
        #"(?:Punkt|Teil|Kapitel|Frage|Tag|Woche|Lektion|Abschnitt|Seite|Predigt|Nr\.?|Lied|Gruppe|Thema|Schritt|Point|Part|Day|Week|Question|Page)[ \t]$"#)
    private static let listNumber = try! NSRegularExpression(pattern: #"^[ \t]*(\d{1,3})[.)][ \t]"#)

    private static func number(ofLine line: String) -> Int? {
        let ns = line as NSString
        guard let m = listNumber.firstMatch(in: line, range: NSRange(location: 0, length: ns.length)) else { return nil }
        return Int(ns.substring(with: m.range(at: 1)))
    }

    /// Whether the number a line begins with counts the lines of a list: the line above or below goes on counting.
    static func isListNumber(_ n: Int, above: String?, below: String?) -> Bool {
        above.flatMap(number(ofLine:)) == n - 1 || below.flatMap(number(ofLine:)) == n + 1
    }

    /// Whether a line like "1. Mose 3,14" or "2. Kor 5" begins with a book of the Bible rather than a list number.
    static func beginsWithNumberedBook(_ line: String, above: String?, below: String?) -> Bool {
        guard line.first?.isNumber == true else { return false }
        let text = [above ?? "", line, below ?? ""].joined(separator: "\n")
        let start = text.index(text.startIndex, offsetBy: (above ?? "").count + 1)
        return find(in: text).contains { $0.range.lowerBound == start }
    }

    /// All references in a text, in order.
    public static func find(in text: String) -> [Match] {
        guard text.contains(where: \.isNumber) else { return [] }
        let ns = text as NSString
        var out: [Match] = []
        func add(_ range: NSRange, _ ref: BibleRange) {
            guard let r = Range(range, in: text) else { return }
            out.append(Match(range: r, text: String(text[r]), ref: ref))
        }
        var from = 0
        while let m = regex.firstMatch(in: text, options: [.withTransparentBounds, .withoutAnchoringBounds],
                                       range: NSRange(location: from, length: ns.length - from)) {
            from = NSMaxRange(m.range(at: 1))       // "Teil 2 Petrus 1,3": the 2 may belong to the next word
            func g(_ i: Int) -> String? { m.range(at: i).location == NSNotFound ? nil : ns.substring(with: m.range(at: i)) }
            guard let written = g(1), let chapter = g(2).flatMap(Int.init), chapter >= 1 else { continue }
            var name = names[written] != nil ? written : capitals[written] ?? written
            var range = m.range
            // the number in front may belong to a list or to the word before it
            let digits = name.prefix { $0.isNumber || $0 == "." || $0 == " " }
            let rest = String(name.dropFirst(digits.count))
            if let n = name.first?.wholeNumberValue, let short = names[rest] != nil ? rest : capitals[rest] {
                let line = ns.lineRange(for: NSRange(location: range.location, length: 0))
                let before = ns.substring(with: NSRange(location: line.location, length: range.location - line.location))
                var counts = names[name] == nil || chapter > (chapters[names[name] ?? 0] ?? 150)       // 1 John has 5 chapters: "1. Joh 10,11" is John
                if !counts, counted.firstMatch(in: before, range: NSRange(location: 0, length: (before as NSString).length)) != nil { counts = true }
                if !counts, digits.contains("."), before.allSatisfy({ $0 == " " || $0 == "\t" }) {
                    let above = line.location > 0 ? ns.substring(with: ns.lineRange(for: NSRange(location: line.location - 1, length: 0))) : nil
                    let below = NSMaxRange(line) < ns.length ? ns.substring(with: ns.lineRange(for: NSRange(location: NSMaxRange(line), length: 0))) : nil
                    counts = isListNumber(n, above: above, below: below)
                }
                if counts {
                    name = short
                    range = NSRange(location: range.location + digits.utf16.count, length: range.length - digits.utf16.count)
                }
            }
            guard let book = names[name], chapter <= (chapters[book] ?? 150) else { continue }
            let verse = g(3).flatMap(Int.init)
            if verse == 0 { continue }
            if verse == nil && (needsVerse.contains(name) || (name.count < 4 && capitals[name.uppercased()] != nil && written.hasSuffix(name.uppercased()))) {
                continue    // "Am 5" – probably not Amos, "MT 5" not Matthew
            }
            // a lower-case start is a word, not a book ("am 5,24")
            guard let first = name.first, first.isUppercase || first.isNumber else { continue }
            var ref = BibleRange(book: book, chapter: chapter, verse: verse)
            /// What was read as the end is none ("Joh 3,16 - 3 Gedanken"): the passage ends before it.
            func cut(after i: Int) { range.length = NSMaxRange(m.range(at: i)) - range.location }
            if let ec = g(6).flatMap(Int.init) {                                             // Ps 23–24
                if ec > chapter, ec <= (chapters[book] ?? 150) { ref.endChapter = ec } else { cut(after: 2) }
            }
            if let a = g(4).flatMap(Int.init) {
                if let b = g(5).flatMap(Int.init) { ref.endChapter = a; ref.endVerse = b }     // 10,11–11,2
                else { ref.endChapter = chapter; ref.endVerse = a }                          // 10,11–14
                if let ec = ref.endChapter, ec < chapter || ec > (chapters[book] ?? 150) || (ec == chapter && (ref.endVerse ?? 0) < (verse ?? 0)) {
                    ref.endChapter = nil; ref.endVerse = nil
                    cut(after: 3)
                }
            }
            add(range, ref)
            from = NSMaxRange(range)
            // further passages of the same book: "Joh 3,16; 4,2", "Mt 5,3.5"
            guard verse != nil else { continue }
            var pos = NSMaxRange(range), last = ref
            while let f = further.firstMatch(in: text, range: NSRange(location: pos, length: ns.length - pos)) {
                func n(_ i: Int) -> Int? { f.range(at: i).location == NSNotFound ? nil : Int(ns.substring(with: f.range(at: i))) }
                var next = BibleRange(book: book, chapter: n(1) ?? last.endChapter ?? last.chapter, verse: n(2) ?? n(4))
                var stop = f.range(at: f.range(at: 4).location == NSNotFound ? 2 : 4)
                let start = f.range(at: 4).location == NSNotFound ? f.range(at: 1).location : stop.location
                guard next.chapter >= 1, next.chapter <= (chapters[book] ?? 150), let v = next.verse, v > 0,
                      n(4) == nil || v > (last.endVerse ?? last.verse ?? 0) else { break }   // verses of a list go up
                if let e = n(3), e > v { next.endChapter = next.chapter; next.endVerse = e; stop = f.range(at: 3) }
                add(NSRange(location: start, length: NSMaxRange(stop) - start), next)
                pos = NSMaxRange(stop); last = next; from = pos
            }
        }
        return out
    }

    /// The passage of a Logos raw reference ("bible+esv.64.10.11-64.10.14").
    public static func fromLogos(_ raw: String) -> BibleRange? {
        let pattern = #"^bible(?:\+[a-z0-9]*)?\.(\d+)(?:\.(\d+))?(?:\.(\d+))?(?:-(\d+)(?:\.(\d+))?(?:\.(\d+))?)?$"#
        guard let re = try? NSRegularExpression(pattern: pattern, options: .caseInsensitive) else { return nil }
        let t = raw.trimmingCharacters(in: .whitespaces)
        let ns = t as NSString
        guard let m = re.firstMatch(in: t, range: NSRange(location: 0, length: ns.length)) else { return nil }
        func g(_ i: Int) -> Int? { m.range(at: i).location == NSNotFound ? nil : Int(ns.substring(with: m.range(at: i))) }
        guard let book = g(1), let chapter = g(2) else { return nil }
        var r = BibleRange(book: book, chapter: chapter, verse: g(3))
        if g(4) == book, let ec = g(5) { r.endChapter = ec; r.endVerse = g(6) }
        return r
    }
}

extension BibleRefs {
    /// The text with every reference replaced by what `wrap` makes of it (e.g. a link).
    public static func linked(_ text: String, wrap: (BibleRange, String) -> String) -> String {
        let matches = find(in: text)
        guard !matches.isEmpty else { return text }
        var out = ""
        var pos = text.startIndex
        for m in matches {
            out += text[pos..<m.range.lowerBound]
            out += wrap(m.ref, m.text)
            pos = m.range.upperBound
        }
        out += text[pos...]
        return out
    }

    /// The words that are part of a reference ("Röm", "Kor"): abbreviations no dictionary knows.
    public static func words(in text: String) -> Set<String> {
        var out = Set<String>()
        for m in find(in: text) { for w in m.text.split(whereSeparator: { !$0.isLetter }) { out.insert(w.lowercased()) } }
        return out
    }

    /// The distinct passages in a text, in order of first appearance.
    public static func passages(in text: String) -> [BibleRange] {
        var seen = Set<BibleRange>()
        return find(in: text).map(\.ref).filter { seen.insert($0).inserted }
    }
}
