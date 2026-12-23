import Foundation

// Learning from the user's corrections.
//
// Evidence is what the user *did*, recorded when they did it:
//   * every saved correction is logged on the page as word edits (`PageRecord.edits`). Diffing the
//     model's reading against the final text later would also "learn" whatever a merge or a glued
//     reading changed – that is not the user's work and must never become a rule;
//   * an automatic fix the user undid is logged as a rejection (`PageRecord.rejectedFixes`).
//
// From that the profile derives
//   * correction rules   – "Muller" corrected to "Müller" on two occasions, never kept: fix it right away
//   * a vocabulary       – names and terms the user had to type that no dictionary knows
//   * style preferences  – e.g. lists always turned into checkboxes, underlines never bold
//   * handwriting traits – letters the model mixes up in this hand (u/ü, a/o …)
//   * statistics         – how much still needs correcting, week by week
//
// A correction of one valid word into another ("Rad" → "Rat") depends on the context: "Rad"
// may well be meant elsewhere. Such a rule is never applied automatically and never given to
// the model as a general rule – it is only suggested where the context matches, and hinted to
// the model together with its context.
//
// The profile is rebuilt from the library each time (pure function, no counters to drift).

// MARK: - stored on a page

/// A learned correction the app applied to a fresh reading.
public struct AutoFix: Codable, Hashable, Sendable {
    public enum Kind: String, Codable, Sendable { case word, style }
    public var from: String
    public var to: String
    public var kind: Kind
    public var count: Int

    public init(from: String, to: String, kind: Kind = .word, count: Int = 1) {
        self.from = from; self.to = to; self.kind = kind; self.count = count
    }
}

/// One word-level correction the user made on a page.
public struct CorrectionEdit: Codable, Hashable, Sendable {
    public var from: String
    public var to: String
    /// The neighbouring words in the line (the context of a valid-word correction).
    public var before: String
    public var after: String
    /// The corrected line (shortened), to show where it was learned.
    public var line: String
    public var date: Date?
    /// Edits made in one go on many pages ("correct everywhere") count as one occasion.
    public var occasion: String?

    public init(from: String, to: String, before: String = "", after: String = "", line: String = "",
                date: Date? = nil, occasion: String? = nil) {
        self.from = from; self.to = to; self.before = before; self.after = after; self.line = line
        self.date = date; self.occasion = occasion
    }
}

// MARK: - user settings and hand-made entries

public struct LearningOverrides: Codable, Sendable, Equatable {
    /// Learn from corrections at all.
    public var learn = true
    /// Apply rules with enough evidence to new readings.
    public var autoApply = true
    /// Tell the model the vocabulary and known misreadings.
    public var hintModel = true
    /// Rule ids the user wants applied always / never.
    public var forced: Set<String> = []
    public var disabled: Set<String> = []
    public var manualRules: [ManualRule] = []
    /// Words added by hand / learned words the user removed.
    public var words: [String] = []
    public var hiddenWords: Set<String> = []
    /// "Start over": corrections made before this date teach nothing.
    public var since: Date?

    public struct ManualRule: Codable, Hashable, Sendable {
        public var from: String
        public var to: String
        public init(from: String, to: String) { self.from = from; self.to = to }
    }

    public init() {}

    public init(from decoder: Decoder) throws {   // every field optional: older/newer files load
        let c = try decoder.container(keyedBy: CodingKeys.self)
        learn = try c.decodeIfPresent(Bool.self, forKey: .learn) ?? true
        autoApply = try c.decodeIfPresent(Bool.self, forKey: .autoApply) ?? true
        hintModel = try c.decodeIfPresent(Bool.self, forKey: .hintModel) ?? true
        forced = try c.decodeIfPresent(Set<String>.self, forKey: .forced) ?? []
        disabled = try c.decodeIfPresent(Set<String>.self, forKey: .disabled) ?? []
        manualRules = try c.decodeIfPresent([ManualRule].self, forKey: .manualRules) ?? []
        words = try c.decodeIfPresent([String].self, forKey: .words) ?? []
        hiddenWords = try c.decodeIfPresent(Set<String>.self, forKey: .hiddenWords) ?? []
        since = try c.decodeIfPresent(Date.self, forKey: .since)
    }

    /// What can move to another Mac: hand-made rules, rules learned with enough evidence,
    /// the vocabulary and the switches. (The evidence itself lives in the library.)
    public static func exported(from p: LearningProfile) -> LearningOverrides {
        var o = p.overrides
        for r in p.rules where r.state.applies && !o.manualRules.contains(where: { $0.from == r.from && $0.to == r.to }) {
            o.manualRules.append(ManualRule(from: r.from, to: r.to))
        }
        o.words = Array(Set(o.words).union(p.vocabulary.map(\.word))).sorted()
        o.forced = []
        o.since = nil
        return o
    }

    /// Add what another Mac learned to this one.
    public mutating func merge(_ other: LearningOverrides) {
        for r in other.manualRules where !manualRules.contains(r) { manualRules.append(r) }
        words = Array(Set(words).union(other.words)).sorted()
        disabled.formUnion(other.disabled)
        hiddenWords.formUnion(other.hiddenWords)
    }
}

// MARK: - profile parts

public enum RuleState: String, Codable, Sendable {
    /// Enough evidence: applied to new readings.
    case active
    /// Seen, but not often enough (or the word was also kept as read): only a hint for the model.
    case learning
    /// Switched off by the user.
    case off
    /// Added or forced by the user: always applied.
    case manual
    /// A valid word corrected into another one: depends on the context – only suggested there.
    case suggest

    public var applies: Bool { self == .active || self == .manual }
}

public struct LearnedRule: Hashable, Sendable, Identifiable {
    public var from: String
    public var to: String
    /// On how many occasions the user made this correction (pages / "correct everywhere" runs).
    public var count: Int
    /// How often the same reading was left as it was on pages the user worked on (counter-evidence).
    public var kept: Int
    /// How often an automatic fix by this rule was undone.
    public var rejected: Int = 0
    /// How often it was applied automatically (still in place).
    public var applied: Int
    /// The reading is a valid word itself (so it may be meant elsewhere).
    public var fromIsWord: Bool = false
    /// Neighbouring words seen with the correction (lower-cased) – where a suggestion fits.
    public var neighbors: Set<String> = []
    /// "einen Rad geben" → "einen Rat geben": the correction in its context.
    public var contexts: [String] = []
    public var state: RuleState
    public var lastSeen: Date?
    /// A line where the correction was made, and where (notebook, page).
    public var example: String
    public var source: String

