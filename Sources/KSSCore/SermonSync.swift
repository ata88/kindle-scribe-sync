import Foundation

// Keeping sermons from Logos on the Kindle Scribe.
//
// Safety rules (the user's handwriting must never be lost):
//   * Logos' database is only read.
//   * A new version is only sent after the sermon was left alone for a while (Logos saves while
//     typing) and its content looked the same on two reads (not half-saved).
//   * Only the content counts: a new date alone sends nothing.
//   * Old versions on the Kindle are only removed in the "notes in a notebook" workflow, only
//     versions this app sent, and only once the newer one is confirmed in the Kindle library.
//     With "notes on the PDF", every version stays – the handwriting belongs to it.
//   * A sermon that leaves the selection or is deleted in Logos stays on the Kindle.

// MARK: - settings and state

public struct SermonLayout: Codable, Hashable, Sendable {
    public enum Margin: String, Codable, CaseIterable, Sendable { case none, narrow, wide }
    public var margin: Margin = .wide
    /// Ruled space for notes after every main section.
    public var noteSpace = true
    public var numberSections = true
    public var fontSize: Double = 11

    public init() {}

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        margin = try c.decodeIfPresent(Margin.self, forKey: .margin) ?? .wide
        noteSpace = try c.decodeIfPresent(Bool.self, forKey: .noteSpace) ?? true
        numberSections = try c.decodeIfPresent(Bool.self, forKey: .numberSections) ?? true
        fontSize = try c.decodeIfPresent(Double.self, forKey: .fontSize) ?? 11
    }
}

/// The Kindle Scribe's screen as a PDF page (6.2 × 8.27 in, 3:4) and its margins, in points.
public enum ScribePage {
    public static let width: Double = 446.4
    public static let height: Double = 595.2
    public static let top: Double = 34
    public static let bottom: Double = 42
    public static let left: Double = 32

    public static func right(_ m: SermonLayout.Margin) -> Double {
        switch m {
        case .none: return 32
        case .narrow: return 84
        case .wide: return 150
        }
    }

    public static func contentWidth(_ m: SermonLayout.Margin) -> Double { width - left - right(m) }
    public static var contentHeight: Double { height - top - bottom }
}

public struct SermonSyncSettings: Codable, Equatable, Sendable {
    public enum Workflow: String, Codable, CaseIterable, Sendable {
        /// Notes are written on the draft; shared back from the Scribe (Google Drive), the app reads
        /// them. Every version stays on the Kindle – the handwriting belongs to it.
        case onPDF
        /// Notes go into a Scribe notebook; the PDF is a reading copy, replaced on changes.
        case notebook
    }
    public var enabled = true
    /// The most recently edited sermons that are kept on the Scribe automatically.
    public var recentCount = 3
    public var workflow: Workflow = .onPDF
    /// Wait this long after the last change in Logos before sending.
    public var quietMinutes = 10
    public var layout = SermonLayout()
    /// The first send needs one confirmation – no surprise uploads.
    public var confirmed = false
    /// A Logos data folder chosen by hand (default: found automatically).
    public var logosFolder: String?
    /// Where drafts shared back from the Scribe arrive (default: Google Drive / OneDrive found automatically).
    public var importFolder: String?
    /// Remove a shared draft from the cloud folder once it is safely in the app (to the Mac's trash).
    public var deleteAfterImport = true

    public init() {}

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? true
        recentCount = try c.decodeIfPresent(Int.self, forKey: .recentCount) ?? 3
        workflow = try c.decodeIfPresent(Workflow.self, forKey: .workflow) ?? .onPDF
        quietMinutes = try c.decodeIfPresent(Int.self, forKey: .quietMinutes) ?? 10
        layout = try c.decodeIfPresent(SermonLayout.self, forKey: .layout) ?? SermonLayout()
        confirmed = try c.decodeIfPresent(Bool.self, forKey: .confirmed) ?? false
        logosFolder = try c.decodeIfPresent(String.self, forKey: .logosFolder)
        importFolder = try c.decodeIfPresent(String.self, forKey: .importFolder)
        deleteAfterImport = try c.decodeIfPresent(Bool.self, forKey: .deleteAfterImport) ?? true
    }
}

