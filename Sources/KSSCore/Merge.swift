import Foundation

/// Word-level three-way merge, used to keep manual corrections when a page is
/// re-recognized after the user wrote more on it.
///
///   base   = what the model read last time (the text the user corrected)
///   ours   = the user's corrected text
///   theirs = what the model reads now (the page got longer / changed)
///
/// Changes from both sides are combined; where both changed the same words,
/// the user's correction wins – but text the new reading adds there is kept.
public enum Merge {
    public static func threeWay(base: String, ours: String, theirs: String) -> String {
        if ours == base { return theirs }
        if theirs == base || theirs == ours { return ours }
        // Lines written since are set aside, only the lines both readings have are merged word by word:
        // a word-level merge finds "matching" words all over the new lines and tears them apart.
        let reading = theirs.components(separatedBy: "\n")
        let (known, added) = addedLines(in: reading, since: base)
        guard !added.isEmpty else { return mergeWords(base: base, ours: ours, theirs: theirs) }
        let rest = known.map { reading[$0] }.joined(separator: "\n")
        let merged = mergeWords(base: base, ours: ours, theirs: rest)
        // what the user has typed in the app at the same place, because it was missing, is not added twice
        let corrected = ours.components(separatedBy: "\n")
        let mine = addedLines(in: corrected, since: base).added.filter { !isBlank(corrected[$0]) }
        let above = lineAbove(corrected, base), aboveNew = lineAbove(reading, base)
        var typed = mine
        let fresh = added.filter { i in
            guard !isBlank(reading[i]),
                  let k = typed.firstIndex(where: { above[$0] == aboveNew[i] && sameLine(corrected[$0], reading[i]) }) else { return true }
            typed.remove(at: k)
            return false
        }
        return insert(fresh, of: reading, known: known, into: merged)
    }

    /// For each line the last line of `base` found above it (-1: none).
    private static func lineAbove(_ lines: [String], _ base: String) -> [Int] {
        let written = lines.indices.filter { !isBlank(lines[$0]) }
        let partner = Dictionary(uniqueKeysWithValues: zip(written, counterparts(written.map { lines[$0] }, base.components(separatedBy: "\n").filter { !isBlank($0) })))
        var last = -1
        return lines.indices.map { i in
            defer { if let p = partner[i], let p { last = p } }
            return last
        }
    }

    private static func sameLine(_ a: String, _ b: String) -> Bool {
        let a = plain(a), b = plain(b)
        guard min(a.count, b.count) >= 8 else { return false }   // "- Gebet" may well stand there twice
        return Double(distance(a, b)) <= 0.35 * Double(max(a.count, b.count))
    }

    /// `text` with the lines only a second reading of the same page has, in their places; nil when there are
    /// none. Where both have different words for the same spot, `text` stays.
    public static func completed(_ text: String, with second: String) -> String? {
        let reading = second.components(separatedBy: "\n"), own = text.components(separatedBy: "\n").filter { !isBlank($0) }
        var (known, added) = addedLines(in: reading, since: text)
        let anchors = known.filter { !isBlank(reading[$0]) }
        let partner = counterparts(anchors.map { reading[$0] }, own)
        // between two lines both have: as many of the new lines as `text` has others there are the same lines
        var drop = Set<Int>()
        for k in -1..<anchors.count {
            let from = k < 0 ? -1 : anchors[k], to = k + 1 < anchors.count ? anchors[k + 1] : reading.count
            let a = k < 0 ? -1 : (partner[k] ?? -1), b = k + 1 < anchors.count ? (partner[k + 1] ?? own.count) : own.count
            let there = added.filter { $0 > from && $0 < to && !isBlank(reading[$0]) }
            guard !there.isEmpty, b - a > 1 else { continue }
            for line in own[(a + 1)..<b] where !line.contains("[[Grafik ") {
                let l = plain(line)
                if let same = there.filter({ !drop.contains($0) }).max(by: { likeness(plain(reading[$0]), l) < likeness(plain(reading[$1]), l) }) {
                    drop.insert(same)
                }
            }
        }
        added.removeAll { drop.contains($0) }
        guard added.contains(where: { !isBlank(reading[$0]) }) else { return nil }
        return MarkdownBlocks.normalizedText(insert(added, of: reading, known: known, into: text))
    }

