import Foundation
import Testing
@testable import KSSCore

/// The library answers from memory after the first read – and what is in memory is what is on disk.
@Suite struct LibraryStoreMemoryTests {
    private func folder() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("kss-store-\(UUID().uuidString)", isDirectory: true)
    }
    private func notebook(_ id: String, _ title: String, text: String = "Text") -> NotebookRecord {
        NotebookRecord(id: id, title: title, pages: [PageRecord(index: 0, imageHash: "h", imageFile: "f", ocrText: text, status: .recognized)])
    }

    @Test func savedNotebooksAreInMemoryAndOnDisk() throws {
        let root = folder()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try LibraryStore(root: root)
        #expect(store.all().isEmpty)
        try store.save(notebook("b", "Beta"))
        try store.save(notebook("a", "alpha"))
        try store.save(notebook("b", "Beta", text: "neu"))
        #expect(store.all().map(\.id) == ["a", "b"])
        #expect(store.notebook("b")?.pages[0].text == "neu")
        // another start of the app reads the same
        let again = try LibraryStore(root: root)
        #expect(again.all().map(\.id) == ["a", "b"])
        #expect(again.notebook("b") == store.notebook("b"))
    }

    @Test func deletedNotebooksStayOutOfTheList() throws {
        let root = folder()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try LibraryStore(root: root)
        var nb = notebook("a", "A")
        try store.save(nb)
        nb.status = .deleted
        try store.save(nb)
        #expect(store.all().isEmpty)
        #expect(store.all(includeDeleted: true).count == 1)
    }

    @Test func manyThreadsAtOnce() throws {
        let root = folder()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try LibraryStore(root: root)
        DispatchQueue.concurrentPerform(iterations: 60) { i in
            try? store.save(notebook("nb\(i % 20)", "N \(i)"))
            _ = store.all()
        }
        #expect(store.all().count == 20)
        let again = try LibraryStore(root: root)
        #expect(Set(again.all()) == Set(store.all()))
    }
}