    public var id: String { Self.id(from, to) }
    public static func id(_ from: String, _ to: String) -> String { from + "\u{2192}" + to }
}

public enum LineKind: String, Codable, Sendable, CaseIterable {
    case plain, h1, h2, h3, bullet, check, number, quote
}

public struct StyleRule: Hashable, Sendable, Identifiable {
    public enum Change: Hashable, Sendable {
        case line(from: LineKind, to: LineKind)
        case dropBold
    }
    public var change: Change
    public var count: Int
    public var kept: Int
    public var state: RuleState

    public var id: String {
        switch change {
        case .line(let a, let b): return "style:\(a.rawValue)>\(b.rawValue)"
        case .dropBold: return "style:dropBold"
        }
    }
}

public struct VocabWord: Hashable, Sendable, Identifiable {
    public var word: String
    /// Pages on which the user had to type it.
    public var count: Int
    public var manual: Bool
    public var id: String { word }
}

/// Letters the model reads wrongly in this handwriting: it read `read` where `meant` was written.
public struct Confusion: Hashable, Sendable, Identifiable {
    public var read: String
    public var meant: String
    public var count: Int
    public var examples: [String]
    public var id: String { read + ">" + meant }
}

public struct WeekStat: Hashable, Sendable, Identifiable {
    public var start: Date
    public var pages: Int
    public var words: Int
    /// Words the user changed on these pages.
    public var manualEdits: Int
    /// Learned corrections applied automatically.
    public var autoFixes: Int
    public var id: Date { start }
}

public struct LearningTotals: Hashable, Sendable {
    public var pages = 0
    public var correctedPages = 0
    public var words = 0
    public var manualEdits = 0
    public var autoFixes = 0
    /// Last 30 days: changed words per 100 read words (nil without pages).
    public var recentEditRate: Double?
    /// The 30 days before that, for the trend.
    public var earlierEditRate: Double?
}

/// A page as input for learning.
public struct LearningSample: Sendable {
    public var raw: String
    /// What the user was shown (the reading with learned fixes); nil: the raw reading.
    public var shown: String?
    public var final: String
    public var edited: Bool
    /// When the page was read (weekly statistics).
    public var date: Date?
    /// When the user last corrected it (for "start over"); nil: same as `date`.
    public var correctedAt: Date?
    public var autoFixes: [AutoFix]
    /// The user's logged word corrections. nil: a page corrected before the log existed –
    /// derived once from what the user was shown and what they kept.
    public var edits: [CorrectionEdit]?
    /// Automatic fixes the user undid.
    public var rejected: [AutoFix]
    public var source: String
    /// Identity of the page (an occasion of a correction).
    public var key: String

    public init(raw: String, shown: String? = nil, final: String, edited: Bool, date: Date? = nil, correctedAt: Date? = nil,
                autoFixes: [AutoFix] = [], edits: [CorrectionEdit]? = nil, rejected: [AutoFix] = [], source: String = "",
                key: String = UUID().uuidString) {
        self.raw = raw; self.shown = shown; self.final = final; self.edited = edited; self.date = date; self.correctedAt = correctedAt
        self.autoFixes = autoFixes; self.edits = edits; self.rejected = rejected; self.source = source; self.key = key
    }
}

// MARK: - the profile

public struct LearningProfile: Sendable {
    public var rules: [LearnedRule] = []
    public var styles: [StyleRule] = []
    public var vocabulary: [VocabWord] = []
    public var confusions: [Confusion] = []
    public var weeks: [WeekStat] = []
    public var totals = LearningTotals()
    public var overrides = LearningOverrides()

    public init() {}
    public static let empty = LearningProfile()

    public var activeRuleCount: Int { rules.filter(\.state.applies).count + styles.filter(\.state.applies).count }
    public var vocabularySet: Set<String> { Set(vocabulary.map(\.word)) }

    // MARK: apply

    /// The learned corrections applied to a fresh reading.
    public func apply(_ text: String) -> (text: String, fixes: [AutoFix]) {
        var out = text
        var fixes: [AutoFix] = []
        // longer readings first, so a phrase rule wins over a rule for one of its words
        let applying = rules.filter(\.state.applies).sorted { ($0.from.count, $0.from) > ($1.from.count, $1.from) }
        for r in applying {
            let (t, n) = Learning.replaceWord(in: out, r.from, with: r.to)
            if n > 0 { out = t; fixes.append(AutoFix(from: r.from, to: r.to, kind: .word, count: n)) }
        }
        for s in styles where s.state.applies {
            let (t, n) = Learning.applyStyle(s.change, to: out)
            guard n > 0 else { continue }
            out = t
            switch s.change {
            case .line(let a, let b): fixes.append(AutoFix(from: a.rawValue, to: b.rawValue, kind: .style, count: n))
            case .dropBold: fixes.append(AutoFix(from: "**", to: "", kind: .style, count: n))
            }
        }
        return (out, fixes)
    }

    /// A word from the personal vocabulary the given (unknown) word is probably a misreading of.
    public func suggestion(for word: String) -> String? {
        let w = word.lowercased()
        guard w.count >= 4 else { return nil }
        var best: (String, Int)?
        for v in vocabulary where v.word.lowercased() != w {
            let d = Learning.editDistance(w, v.word.lowercased(), limit: 2)
            let allowed = v.word.count >= 8 ? 2 : 1
            guard d <= allowed else { continue }
            if best == nil || d < best!.1 { best = (v.word, d) }
        }
        return best?.0
    }

    /// Corrections worth suggesting in a text: valid-word corrections where a neighbouring word
    /// matches the context they were made in, and misreadings seen once (not yet automatic).
    public func ruleSuggestions(in text: String) -> [(word: String, replacement: String)] {
        var out: [(String, String)] = []
        for r in rules where r.state == .suggest || (r.state == .learning && r.rejected == 0 && !r.fromIsWord) {
            for occ in Learning.occurrences(of: r.from, in: text) {
                if r.state == .suggest && !(r.neighbors.contains(occ.before) || r.neighbors.contains(occ.after)) { continue }
                out.append((occ.word, occ.word == r.from ? r.to : Learning.capitalizedFirst(r.to)))
                break
            }
        }
        return out
    }