public struct SentVersion: Codable, Hashable, Sendable, Identifiable {
    public enum State: String, Codable, Sendable {
        case sending, sent, failed
        /// Taken off the Kindle (replaced by a newer version).
        case removed
    }
    public var hash: String
    /// The document's title on the Kindle (unique: contains the time of the Logos change).
    public var kindleTitle: String
    /// When the sermon was last changed in Logos for this version.
    public var stamp: Date?
    public var sentAt: Date
    public var state: State
    public var error: String?
    /// The handwriting on this version came back to the Mac (shared from the Scribe) at this time.
    public var notesImportedAt: Date?

    public var id: String { kindleTitle + "|" + hash }

    public init(hash: String, kindleTitle: String, stamp: Date?, sentAt: Date, state: State, error: String? = nil) {
        self.hash = hash; self.kindleTitle = kindleTitle; self.stamp = stamp; self.sentAt = sentAt; self.state = state; self.error = error
    }
}

public struct SermonRecord: Codable, Sendable, Equatable {
    public enum Mode: String, Codable, CaseIterable, Sendable {
        /// On the Scribe while among the most recently edited.
        case auto
        case always
        case never
    }
    public var mode: Mode = .auto
    public var versions: [SentVersion] = []
    /// The content as last read, and since when it looks like that.
    public var seenHash: String?
    public var seenAt: Date?
    /// A notebook linked by hand / "no notebook" chosen by hand.
    public var notebookID: String?
    public var noNotebook = false
    /// Notebook pages whose notes the user took over into the sermon: "<notebook>#<page>" → text hash.
    public var integrated: [String: String] = [:]
    /// Last known title (also for sermons no longer in Logos).
    public var title = ""
    /// The sermon is no longer in Logos (deleted or moved) since then.
    public var goneSince: Date?
    /// Handwritten notes from drafts shared back from the Scribe.
    public var draftNotes: [DraftNote] = []
    /// Shared files already taken in (name|size|date) – never read twice.
    public var importedFiles: [String] = []

    public init() {}

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        mode = try c.decodeIfPresent(Mode.self, forKey: .mode) ?? .auto
        versions = try c.decodeIfPresent([SentVersion].self, forKey: .versions) ?? []
        seenHash = try c.decodeIfPresent(String.self, forKey: .seenHash)
        seenAt = try c.decodeIfPresent(Date.self, forKey: .seenAt)
        notebookID = try c.decodeIfPresent(String.self, forKey: .notebookID)
        noNotebook = try c.decodeIfPresent(Bool.self, forKey: .noNotebook) ?? false
        integrated = try c.decodeIfPresent([String: String].self, forKey: .integrated) ?? [:]
        title = try c.decodeIfPresent(String.self, forKey: .title) ?? ""
        goneSince = try c.decodeIfPresent(Date.self, forKey: .goneSince)
        draftNotes = try c.decodeIfPresent([DraftNote].self, forKey: .draftNotes) ?? []
        importedFiles = try c.decodeIfPresent([String].self, forKey: .importedFiles) ?? []
    }

    /// The version on the Kindle that is current (sent or on its way).
    public var latest: SentVersion? { versions.last { $0.state == .sent || $0.state == .sending } }
}

public struct SermonSyncState: Codable, Sendable, Equatable {
    public var settings = SermonSyncSettings()
    public var records: [String: SermonRecord] = [:]
    public init() {}

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        settings = try c.decodeIfPresent(SermonSyncSettings.self, forKey: .settings) ?? SermonSyncSettings()
        records = try c.decodeIfPresent([String: SermonRecord].self, forKey: .records) ?? [:]
    }
}

/// `sermons.json` next to the library.
public final class SermonStore: @unchecked Sendable {
    public let url: URL
    private let lock = NSLock()

    public init(root: URL) { url = root.appendingPathComponent("sermons.json") }

    public func load() -> SermonSyncState {
        lock.lock(); defer { lock.unlock() }
        guard let data = try? Data(contentsOf: url) else { return SermonSyncState() }
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return (try? d.decode(SermonSyncState.self, from: data)) ?? SermonSyncState()
    }

    public func update(_ change: (inout SermonSyncState) -> Void) throws {
        lock.lock(); defer { lock.unlock() }
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        var s = (try? Data(contentsOf: url)).flatMap { try? d.decode(SermonSyncState.self, from: $0) } ?? SermonSyncState()
        change(&s)
        let e = JSONEncoder()
        e.outputFormatting = [.prettyPrinted, .sortedKeys]
        e.dateEncodingStrategy = .iso8601
        try e.encode(s).write(to: url, options: .atomic)
    }
}

