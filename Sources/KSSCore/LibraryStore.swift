import Foundation

/// File-based library: one JSON file per notebook plus page and figure PNGs.
///
///     <root>/notebooks/<safe-id>.json
///     <root>/pages/<safe-id>/page-0001.png
///     <root>/pages/<safe-id>/fig-0001-1.png
public final class LibraryStore: @unchecked Sendable {
    public let root: URL
    /// Guards `records`; held for a moment only, so the main thread never waits for a file.
    private let lock = NSLock()
    /// One writer at a time: encoding and writing happen under this lock, not under `lock`.
    private let writing = NSLock()
    /// Every notebook, once read. This store is the only writer of its folder.
    private var records: [String: NotebookRecord]?
    private let encoder: JSONEncoder = {
        let e = JSONEncoder()
        e.outputFormatting = [.prettyPrinted, .sortedKeys]
        e.dateEncodingStrategy = .iso8601
        return e
    }()

    public init(root: URL) throws {
        self.root = root
        try FileManager.default.createDirectory(at: root.appendingPathComponent("notebooks"),
                                                withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: root.appendingPathComponent("pages"),
                                                withIntermediateDirectories: true)
    }

    public static func safeID(_ id: String) -> String {
        String(id.map { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" ? $0 : "_" })
    }

    private func notebookURL(_ id: String) -> URL {
        root.appendingPathComponent("notebooks").appendingPathComponent(Self.safeID(id) + ".json")
    }

    public func url(for relativeFile: String) -> URL {
        root.appendingPathComponent("pages").appendingPathComponent(relativeFile)
    }

    /// All notebooks. The first call reads the files (call it away from the main thread), later ones
    /// answer from memory.
    public func all(includeDeleted: Bool = false) -> [NotebookRecord] {
        loaded().values
            .filter { includeDeleted || $0.status != .deleted }
            .map { (key: ($0.folderPath.joined(separator: "/"), $0.title.lowercased(), $0.id), record: $0) }
            .sorted { $0.key < $1.key }
            .map(\.record)
    }

    public func notebook(_ id: String) -> NotebookRecord? {
        loaded()[id]
    }

    public func save(_ nb: NotebookRecord) throws {
        _ = loaded()
        writing.lock(); defer { writing.unlock() }
        try encoder.encode(nb).write(to: notebookURL(nb.id), options: .atomic)
        lock.withLock { records?[nb.id] = nb }
    }

    private func loaded() -> [String: NotebookRecord] {
        if let r = lock.withLock({ records }) { return r }
        writing.lock(); defer { writing.unlock() }
        if let r = lock.withLock({ records }) { return r }   // read by another thread meanwhile
        let dir = root.appendingPathComponent("notebooks")
        let files = ((try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? [])
            .filter { $0.pathExtension == "json" }
        let found = Found()
        DispatchQueue.concurrentPerform(iterations: files.count) { i in
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            guard let data = try? Data(contentsOf: files[i]), let nb = try? decoder.decode(NotebookRecord.self, from: data) else { return }
            found.add(nb)
        }
        lock.withLock { records = found.all }
        return found.all
    }

    private final class Found: @unchecked Sendable {
        private let lock = NSLock()
        private(set) var all: [String: NotebookRecord] = [:]
        func add(_ nb: NotebookRecord) { lock.withLock { all[nb.id] = nb } }
    }

    /// Write a page/figure image; returns the relative file name.
    @discardableResult
    public func writeImage(_ data: Data, notebookID: String, name: String) throws -> String {
        let rel = Self.safeID(notebookID) + "/" + name
        let url = url(for: rel)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url, options: .atomic)
        return rel
    }

    public func readImage(_ relativeFile: String) -> Data? {
        try? Data(contentsOf: url(for: relativeFile))
    }

    public func removeImage(_ relativeFile: String) {
        try? FileManager.default.removeItem(at: url(for: relativeFile))
    }
}