    // MARK: prompt

    /// Short personal notes for the model. Empty when there is nothing (or hints are off).
    public func promptHints(maxWords: Int = 60, maxRules: Int = 20) -> String {
        guard overrides.hintModel else { return "" }
        var parts: [String] = []
        let words = vocabulary.sorted { ($0.manual ? 1 : 0, $0.count) > ($1.manual ? 1 : 0, $1.count) }
            .prefix(maxWords).map(\.word)
        if !words.isEmpty {
            parts.append("- Namen und Begriffe, die in diesen Notizen vorkommen: " + words.joined(separator: ", "))
        }
        // only misreadings that are no word themselves – "Rad" may be meant, "Muller" never is
        let misreadings = rules.filter { [.active, .learning, .manual].contains($0.state) && !$0.fromIsWord
            && $0.rejected == 0 && ($0.state == .manual || $0.count > $0.kept) && $0.from.count >= 2 }
            .sorted { $0.count > $1.count }.prefix(maxRules)
            .map { "„\($0.from)“ ist „\($0.to)“" }
        if !misreadings.isEmpty {
            parts.append("- Früher falsch gelesen (richtig ist jeweils das Zweite): " + misreadings.joined(separator: "; "))
        }
        let inContext = rules.filter { $0.state == .suggest && $0.rejected == 0 }.sorted { $0.count > $1.count }
            .flatMap { $0.contexts.prefix(2) }.prefix(10)
        if !inContext.isEmpty {
            parts.append("- Nur in diesem Zusammenhang korrigiert (anderswo kann das gelesene Wort richtig sein): "
                         + inContext.joined(separator: "; "))
        }
        let traits = confusions.filter { $0.count >= 2 }.prefix(5).map { "„\($0.meant)“ (nicht „\($0.read)“)" }
        if !traits.isEmpty {
            parts.append("- In dieser Handschrift wurde öfter verwechselt – gemeint war: " + traits.joined(separator: ", "))
        }
        guard !parts.isEmpty else { return "" }
        return "Persönliche Hinweise aus früheren Korrekturen dieser Person (nur verwenden, wenn es zur " +
            "Handschrift passt – nichts ergänzen, was nicht dasteht):\n" + parts.joined(separator: "\n")
    }

    // MARK: build