// MARK: - what to do

public enum SermonPlan {
    public enum Action: Equatable, Sendable {
        case send
        /// Still being edited (or just read once) – send after this time.
        case wait(until: Date)
        case upToDate
        /// Sending failed a moment ago – try again later.
        case retryLater(until: Date)
        /// Not among the sermons kept on the Scribe.
        case notSelected
        /// Ready, but the very first send needs the user's go.
        case needsConfirmation
        case empty
    }

    /// The sermons kept on the Scribe: those set to "always", plus the most recently edited
    /// ones (not "never", not empty) up to the configured number.
    public static func selection(_ sermons: [Sermon], records: [String: SermonRecord], settings: SermonSyncSettings) -> [Sermon] {
        guard settings.enabled else { return [] }
        let usable = sermons.filter { !$0.isEmpty }
        let always = usable.filter { records[$0.id]?.mode == .always }
        let recent = usable.filter { (records[$0.id]?.mode ?? .auto) == .auto }
            .sorted { ($0.modified ?? .distantPast) > ($1.modified ?? .distantPast) }
            .prefix(max(0, settings.recentCount))
        var seen = Set<String>()
        return (always + recent).filter { seen.insert($0.id).inserted }
    }

    /// Note what was read now; the content counts as settled once it looked the same twice.
    public static func observe(_ hash: String, record: inout SermonRecord, now: Date) {
        if record.seenHash != hash {
            record.seenHash = hash
            record.seenAt = now
        }
    }

    public static func decide(_ sermon: Sermon, hash: String, record: SermonRecord, selected: Bool,
                              settings: SermonSyncSettings, now: Date) -> Action {
        guard selected else { return .notSelected }
        guard !sermon.isEmpty else { return .empty }
        if let latest = record.latest, latest.hash == hash { return .upToDate }
        if let last = record.versions.last, last.state == .failed, last.hash == hash {
            let until = last.sentAt.addingTimeInterval(15 * 60)
            if until > now { return .retryLater(until: until) }
        }
        // still being written: wait for a quiet period after the last change in Logos …
        let quiet = TimeInterval(max(0, settings.quietMinutes) * 60)
        var until = (sermon.modified ?? record.seenAt ?? now).addingTimeInterval(quiet)
        // … and for the same content on a second read (not half-saved)
        if record.seenHash != hash {
            until = max(until, now.addingTimeInterval(60))
        } else if let seen = record.seenAt {
            until = max(until, seen.addingTimeInterval(60))
        }
        if until > now { return .wait(until: until) }
        return settings.confirmed ? .send : .needsConfirmation
    }

    /// Versions that may be taken off the Kindle now: only with notes in a notebook, only
    /// versions this app sent, never the newest one that arrived.
    public static func removable(_ record: SermonRecord, settings: SermonSyncSettings) -> [SentVersion] {
        guard settings.workflow == .notebook,
              let newest = record.versions.lastIndex(where: { $0.state == .sent }) else { return [] }
        return record.versions[..<newest].filter { $0.state == .sent }
    }

    /// Notes from a new import of a version replace the earlier import of the same version (the
    /// user wrote more and shared again); a note that was already taken over stays taken over.
    public static func mergeDraftNotes(_ old: [DraftNote], new: [DraftNote], version: String) -> [DraftNote] {
        let kept = old.filter { $0.versionTitle != version }
        let before = old.filter { $0.versionTitle == version }
        let merged = new.map { n -> DraftNote in
            var n = n
            if let o = before.first(where: { $0.page == n.page && overlap($0.box, n.box) > 0.6 }) {
                n.integrated = o.integrated
                if n.text == nil { n.text = o.text }
            }
            return n
        }
        return kept + merged
    }

    static func overlap(_ a: NormRect, _ b: NormRect) -> Double {
        let w = max(0, min(a.x1, b.x1) - max(a.x0, b.x0)), h = max(0, min(a.y1, b.y1) - max(a.y0, b.y0))
        let inter = w * h
        let small = min(a.width * a.height, b.width * b.height)
        return small > 0 ? inter / small : 0
    }

