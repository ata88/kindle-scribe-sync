import AppKit
import Foundation

/// AppleScript away from the main thread. Notes and Mail answer when they are ready – that takes
/// seconds with many notes, and on the main thread the whole app stood still meanwhile (the
/// beachball). One thread of its own, because a compiled script belongs to the thread that made it,
/// and one script at a time, because AppleScript runs no two at once.
final class ScriptThread: @unchecked Sendable {
    static let shared = ScriptThread()
    private let condition = NSCondition()
    private var jobs: [() -> Void] = []

    private init() {
        let t = Thread { [self] in
            while true {
                condition.lock()
                while jobs.isEmpty { condition.wait() }
                let job = jobs.removeFirst()
                condition.unlock()
                autoreleasepool { job() }
            }
        }
        t.name = "Scribe Sync AppleScript"
        t.stackSize = 8 << 20
        t.qualityOfService = .userInitiated
        t.start()
    }

    func run<T: Sendable>(_ work: @escaping @Sendable () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { cont in
            condition.lock()
            jobs.append { cont.resume(with: Result(catching: work)) }
            condition.signal()
            condition.unlock()
        }
    }
}