    /// `knownWord(word, context)`: whether a dictionary knows the word in the language of the
    /// context (the app asks the macOS spell checker). nil: treat every reading as a misreading.
    public static func build(samples: [LearningSample], overrides: LearningOverrides, now: Date = Date(),
                             knownWord: ((String, String) -> Bool)? = nil) -> LearningProfile {
        var p = LearningProfile()
        p.overrides = overrides

        struct Acc {
            var occasions: Set<String> = []
            var lastSeen: Date?
            var example = ""
            var source = ""
            var neighbors: Set<String> = []
            var contexts: [String] = []
        }
        var pairs: [String: (from: String, to: String, acc: Acc)] = [:]
        var reviewedFinals: [String] = []
        var rejections: [String: Int] = [:]
        var lineChanges: [String: Set<String>] = [:]     // "bullet>check" → pages
        var lineKept: [LineKind: Set<String>] = [:]
        var boldDropped = Set<String>(), boldKept = Set<String>()
        var typed: [String: (pages: Set<String>, context: String)] = [:]
        var applied: [String: Int] = [:]

        var weeks: [Date: WeekStat] = [:]
        var cal = Calendar(identifier: .iso8601)
        cal.timeZone = TimeZone(identifier: "UTC") ?? .current
        let recentStart = now.addingTimeInterval(-30 * 86_400), earlierStart = now.addingTimeInterval(-60 * 86_400)
        var recent = (words: 0, edits: 0), earlier = (words: 0, edits: 0)

        for s in samples {
            let shown = s.shown ?? s.raw
            // what the user changed by hand – automatic fixes are not their work
            let work = s.edited ? Learning.observe(raw: shown, final: s.final) : nil
            let edits = work?.wordEdits ?? 0
            let words = Learning.wordCount(s.final)
            let autos = s.autoFixes.reduce(0) { $0 + $1.count }
            for f in s.autoFixes where f.kind == .word { applied[LearnedRule.id(f.from, f.to), default: 0] += f.count }
            p.totals.pages += 1
            p.totals.words += words
            p.totals.manualEdits += edits
            p.totals.autoFixes += autos
            if edits > 0 { p.totals.correctedPages += 1 }
            if let d = s.date {
                if d >= recentStart { recent.words += words; recent.edits += edits }
                else if d >= earlierStart { earlier.words += words; earlier.edits += edits }
                let start = cal.dateInterval(of: .weekOfYear, for: d)?.start ?? d
                var w = weeks[start] ?? WeekStat(start: start, pages: 0, words: 0, manualEdits: 0, autoFixes: 0)
                w.pages += 1; w.words += words; w.manualEdits += edits; w.autoFixes += autos
                weeks[start] = w
            }
            guard overrides.learn, (overrides.since.map { (s.correctedAt ?? s.date ?? .distantPast) >= $0 } ?? true) else { continue }
            for f in s.rejected { rejections[f.kind == .word ? LearnedRule.id(f.from, f.to) : Learning.styleID(f), default: 0] += 1 }
            // a page counts as looked at when the user changed words or lines on it (ticking a box is not proofreading)
            guard let work, work.wordEdits > 0 || !work.lineChanges.isEmpty || work.boldDropped > 0 || !s.rejected.isEmpty else { continue }
            reviewedFinals.append(s.final)

            let log = s.edits ?? Learning.derivedEdits(shown: shown, final: s.final, date: s.correctedAt ?? s.date)
            var seenHere = Set<String>()
            for e in log where seenHere.insert(LearnedRule.id(e.from, e.to)).inserted {
                let key = LearnedRule.id(e.from, e.to)
                var entry = pairs[key] ?? (e.from, e.to, Acc())
                entry.acc.occasions.insert(e.occasion ?? s.key)
                let when = e.date ?? s.correctedAt ?? s.date
                if entry.acc.lastSeen == nil || (when ?? .distantPast) >= (entry.acc.lastSeen ?? .distantPast) {
                    entry.acc.lastSeen = when
                    entry.acc.example = e.line
                    entry.acc.source = s.source
                }
                for n in [e.before, e.after] where !n.isEmpty { entry.acc.neighbors.insert(n.lowercased()) }
                if entry.acc.contexts.count < 3, !e.before.isEmpty || !e.after.isEmpty {
                    let phrase = { (w: String) in [e.before, w, e.after].filter { !$0.isEmpty }.joined(separator: " ") }
                    let c = "„\(phrase(e.from))“ war „\(phrase(e.to))“"
                    if !entry.acc.contexts.contains(c) { entry.acc.contexts.append(c) }
                }
                pairs[key] = entry
                // words the user had to type (not just moved around)
                let fromWords = Set(Learning.words(e.from).map(Learning.core))
                for w in Learning.words(e.to).map(Learning.core) where w.count >= 3 && w.contains(where: \.isLetter)
                    && !fromWords.contains(w) && !Learning.stopwords.contains(w.lowercased()) {
                    var t = typed[w] ?? ([], e.line)
                    t.pages.insert(e.occasion ?? s.key)
                    typed[w] = t
                }
            }
            for c in Set(work.lineChanges.map { "\($0.0.rawValue)>\($0.1.rawValue)" }) { lineChanges[c, default: []].insert(s.key) }
            for k in work.lineKept.keys { lineKept[k, default: []].insert(s.key) }
            if work.boldDropped > 0 { boldDropped.insert(s.key) } else if work.boldKept > 0 { boldKept.insert(s.key) }
        }

        // rules
        var byFrom: [String: Int] = [:]
        for (_, e) in pairs { byFrom[e.from, default: 0] += e.acc.occasions.count }
        func keptCount(_ from: String) -> Int {
            reviewedFinals.reduce(0) { $0 + Learning.replaceWord(in: $1, from, with: from).1 }
        }
        func isWord(_ from: String, _ context: String) -> Bool {
            guard let knownWord else { return false }
            let ws = Learning.words(from).map(Learning.core).filter { !$0.isEmpty }
            return !ws.isEmpty && ws.allSatisfy { knownWord($0, context.isEmpty ? from : context) }
        }
        var rules: [LearnedRule] = pairs.values.map { e in
            let count = e.acc.occasions.count
            let kept = keptCount(e.from) + (byFrom[e.from, default: 0] - count)
            return LearnedRule(from: e.from, to: e.to, count: count, kept: kept,
                               rejected: rejections[LearnedRule.id(e.from, e.to), default: 0],
                               applied: applied[LearnedRule.id(e.from, e.to), default: 0],
                               fromIsWord: isWord(e.from, e.acc.example), neighbors: e.acc.neighbors,
                               contexts: e.acc.contexts, state: .learning,
                               lastSeen: e.acc.lastSeen, example: e.acc.example, source: e.acc.source)
        }
        for m in overrides.manualRules where !rules.contains(where: { $0.from == m.from && $0.to == m.to }) {
            rules.append(LearnedRule(from: m.from, to: m.to, count: 0, kept: keptCount(m.from),
                                     rejected: rejections[LearnedRule.id(m.from, m.to), default: 0],
                                     applied: applied[LearnedRule.id(m.from, m.to), default: 0],
                                     fromIsWord: isWord(m.from, ""), state: .manual, lastSeen: nil, example: "", source: ""))
        }
        let manualIDs = Set(overrides.manualRules.map { LearnedRule.id($0.from, $0.to) })
        for i in rules.indices {
            let r = rules[i]
            if overrides.disabled.contains(r.id) { rules[i].state = .off }
            else if manualIDs.contains(r.id) || overrides.forced.contains(r.id) { rules[i].state = .manual }
            else if r.fromIsWord { rules[i].state = .suggest }
            else { rules[i].state = Self.state(count: r.count, kept: r.kept + 3 * r.rejected, threshold: 2) }
        }
        p.rules = rules.sorted { ($0.count + $0.applied, $0.from) > ($1.count + $1.applied, $1.from) }

        // style: only changes that are safe to repeat (no "every line becomes a heading"), counted per page
        var styles: [StyleRule] = []
        for (key, pages) in lineChanges {
            let ab = key.split(separator: ">").map(String.init)
            guard ab.count == 2, let a = LineKind(rawValue: ab[0]), let b = LineKind(rawValue: ab[1]),
                  Learning.styleChangeIsRepeatable(a, b) else { continue }
            let kept = lineKept[a, default: []].subtracting(pages).count
            styles.append(StyleRule(change: .line(from: a, to: b), count: pages.count, kept: kept, state: .learning))
        }
        if !boldDropped.isEmpty {
            styles.append(StyleRule(change: .dropBold, count: boldDropped.count, kept: boldKept.count, state: .learning))
        }
        for i in styles.indices {
            let id = styles[i].id
            if overrides.disabled.contains(id) { styles[i].state = .off }
            else if overrides.forced.contains(id) { styles[i].state = .manual }
            else { styles[i].state = Self.state(count: styles[i].count, kept: styles[i].kept + 3 * rejections[id, default: 0], threshold: 3) }
        }
        p.styles = styles.sorted { $0.count > $1.count }

        // vocabulary: what the user had to type and no dictionary knows (names, terms), plus hand-added words
        var vocab: [String: VocabWord] = [:]
        for (w, t) in typed where !overrides.hiddenWords.contains(w) && !(knownWord?(w, t.context) ?? false) {
            vocab[w] = VocabWord(word: w, count: t.pages.count, manual: false)
        }
        for w in overrides.words where !w.isEmpty {
            vocab[w] = VocabWord(word: w, count: vocab[w]?.count ?? 0, manual: true)
        }
        p.vocabulary = vocab.values.sorted { ($0.count, $1.word.lowercased()) > ($1.count, $0.word.lowercased()) }

        p.confusions = Learning.confusions(in: p.rules.filter { $0.state != .off && $0.state != .suggest && $0.count > 0 })
        p.weeks = weeks.values.sorted { $0.start < $1.start }
        if recent.words > 0 { p.totals.recentEditRate = Double(recent.edits) * 100 / Double(recent.words) }
        if earlier.words > 0 { p.totals.earlierEditRate = Double(earlier.edits) * 100 / Double(earlier.words) }
        return p
    }