    /// The document title on the Kindle: the sermon's title and when it was last changed in Logos.
    /// The same Logos change gives the same title on every Mac – so a version is never sent twice.
    public static func kindleTitle(_ sermon: Sermon, stamp: Date?, english: Bool, timeZone: TimeZone = .current) -> String {
        guard let stamp else { return sermon.title }
        let f = DateFormatter()
        f.locale = Locale(identifier: english ? "en_US" : "de_DE")
        f.timeZone = timeZone
        f.dateFormat = english ? "MMM d, h:mm a" : "d.M., HH:mm"
        return english ? "\(sermon.title) – as of \(f.string(from: stamp))" : "\(sermon.title) – Stand \(f.string(from: stamp))"
    }

    /// The content that matters for a new version (not dates or the order of tags).
    public static func contentHash(_ s: Sermon) -> String {
        var parts = [s.title, s.series ?? "", s.seriesNumber.map(String.init) ?? "", s.description ?? ""]
        parts += s.occasions.map { [$0.dateText ?? "", $0.venue ?? "", $0.service ?? ""].joined(separator: "|") }
        for b in s.blocks {
            parts.append("\(b.kind)|\(b.indent)|\(b.reference ?? "")|\(b.source ?? "")")
            parts += b.paragraphs.map { $0.map { "\($0.bold ? "b" : "")\($0.italic ? "i" : "")\($0.underline ? "u" : ""):\($0.text)" }.joined() }
        }
        return fnv1a(parts.joined(separator: "\u{1F}"))
    }

    /// Stable across launches and machines (Swift's Hasher is not).
    public static func fnv1a(_ s: String) -> String {
        var h: UInt64 = 0xcbf2_9ce4_8422_2325
        for b in s.utf8 { h ^= UInt64(b); h = h &* 0x100_0000_01b3 }
        return String(h, radix: 16)
    }
}

// MARK: - notebooks with the notes

public enum SermonNotebooks {
    public struct Candidate: Sendable {
        public var id: String
        public var title: String
        public var folder: [String]
        public init(id: String, title: String, folder: [String]) { self.id = id; self.title = title; self.folder = folder }
    }

    static let filler: Set<String> = ["predigt", "predigten", "notizen", "notiz", "zu", "zur", "zum", "fur", "für",
                                      "sermon", "sermons", "notes", "note", "on", "for", "the", "die", "der", "das"]

    static func normalized(_ s: String) -> String {
        let folded = s.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: Locale(identifier: "de_DE"))
        let words = folded.components(separatedBy: CharacterSet.alphanumerics.inverted).filter { !$0.isEmpty }
        let kept = words.filter { !filler.contains($0) }
        return (kept.isEmpty ? words : kept).joined(separator: " ")
    }

    /// How well a notebook title fits a sermon title (0 = not at all).
    static func score(sermon: String, notebook: String) -> Double {
        let a = normalized(sermon), b = normalized(notebook)
        guard !a.isEmpty, !b.isEmpty else { return 0 }
        if a == b { return 1 }
        if a.count >= 6 && b.contains(a) { return 0.9 }
        let s = Learning.similarity(a, b)
        return s >= 0.85 ? s * 0.9 : 0
    }

    /// The notebook with the notes for each sermon – only where it is clear: the best match for the
    /// sermon must not fit another sermon better, and two notebooks must not fit equally well.
    /// A notebook in a folder called "Predigten" wins a tie.
    public static func match(sermons: [(id: String, title: String)], notebooks: [Candidate]) -> [String: String] {
        var best: [String: (nb: String, score: Double)] = [:]
        var bestForNotebook: [String: (sermon: String, score: Double)] = [:]
        for s in sermons {
            var top: (String, Double)? = nil
            var tie = false
            for n in notebooks {
                var sc = score(sermon: s.title, notebook: n.title)
                guard sc > 0 else { continue }
                if n.folder.contains(where: { ["predigt", "predigten", "sermon", "sermons"].contains($0.lowercased()) }) {
                    sc += 0.05
                }
                if let t = top {
                    if sc > t.1 { top = (n.id, sc); tie = false } else if sc == t.1 { tie = true }
                } else {
                    top = (n.id, sc)
                }
                if sc > (bestForNotebook[n.id]?.score ?? 0) { bestForNotebook[n.id] = (s.id, sc) }
            }
            if let t = top, !tie { best[s.id] = (t.0, t.1) }
        }
        return best.filter { bestForNotebook[$0.value.nb]?.sermon == $0.key }.mapValues(\.nb)
    }
}