    private static func mergeWords(base: String, ours: String, theirs: String) -> String {
        if theirs == base || theirs == ours { return ours }
        let b = tokenize(base), a = tokenize(ours), t = tokenize(theirs)
        return merge(base: b, ours: hunks(from: b, to: a), theirs: hunks(from: b, to: t)).joined()
    }

    // MARK: lines written since

    /// The lines of a reading that the earlier text does not have in any form (with the blank lines in
    /// front of them), and the others.
    static func addedLines(in reading: [String], since base: String) -> (known: [Int], added: [Int]) {
        let old = base.components(separatedBy: "\n").filter { !isBlank($0) }
        let written = reading.indices.filter { !isBlank(reading[$0]) }
        let partner = counterparts(written.map { reading[$0] }, old)
        let new = Set(zip(written, partner).filter { $0.1 == nil }.map(\.0))
        var known: [Int] = [], added: [Int] = [], blanks: [Int] = []
        for i in reading.indices {
            if isBlank(reading[i]) { blanks.append(i); continue }
            if new.contains(i) { added += blanks + [i] } else { known += blanks + [i] }
            blanks = []
        }
        return (known + blanks, added)
    }

    private static func insert(_ added: [Int], of reading: [String], known: [Int], into merged: String) -> String {
        var lines = merged.components(separatedBy: "\n")
        let written = lines.indices.filter { !isBlank(lines[$0]) }
        let anchors = known.filter { !isBlank(reading[$0]) }
        let partner = counterparts(anchors.map { reading[$0] }, written.map { lines[$0] })
        var blocks: [Int: [String]] = [:]   // behind which line of the merged text (-1: at the top)
        for i in added {
            var at = -1
            for (k, a) in anchors.enumerated() where a < i { if let p = partner[k] { at = written[p] } }
            // everything known stands above, but the last lines were changed beyond recognition or added
            // by the user: new writing at the end of the page belongs at the end
            if i > (anchors.last ?? -1) { at = written.last ?? -1 }
            blocks[at, default: []].append(reading[i])
        }
        if let last = blocks[-1], !last.isEmpty, let next = anchors.first(where: { $0 > added[0] }), next > 0, isBlank(reading[next - 1]) {
            blocks[-1]!.append("")   // a free line between the new top of the page and the old one
        }
        for at in blocks.keys.sorted(by: >) {
            // blank lines the editor left at the very end are not between the text and what follows
            if at == written.last, blocks[at]!.isEmpty == false { lines.removeSubrange((at + 1)...) }
            lines.insert(contentsOf: blocks[at]!, at: at + 1)
        }
        return lines.joined(separator: "\n")
    }

    private static func isBlank(_ s: String) -> Bool { s.allSatisfy(\.isWhitespace) }

    /// For each line of `new` the line of `old` it is a (different) reading of, in order; nil: a line of its own.
    static func counterparts(_ new: [String], _ old: [String]) -> [Int?] {
        let a = new.map(plain), b = old.map(plain), n = a.count, m = b.count
        guard n > 0, m > 0 else { return Array(repeating: nil, count: n) }
        var alike = [Double](repeating: 0, count: n * m)
        for i in 0..<n { for j in 0..<m { alike[i * m + j] = likeness(a[i], b[j]) } }
        var best = [Double](repeating: 0, count: (n + 1) * (m + 1))
        for i in stride(from: n - 1, through: 0, by: -1) {
            for j in stride(from: m - 1, through: 0, by: -1) {
                var v = max(best[(i + 1) * (m + 1) + j], best[i * (m + 1) + j + 1])
                let s = alike[i * m + j]
                if s >= 0.45 { v = max(v, s + best[(i + 1) * (m + 1) + j + 1]) }
                best[i * (m + 1) + j] = v
            }
        }
        var out = [Int?](repeating: nil, count: n)
        var i = 0, j = 0
        while i < n, j < m {
            let s = alike[i * m + j], v = best[i * (m + 1) + j]
            if s >= 0.45, v == s + best[(i + 1) * (m + 1) + j + 1] { out[i] = j; i += 1; j += 1 }
            else if v == best[(i + 1) * (m + 1) + j] { i += 1 } else { j += 1 }
        }
        return out
    }