    /// Active when made at least `threshold` times and the reading was hardly ever kept.
    static func state(count: Int, kept: Int, threshold: Int) -> RuleState {
        count >= threshold && kept * 3 < count ? .active : .learning
    }
}

// MARK: - observation of one page

public enum Learning {
    public struct Substitution: Hashable, Sendable {
        public var from: String
        public var to: String
        /// The corrected line (shortened).
        public var context: String
        /// The words next to it in the line (without punctuation), "" at the line's ends.
        public var before: String = ""
        public var after: String = ""
    }

    struct Observation {
        var substitutions: [Substitution] = []
        var unchanged: [String: Int] = [:]
        var lineChanges: [(LineKind, LineKind)] = []
        var lineKept: [LineKind: Int] = [:]
        var boldDropped = 0
        var boldKept = 0
        var wordEdits = 0
    }

    /// The word-level corrections between two versions of a page (e.g. before and after an edit).
    public static func substitutions(from old: String, to new: String) -> [Substitution] {
        observe(raw: old, final: new).substitutions
    }

    static func observe(raw: String, final: String) -> Observation {
        var o = Observation()
        guard raw != final else {
            for line in lines(raw) {
                let p = parse(line)
                countUnchanged(words(clean(p.content)), into: &o.unchanged)
                o.lineKept[p.kind, default: 0] += 1
            }
            return o
        }
        let a = lines(raw), b = lines(final)
        var pairsOfLines: [(String, String)] = []
        // walk the diff: equal lines, and pairs of changed lines that belong together
        var i = 0
        for h in Merge.hunks(from: a, to: b) {
            while i < h.lo { pairsOfLines.append((a[i], a[i])); i += 1 }
            let removed = Array(a[h.lo..<h.hi]), inserted = h.replacement
            var used = Set<Int>()
            var lastJ = -1
            for r in removed {
                var best: (Int, Double)?
                for (j, ins) in inserted.enumerated() where j > lastJ && !used.contains(j) {
                    let s = similarity(parse(r).content, parse(ins).content)
                    if s >= 0.35 && (best == nil || s > best!.1) { best = (j, s) }
                }
                if let (j, _) = best {
                    used.insert(j); lastJ = j
                    pairsOfLines.append((r, inserted[j]))
                } else {
                    o.wordEdits += words(r).count   // deleted line
                }
            }
            for (j, ins) in inserted.enumerated() where !used.contains(j) { o.wordEdits += words(ins).count }
            i = h.hi
        }
        while i < a.count { pairsOfLines.append((a[i], a[i])); i += 1 }

        for (r, f) in pairsOfLines {
            let pr = parse(r), pf = parse(f)
            if pr.kind != pf.kind { o.lineChanges.append((pr.kind, pf.kind)) } else { o.lineKept[pr.kind, default: 0] += 1 }
            var rc = pr.content, fc = pf.content
            let rb = rc.contains("**"), fb = fc.contains("**")
            if rb && !fb { o.boldDropped += 1 } else if rb && fb { o.boldKept += 1 }
            rc = clean(rc); fc = clean(fc)
            let rw = words(rc), fw = words(fc)
            if rw == fw { countUnchanged(rw, into: &o.unchanged); continue }
            var k = 0
            for h in Merge.hunks(from: rw, to: fw) {
                countUnchanged(Array(rw[k..<h.lo]), into: &o.unchanged)
                k = h.hi
                let rem = Array(rw[h.lo..<h.hi]), ins = h.replacement
                o.wordEdits += max(rem.count, ins.count)
                let before = h.lo > 0 ? core(rw[h.lo - 1]) : "", after = h.hi < rw.count ? core(rw[h.hi]) : ""
                for (x, y) in pairUp(rem, ins) {
                    if let s = rule(x, y) {
                        o.substitutions.append(Substitution(from: s.0, to: s.1, context: shorten(fc), before: before, after: after))
                    }
                }
            }
            countUnchanged(Array(rw[k...]), into: &o.unchanged)
        }
        return o
    }

    /// Words removed and inserted at one spot, as pairs that are corrections of each other.
    static func pairUp(_ rem: [String], _ ins: [String]) -> [(String, String)] {
        guard !rem.isEmpty, !ins.isEmpty else { return [] }
        if rem.count == ins.count && rem.count <= 6 {
            return zip(rem, ins).filter { x, y in
                rem.count == 1 || similarity(core(x), core(y)) >= 0.4 || max(core(x).count, core(y).count) <= 3
            }
        }
        // split or joined words ("Ober bayern" → "Oberbayern")
        if rem.count <= 3 && ins.count <= 3 {
            let x = rem.joined(separator: " "), y = ins.joined(separator: " ")
            if similarity(x.replacingOccurrences(of: " ", with: ""), y.replacingOccurrences(of: " ", with: "")) >= 0.6 {
                return [(x, y)]
            }
        }
        return []
    }

    static let edgePunctuation = Set(".,;:!?\"'()„“”‚‘’«»…")

    /// The correction rule a word pair stands for, or nil for edits that are no misreading
    /// (punctuation only, numbers, rewrites).
    static func rule(_ x: String, _ y: String) -> (String, String)? {
        var a = Array(x), b = Array(y)
        while let p = a.last, let q = b.last, p == q, edgePunctuation.contains(p) { a.removeLast(); b.removeLast() }
        while let p = a.first, let q = b.first, p == q, edgePunctuation.contains(p) { a.removeFirst(); b.removeFirst() }
        var from = String(a), to = String(b)
        let cf = core(from), ct = core(to)
        guard !cf.isEmpty, !ct.isEmpty, cf != ct else { return nil }                  // punctuation only
        // markup, glued words ("AnanNeuer", "Ok#") and far longer/shorter text are no misreading of a word
        let markup = Set("#*|[]<>`_~\\/=+")
        if from.contains(where: { markup.contains($0) }) || to.contains(where: { markup.contains($0) }) { return nil }
        if isGlued(cf) || isGlued(ct) { return nil }
        if max(cf.count, ct.count) > 4 && Double(max(cf.count, ct.count)) > 2.5 * Double(min(cf.count, ct.count)) { return nil }
        if cf.count >= 3 && ct.count >= 3 { from = cf; to = ct }                         // "Muller." → "Müller"
        guard from.count <= 40, to.count <= 40 else { return nil }
        let digitsOnly: (String) -> Bool = { $0.allSatisfy { !$0.isLetter } }
        if digitsOnly(cf) && digitsOnly(ct) { return nil }                               // times, dates, amounts
        if similarity(cf, ct) < 0.25 && max(cf.count, ct.count) > 4 { return nil }       // rewritten, not misread
        return (from, to)
    }