    private static func plain(_ line: String) -> [Character] {
        Array(line.trimmingCharacters(in: .whitespaces).lowercased()
            .replacingOccurrences(of: #"^(#+|[-*•]|\d+[.)])\s+(\[[ x]\]\s+)?|\*\*"#, with: "", options: .regularExpression))
    }

    /// How much two lines are the same writing: 1 equal … 0 nothing in common.
    static func likeness(_ a: [Character], _ b: [Character]) -> Double {
        if a == b { return 1 }
        if a.starts(with: "[[grafik") || b.starts(with: "[[grafik") { return 0 }
        guard !a.isEmpty, !b.isEmpty else { return 0 }
        let whole = 1 - Double(distance(a, b)) / Double(max(a.count, b.count))
        let (short, long) = a.count <= b.count ? (a, b) : (b, a)
        guard whole < 0.8, short.count >= 4, long.count > short.count else { return whole }
        // the line was written on
        let start = 1 - Double(distance(short, Array(long.prefix(short.count)))) / Double(short.count)
        return start >= 0.75 ? max(whole, 0.8 * start) : whole
    }

    private static func distance(_ a: [Character], _ b: [Character]) -> Int {
        var row = Array(0...b.count)
        for i in 1...a.count {
            var diagonal = row[0]
            row[0] = i
            for j in 1...b.count {
                let v = min(row[j] + 1, row[j - 1] + 1, diagonal + (a[i - 1] == b[j - 1] ? 0 : 1))
                diagonal = row[j]
                row[j] = v
            }
        }
        return row[b.count]
    }

    /// The model sometimes writes new text straight onto the end of a line it was shown
    /// ("…Anan# Neuer Eintrag", "OkNeuer Eintrag"). New writing is a new line on the paper:
    /// where a line of the new reading is a complete line of the earlier text plus something
    /// that clearly starts a new block, the two are put on separate lines with a blank line.
    public static func separateGluedContinuation(_ text: String, earlier: [String?]) -> String {
        let earlierTexts = earlier.compactMap { $0 }
        let known = Set(earlierTexts.flatMap { $0.components(separatedBy: "\n") }
            .map { $0.trimmingCharacters(in: .whitespaces) }.filter { $0.count >= 2 })
        guard !known.isEmpty else { return text }
        let lastLines = Set(earlierTexts.compactMap { t in
            t.components(separatedBy: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.last { !$0.isEmpty }
        })
        let lines = text.components(separatedBy: "\n")
        var out: [String] = []
        for (i, line) in lines.enumerated() {
            let t = line.trimmingCharacters(in: .whitespaces)
            guard !known.contains(t),
                  let b = known.filter({ t.count > $0.count && t.hasPrefix($0) }).max(by: { $0.count < $1.count }) else {
                out.append(line); continue
            }
            let rest = String(t.dropFirst(b.count))
            let newLinesFollow = lines[(i + 1)...].contains { l in
                let x = l.trimmingCharacters(in: .whitespaces)
                return !x.isEmpty && !known.contains(x)
            }
            if isGlue(line: b, rest: rest, wasLastLine: lastLines.contains(b), newLinesFollow: newLinesFollow) {
                let indent = String(line.prefix { $0 == " " || $0 == "\t" })
                out.append(indent + b)
                out.append("")
                out.append(rest.trimmingCharacters(in: .whitespaces))
            } else {
                out.append(line)
            }
        }
        return out.joined(separator: "\n")
    }

    /// Whether `rest` after a complete earlier line `line` is a new block glued on.
    static func isGlue(line: String, rest: String, wasLastLine: Bool, newLinesFollow: Bool) -> Bool {
        guard let first = rest.first else { return false }
        let trimmed = rest.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return false }
        if startsBlock(trimmed) { return true }                  // "# Titel", "- Punkt", "1. …", "> …"
        let lastChar = line.last ?? " "
        if first.isWhitespace {
            // separated by a space only: a new block if more new lines follow it (a new entry was
            // written) – a word added at the end of the same line stays where it is
            guard let c = trimmed.first, c.isUppercase || c.isNumber else { return false }
            // "Anna" + " Müller" or "prüfen." + " Weiter" may be the same line written on; the last
            // sentence line with a whole new entry of several lines after it is not
            return wasLastLine && newLinesFollow && line.split(separator: " ").count >= 2
        }
        // directly attached
        if first.isUppercase || first.isNumber { return lastChar.isLowercase || ".!?:;,)".contains(lastChar) }
        if ".!?:".contains(lastChar) && first.isLetter { return true }
        return false
    }

    static func startsBlock(_ s: String) -> Bool {
        s.range(of: #"^(#{1,6}\s|[-*•]\s|\d+[.)]\s|>\s?|\[[ xX]\]\s)"#, options: .regularExpression) != nil
    }

    /// Repair for pages hit by the old merge: lines at the end of the model's reading that the
    /// corrected text lacks entirely (text written later, dropped by the old conflict rule) are
    /// appended to the correction. Returns nil when nothing is missing.
    public static func restoreDroppedEnding(corrected: String, reading: String) -> String? {
        func norm(_ s: String) -> String { s.trimmingCharacters(in: .whitespaces).lowercased() }
        let have = Set(corrected.components(separatedBy: "\n").map(norm).filter { !$0.isEmpty })
        var missing: [String] = []
        for line in reading.components(separatedBy: "\n").reversed() {
            let n = norm(line)
            if n.isEmpty { if !missing.isEmpty { missing.insert(line, at: 0) }; continue }
            if have.contains(n) { break }
            // a line the user may have edited (shares most words with a corrected line) ends the search
            let words = Set(n.split(separator: " "))
            let edited = have.contains { h in
                let w = Set(h.split(separator: " "))
                return !w.isEmpty && Double(words.intersection(w).count) / Double(max(words.count, w.count)) >= 0.5
            }
            if edited { break }
            missing.insert(line, at: 0)
        }
        while let first = missing.first, norm(first).isEmpty { missing.removeFirst() }
        guard !missing.isEmpty else { return nil }
        return corrected.trimmingCharacters(in: .whitespacesAndNewlines) + "\n\n" + missing.joined(separator: "\n")
    }

    /// Words and the whitespace between them, so joining restores the text exactly.
    static func tokenize(_ s: String) -> [String] {
        var out: [String] = []
        var current = ""
        var currentIsSpace: Bool?
        for ch in s {
            let isSpace = ch.isWhitespace
            if currentIsSpace == isSpace || currentIsSpace == nil {
                current.append(ch)
            } else {
                out.append(current); current = String(ch)
            }
            currentIsSpace = isSpace
        }
        if !current.isEmpty { out.append(current) }
        return out
    }

    struct Hunk: Equatable {
        var lo: Int          // base range lo..<hi is replaced by `replacement`
        var hi: Int
        var replacement: [String]
        var isInsertion: Bool { lo == hi }
    }

    static func hunks(from base: [String], to other: [String]) -> [Hunk] {
        let diff = other.difference(from: base)
        var removed = Set<Int>(), inserted = Set<Int>()
        for change in diff {
            switch change {
            case .remove(let offset, _, _): removed.insert(offset)
            case .insert(let offset, _, _): inserted.insert(offset)
            }
        }
        var result: [Hunk] = []
        var i = 0, j = 0
        while i < base.count || j < other.count {
            let baseKept = i < base.count && !removed.contains(i)
            let otherKept = j < other.count && !inserted.contains(j)
            if baseKept && otherKept { i += 1; j += 1; continue }
            let lo = i, jlo = j
            while i < base.count && removed.contains(i) { i += 1 }
            while j < other.count && inserted.contains(j) { j += 1 }
            result.append(Hunk(lo: lo, hi: i, replacement: Array(other[jlo..<j])))
        }
        return result
    }

    static func merge(base: [String], ours: [Hunk], theirs: [Hunk]) -> [String] {
        var out: [String] = []
        var pos = 0
        var ia = 0, it = 0
        while ia < ours.count || it < theirs.count {
            // the next hunk by base position (ours first on ties)
            let takeOurs: Bool
            if ia >= ours.count { takeOurs = false }
            else if it >= theirs.count { takeOurs = true }
            else { takeOurs = ours[ia].lo <= theirs[it].lo }
            let first = takeOurs ? ours[ia] : theirs[it]
            var groupA: [Hunk] = [], groupT: [Hunk] = []
            var lo = first.lo, hi = first.hi
            if takeOurs { groupA.append(first); ia += 1 } else { groupT.append(first); it += 1 }
            // collect everything overlapping the group
            var grew = true
            while grew {
                grew = false
                if ia < ours.count, overlaps(ours[ia], lo: lo, hi: hi) {
                    groupA.append(ours[ia]); hi = max(hi, ours[ia].hi); lo = min(lo, ours[ia].lo); ia += 1; grew = true
                }
                if it < theirs.count, overlaps(theirs[it], lo: lo, hi: hi) {
                    groupT.append(theirs[it]); hi = max(hi, theirs[it].hi); lo = min(lo, theirs[it].lo); it += 1; grew = true
                }
                // a corrected word and a piece the new reading inserts right behind it, only a space
                // between: the same word read in pieces ("An na" for "Anna") – decided together.
                // How the diff splits such a span differs between Swift versions; this does not.
                if it < theirs.count, theirs[it].isInsertion, !groupA.isEmpty, onlySpaces(base, hi, theirs[it].lo) {
                    groupT.append(theirs[it]); hi = theirs[it].lo; it += 1; grew = true
                }
                if ia < ours.count, groupT.last?.isInsertion == true, groupA.isEmpty, onlySpaces(base, hi, ours[ia].lo) {
                    groupA.append(ours[ia]); hi = max(hi, ours[ia].hi); ia += 1; grew = true
                }
            }
            // an insertion right where the group before began belongs behind it
            lo = max(lo, pos); hi = max(hi, lo)
            out.append(contentsOf: base[pos..<lo])
            let versionA = apply(groupA, base: base, lo: lo, hi: hi)
            let versionT = apply(groupT, base: base, lo: lo, hi: hi)
            if groupT.isEmpty { out.append(contentsOf: versionA) }
            else if groupA.isEmpty { out.append(contentsOf: versionT) }
            else if lo == hi { out.append(contentsOf: bothAdded(ours: versionA, theirs: versionT)) }
            else { out.append(contentsOf: resolve(ours: versionA, theirs: versionT)) }
            pos = hi
        }
        out.append(contentsOf: base[pos...])
        return out
    }

    /// Both sides only added text at the same spot – e.g. the user appended a word in the app
    /// and wrote more on the paper: keep both, the user's addition first.
    static func bothAdded(ours a: [String], theirs t: [String]) -> [String] {
        if a == t || t.starts(with: a) { return t }
        if a.starts(with: t) { return a }
        return a + t
    }

    /// Both sides changed the same spot. The user's words win – but whatever the new
    /// reading *adds* (text written on the Scribe since) must not get lost with them:
    /// the new reading often repeats the corrected words and continues right after them.
    static func resolve(ours a: [String], theirs t: [String]) -> [String] {
        if a == t { return a }
        if t.starts(with: a) || t.reversed().starts(with: a.reversed()) { return t }  // pure extension
        var out: [String] = []
        var pos = 0
        for h in coalesced(hunks(from: a, to: t), in: a) {
            out.append(contentsOf: a[pos..<h.lo])
            let kept = Array(a[h.lo..<h.hi])          // the user's words in this span stay
            let extra = h.replacement.count - kept.count
            if kept.allSatisfy({ $0.allSatisfy(\.isWhitespace) }) {
                // only spacing differs: line breaks and blank lines come from the paper, i.e. the reading
                out.append(contentsOf: h.replacement)
            } else if kept.isEmpty {
                out.append(contentsOf: h.replacement)   // only new text here: take it
            } else if extra > 0 {
                // the new reading has more here than it replaces: keep the user's words and
                // add the surplus on the side where it is (compare which end matches better)
                let r = h.replacement
                let atEnd = similarity(kept, Array(r.prefix(kept.count))) >= similarity(kept, Array(r.suffix(kept.count)))
                let surplus = atEnd ? Array(r.suffix(extra)) : Array(r.prefix(extra))
                // real new writing starts a new line or is more than one word; a single extra
                // fragment is just the old words read differently ("An na" for "Anna")
                let words = surplus.filter { !$0.allSatisfy(\.isWhitespace) }.count
                if surplus.contains(where: { $0.contains("\n") }) || words >= 2 {
                    out.append(contentsOf: atEnd ? kept + surplus : surplus + kept)
                } else {
                    out.append(contentsOf: kept)
                }
            } else {
                out.append(contentsOf: kept)            // a different reading of the user's words
            }
            pos = h.hi
        }
        out.append(contentsOf: a[pos...])
        return out
    }

    /// How alike two token runs are (shared characters at the same positions, roughly).
    private static func similarity(_ x: [String], _ y: [String]) -> Int {
        zip(x, y).reduce(0) { sum, pair in
            let (p, q) = (Array(pair.0.lowercased()), Array(pair.1.lowercased()))
            return sum + zip(p, q).filter { $0 == $1 }.count + (pair.0 == pair.1 ? 2 : 0)
        }
    }

    /// Neighbouring hunks with only a space between them are one change ("Anna" read as "An na"
    /// may come out of the diff as a replacement plus an insertion, depending on the Swift version).
    static func coalesced(_ hunks: [Hunk], in base: [String]) -> [Hunk] {
        var out: [Hunk] = []
        for h in hunks {
            if var last = out.last, onlySpaces(base, last.hi, h.lo) {
                last.replacement += Array(base[last.hi..<h.lo]) + h.replacement
                last.hi = h.hi
                out[out.count - 1] = last
            } else {
                out.append(h)
            }
        }
        return out
    }

    /// Base tokens `from..<to` are only spaces within one line (and there is at least one).
    private static func onlySpaces(_ base: [String], _ from: Int, _ to: Int) -> Bool {
        guard from < to, to <= base.count else { return false }
        return base[from..<to].allSatisfy { $0.allSatisfy { $0 == " " || $0 == "\t" } }
    }

    private static func overlaps(_ h: Hunk, lo: Int, hi: Int) -> Bool {
        if h.lo < hi && h.hi > lo { return true }                     // real overlap
        if h.isInsertion && lo == hi && h.lo == lo { return true }   // two insertions at one spot
        if h.isInsertion && h.lo > lo && h.lo < hi { return true }   // insertion inside a replaced span
        if lo == hi && h.lo < lo && h.hi > lo { return true }         // span around a pending insertion
        return false
    }

    private static func apply(_ hunks: [Hunk], base: [String], lo: Int, hi: Int) -> [String] {
        var out: [String] = []
        var pos = lo
        for h in hunks.sorted(by: { ($0.lo, $0.hi) < ($1.lo, $1.hi) }) {
            if h.lo > pos { out.append(contentsOf: base[pos..<h.lo]) }
            out.append(contentsOf: h.replacement)
            pos = max(pos, h.hi)
        }
        if pos < hi { out.append(contentsOf: base[pos..<hi]) }
        return out
    }
}