    /// Two words run together: a lower-case letter or sentence mark followed by a capital later
    /// in the word ("AnanNeuer", "Texts.Neuer"). "iPhone", "McDonald" (capital early) are fine.
    static func isGlued(_ w: String) -> Bool {
        let a = Array(w)
        guard a.count >= 4 else { return false }
        for i in 3..<a.count where a[i].isUppercase {
            let p = a[i - 1]
            if p.isLowercase || ".!?:;,".contains(p) { return true }
        }
        return false
    }

    // MARK: the correction log

    /// The log entries for corrections in a page that was corrected before the log existed:
    /// what the user was shown vs. what they kept, with every filter applied.
    public static func derivedEdits(shown: String, final: String, date: Date?) -> [CorrectionEdit] {
        guard shown != final else { return [] }
        var seen = Set<String>()
        return substitutions(from: shown, to: final).compactMap { s in
            guard seen.insert(LearnedRule.id(s.from, s.to)).inserted else { return nil }
            return CorrectionEdit(from: s.from, to: s.to, before: s.before, after: s.after, line: s.context, date: date)
        }
    }

    /// Log a saved correction: the word changes between the text before and after saving.
    /// An undone automatic fix is returned as rejected (not as a correction), a change back to
    /// what was read removes the earlier entry, and correcting a correction updates it.
    public static func recordEdits(_ log: [CorrectionEdit], before: String, after: String, autoFixes: [AutoFix],
                                   date: Date, occasion: String? = nil) -> (edits: [CorrectionEdit], rejected: [AutoFix]) {
        var edits = log
        var rejected: [AutoFix] = []
        for s in substitutions(from: before, to: after) {
            if let f = autoFixes.first(where: { $0.kind == .word && $0.to == s.from && $0.from == s.to }) {
                if !rejected.contains(f) { rejected.append(f) }
            } else if let i = edits.firstIndex(where: { $0.from == s.to && $0.to == s.from }) {
                edits.remove(at: i)                                   // changed back
            } else if let i = edits.firstIndex(where: { $0.to == s.from }) {
                edits[i].to = s.to                                    // A → B, then B → C: A → C
                edits[i].date = date
            } else if !edits.contains(where: { $0.from == s.from && $0.to == s.to }) {
                edits.append(CorrectionEdit(from: s.from, to: s.to, before: s.before, after: s.after,
                                            line: s.context, date: date, occasion: occasion))
            }
        }
        return (edits, rejected)
    }

    /// Where a word (or phrase) occurs as a whole word, with its neighbours (lower-cased cores).
    static func occurrences(of from: String, in text: String) -> [(word: String, before: String, after: String)] {
        let target = words(from).map(core)
        guard !target.isEmpty else { return [] }
        let variants = Set([target, target.enumerated().map { $0.offset == 0 ? capitalizedFirst($0.element) : $0.element }])
        var out: [(String, String, String)] = []
        for line in lines(text) {
            let ws = words(clean(parse(line).content)).map(core)
            guard ws.count >= target.count else { continue }
            for i in 0...(ws.count - target.count) where variants.contains(Array(ws[i..<(i + target.count)])) {
                out.append((ws[i..<(i + target.count)].joined(separator: " "),
                            i > 0 ? ws[i - 1].lowercased() : "",
                            i + target.count < ws.count ? ws[i + target.count].lowercased() : ""))
            }
        }
        return out
    }

    static func styleID(_ f: AutoFix) -> String {
        f.from == "**" ? "style:dropBold" : "style:\(f.from)>\(f.to)"
    }

    // MARK: apply

    /// Replace `from` as a whole word (not inside another word). Also matches a capitalized
    /// `from` at the start of a sentence ("dei" → "die", "Dei" → "Die").
    public static func replaceWord(in text: String, _ from: String, with to: String) -> (String, Int) {
        guard !from.isEmpty, text.contains(from) || text.contains(capitalizedFirst(from)) else { return (text, 0) }
        var variants = [(from, to)]
        let cf = capitalizedFirst(from)
        if cf != from && cf != capitalizedFirst(to) { variants.append((cf, capitalizedFirst(to))) }
        var result = text
        var total = 0
        for (f, t) in variants {
            var out = ""
            var rest = Substring(result)
            while let r = rest.range(of: f) {
                let before = r.lowerBound > rest.startIndex ? rest[rest.index(before: r.lowerBound)] : nil
                let after = r.upperBound < rest.endIndex ? rest[r.upperBound] : nil
                let boundaryBefore = before.map { !($0.isLetter || $0.isNumber) } ?? (out.last.map { !($0.isLetter || $0.isNumber) } ?? true)
                let boundaryAfter = after.map { !($0.isLetter || $0.isNumber) } ?? true
                let inPlaceholder = f.hasPrefix("Grafik") || f.hasPrefix("[[")
                if boundaryBefore && boundaryAfter && !inPlaceholder {
                    out += rest[..<r.lowerBound] + t
                    total += 1
                } else {
                    out += rest[..<r.upperBound]
                }
                rest = rest[r.upperBound...]
            }
            out += rest
            result = out
        }
        return (result, total)
    }

    static func applyStyle(_ change: StyleRule.Change, to text: String) -> (String, Int) {
        var n = 0
        let out = text.components(separatedBy: "\n").map { line -> String in
            switch change {
            case .dropBold:
                guard line.contains("**") else { return line }
                let t = line.replacingOccurrences(of: #"\*\*(.+?)\*\*"#, with: "$1", options: .regularExpression)
                if t != line { n += 1 }
                return t
            case .line(let from, let to):
                let p = parse(line)
                guard p.kind == from, !p.content.isEmpty else { return line }
                n += 1
                return render(indent: p.indent, kind: to, content: p.content)
            }
        }
        return (out.joined(separator: "\n"), n)
    }

    /// Undo a style fix: lines that still match a raw line apart from that style get the raw line back.
    static func restoreStyle(_ fix: AutoFix, in text: String, raw: String) -> String {
        let rawLines = lines(raw)
        return text.components(separatedBy: "\n").map { line in
            let p = parse(line)
            for r in rawLines {
                let q = parse(r)
                if fix.from == "**" {
                    if r.contains("**") && clean(r) == line.trimmingCharacters(in: .whitespaces) { return p.indent + r }
                } else if q.kind.rawValue == fix.from && p.kind.rawValue == fix.to && q.content == p.content {
                    return render(indent: p.indent, kind: q.kind, content: q.content)
                }
            }
            return line
        }.joined(separator: "\n")
    }

    /// Line-type changes that can be repeated on any page without guessing.
    static func styleChangeIsRepeatable(_ a: LineKind, _ b: LineKind) -> Bool {
        guard a != b, a != .plain, b != .number else { return false }
        if a == .check { return false }   // ticking/unticking or dropping a task is a decision, not a style
        // a list mark stands on the paper: taking it off one line is a decision too, never one for all pages
        if b == .plain && (a == .bullet || a == .number) { return false }
        return true
    }

    // MARK: lines

    struct ParsedLine { var indent: String; var kind: LineKind; var content: String }

    static func parse(_ line: String) -> ParsedLine {
        let indent = String(line.prefix { $0 == " " || $0 == "\t" })
        let t = line.trimmingCharacters(in: .whitespaces)
        if let m = t.firstMatch(of: LinePattern.heading) {
            let kinds: [LineKind] = [.h1, .h2, .h3]
            return ParsedLine(indent: "", kind: kinds[min(2, m.1.count - 1)], content: String(m.2))
        }
        if let m = t.firstMatch(of: LinePattern.check) { return ParsedLine(indent: indent, kind: .check, content: String(m.1)) }
        if let m = t.firstMatch(of: LinePattern.bullet) { return ParsedLine(indent: indent, kind: .bullet, content: String(m.1)) }
        if let m = t.firstMatch(of: LinePattern.number) { return ParsedLine(indent: indent, kind: .number, content: String(m.1)) }
        if let m = t.firstMatch(of: LinePattern.quote) { return ParsedLine(indent: indent, kind: .quote, content: String(m.1)) }
        return ParsedLine(indent: indent, kind: .plain, content: t)
    }

    static func render(indent: String, kind: LineKind, content: String) -> String {
        switch kind {
        case .plain: return indent + content
        case .h1: return "# " + content
        case .h2: return "## " + content
        case .h3: return "### " + content
        case .bullet: return indent + "- " + content
        case .check: return indent + "- [ ] " + content
        case .number: return indent + "1. " + content
        case .quote: return "> " + content
        }
    }

    static func lines(_ s: String) -> [String] {
        s.components(separatedBy: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    }

    /// Without uncertainty marks and sketch placeholders – those are not words the user corrects.
    static func clean(_ s: String) -> String {
        s.replacingOccurrences(of: #"\s?\[(\?|unleserlich)\]"#, with: "", options: .regularExpression)
            .replacingOccurrences(of: #"\[\[Grafik \d+\]\]"#, with: "", options: .regularExpression)
            .replacingOccurrences(of: "**", with: "")
    }

    public static func words(_ s: String) -> [String] { s.split(whereSeparator: \.isWhitespace).map(String.init) }

    public static func wordCount(_ s: String) -> Int {
        lines(s).reduce(0) { $0 + words(clean(parse($1).content)).count }
    }

    /// A word without the punctuation around it.
    static func core(_ w: String) -> String {
        var a = Substring(w)
        while let c = a.first, edgePunctuation.contains(c) { a = a.dropFirst() }
        while let c = a.last, edgePunctuation.contains(c) { a = a.dropLast() }
        return String(a)
    }

    private static func countUnchanged(_ ws: [String], into d: inout [String: Int]) {
        for w in ws {
            let c = core(w)
            guard !c.isEmpty else { continue }
            d[c, default: 0] += 1
            if c != w { d[w, default: 0] += 1 }
        }
    }

    static func shorten(_ s: String) -> String { s.count <= 90 ? s : String(s.prefix(88)) + "…" }

    static func capitalizedFirst(_ s: String) -> String {
        guard let f = s.first, f.isLowercase else { return s }
        return f.uppercased() + s.dropFirst()
    }

    // MARK: similarity

    /// Dice coefficient of character bigrams (case-insensitive), 0…1.
    public static func similarity(_ x: String, _ y: String) -> Double {
        let a = Array(x.lowercased()), b = Array(y.lowercased())
        if a == b { return 1 }
        guard a.count >= 2, b.count >= 2 else { return a.isEmpty || b.isEmpty ? 0 : (Set(a).isDisjoint(with: b) ? 0 : 0.5) }
        var grams: [String: Int] = [:]
        for i in 0..<(a.count - 1) { grams[String(a[i...i + 1]), default: 0] += 1 }
        var hits = 0
        for i in 0..<(b.count - 1) {
            let g = String(b[i...i + 1])
            if let n = grams[g], n > 0 { hits += 1; grams[g] = n - 1 }
        }
        return Double(2 * hits) / Double(a.count + b.count - 2)
    }

    /// Levenshtein distance, giving up (returning limit + 1) once it exceeds `limit`.
    public static func editDistance(_ x: String, _ y: String, limit: Int = .max) -> Int {
        let a = Array(x), b = Array(y)
        if abs(a.count - b.count) > limit { return limit + 1 }
        var prev = Array(0...b.count)
        for i in 1...max(1, a.count) where !a.isEmpty {
            var cur = [i] + Array(repeating: 0, count: b.count)
            var rowMin = cur[0]
            for j in stride(from: 1, through: b.count, by: 1) {
                cur[j] = min(prev[j] + 1, cur[j - 1] + 1, prev[j - 1] + (a[i - 1] == b[j - 1] ? 0 : 1))
                rowMin = min(rowMin, cur[j])
            }
            if rowMin > limit { return limit + 1 }
            prev = cur
        }
        return a.isEmpty ? b.count : prev[b.count]
    }

    /// Letter groups the model reads wrongly, from the word corrections.
    static func confusions(in rules: [LearnedRule]) -> [Confusion] {
        var acc: [String: Confusion] = [:]
        for r in rules where !r.from.contains(" ") && !r.to.contains(" ")
            && editDistance(r.from.lowercased(), r.to.lowercased(), limit: 2) <= 2 {
            let a = Array(r.from.lowercased()).map(String.init), b = Array(r.to.lowercased()).map(String.init)
            guard a != b else { continue }   // only upper/lower case
            for h in Merge.hunks(from: a, to: b) {
                let read = a[h.lo..<h.hi].joined(), meant = h.replacement.joined()
                guard !read.isEmpty, !meant.isEmpty, read.count <= 2, meant.count <= 2,
                      read.allSatisfy(\.isLetter), meant.allSatisfy(\.isLetter) else { continue }
                var c = acc[read + ">" + meant] ?? Confusion(read: read, meant: meant, count: 0, examples: [])
                c.count += r.count
                if c.examples.count < 3 { c.examples.append("\(r.from) → \(r.to)") }
                acc[c.id] = c
            }
        }
        return acc.values.sorted { ($0.count, $0.id) > ($1.count, $1.id) }
    }

    /// Frequent short words – never personal vocabulary.
    static let stopwords: Set<String> = [
        "die", "das", "ein", "ist", "war", "hat", "man", "wie", "aus", "bei", "mir", "dir", "ihr", "ihm", "ich",
        "the", "and", "for", "you", "are", "was", "not", "but", "all", "can", "has", "had", "her", "his", "our",
        "out", "who", "why", "how", "now", "new", "one", "two",
        "aber", "alle", "allem", "allen", "aller", "alles", "also", "andere", "anderen", "auch", "auf", "bald", "beim",
        "bevor", "bitte", "bis", "dann", "darf", "dass", "dein", "deine", "dem", "den", "denn", "der", "des", "dich",
        "dies", "diese", "diesem", "diesen", "dieser", "dieses", "doch", "dort", "durch", "eine", "einem", "einen",
        "einer", "eines", "etwas", "euch", "euer", "für", "gegen", "gibt", "habe", "haben", "hast", "hatte", "hier",
        "ihnen", "ihre", "ihrem", "ihren", "ihrer", "immer", "jede", "jedem", "jeden", "jeder", "jetzt", "kann",
        "kein", "keine", "können", "machen", "mehr", "mein", "meine", "meinem", "meinen", "meiner", "mich", "mit",
        "muss", "müssen", "nach", "nein", "nicht", "noch", "nur", "oder", "ohne", "schon", "sehr", "sein", "seine",
        "sich", "sie", "sind", "soll", "sollte", "über", "und", "uns", "unser", "unter", "viel", "vielleicht", "vom",
        "von", "vor", "wann", "warum", "was", "weil", "welche", "wenn", "werden", "wieder", "wird", "wir", "wird",
        "wo", "woche", "wurde", "zum", "zur", "zwischen", "heute", "morgen", "gestern",
        "about", "after", "again", "also", "because", "been", "before", "being", "could", "does", "done", "down",
        "each", "from", "have", "here", "into", "just", "like", "make", "more", "most", "must", "need", "only",
        "other", "over", "same", "should", "some", "such", "than", "that", "their", "them", "then", "there",
        "these", "they", "this", "those", "very", "want", "were", "what", "when", "where", "which", "while",
        "will", "with", "would", "your", "today", "tomorrow",
    ]
}

// MARK: - samples from the library

extension Learning {
    /// Every read page of the library as a learning sample.
    public static func samples(from notebooks: [NotebookRecord]) -> [LearningSample] {
        notebooks.flatMap { nb in
            nb.pages.compactMap { p -> LearningSample? in
                guard p.status == .recognized, let ocr = p.ocrText else { return nil }
                return LearningSample(raw: p.rawText ?? ocr, shown: ocr, final: p.text, edited: p.userText != nil,
                                      date: p.recognizedAt, correctedAt: p.correctedAt, autoFixes: p.autoFixes ?? [],
                                      edits: p.edits, rejected: p.rejectedFixes ?? [],
                                      source: nb.pages.count > 1 ? "\(nb.title) · \(p.index + 1)" : nb.title,
                                      key: "\(nb.id)#\(p.index)")
            }
        }
    }
}

/// The user's learning settings (`learning.json` next to the library) and the profile built from them.
public final class LearningStore: @unchecked Sendable {
    public let url: URL
    /// Whether a dictionary knows a word in the language of a context (macOS spell checker in the app).
    public let knownWord: (@Sendable (String, String) -> Bool)?
    private let lock = NSLock()

    public init(root: URL, knownWord: (@Sendable (String, String) -> Bool)? = nil) {
        url = root.appendingPathComponent("learning.json")
        self.knownWord = knownWord
    }

    public func load() -> LearningOverrides {
        lock.lock(); defer { lock.unlock() }
        guard let data = try? Data(contentsOf: url) else { return LearningOverrides() }
        return (try? JSONDecoder().decode(LearningOverrides.self, from: data)) ?? LearningOverrides()
    }

    public func save(_ o: LearningOverrides) throws {
        lock.lock(); defer { lock.unlock() }
        let e = JSONEncoder()
        e.outputFormatting = [.prettyPrinted, .sortedKeys]
        try e.encode(o).write(to: url, options: .atomic)
    }

    public func update(_ change: (inout LearningOverrides) -> Void) throws {
        var o = load()
        change(&o)
        try save(o)
    }

    public func profile(library: LibraryStore, now: Date = Date()) -> LearningProfile {
        LearningProfile.build(samples: Learning.samples(from: library.all(includeDeleted: true)), overrides: load(), now: now,
                              knownWord: knownWord)
    }
}

/// Compiled once (a regex literal inside a loop is compiled for every line).
private enum LinePattern {
    nonisolated(unsafe) static let heading = /^(#{1,6})\s+(.*)$/
    nonisolated(unsafe) static let check = /^[-*•]\s+\[[ xX]\]\s*(.*)$/
    nonisolated(unsafe) static let bullet = /^[-*•]\s+(.*)$/
    nonisolated(unsafe) static let number = /^\d+[.)]\s+(.*)$/
    nonisolated(unsafe) static let quote = /^>\s?(.*)$/
}
