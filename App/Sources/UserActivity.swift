import AppKit
import os

/// Notices when someone is scrolling, clicking or typing in the app – and lets the recognition wait
/// for that long.
///
/// The model keeps the graphics chip busy without a gap; everything drawn on the screen has to queue
/// behind it, and scrolling stutters. Reading a page takes a while anyway: it pauses while the app is
/// being used and goes on as soon as the hands are still.
final class UserActivity: Sendable {
    static let shared = UserActivity()

    /// How long after the last movement the app still counts as being used.
    static let calm = 0.4

    private let last = OSAllocatedUnfairLock(initialState: -1000.0)

    func note() {
        let now = ProcessInfo.processInfo.systemUptime
        last.withLock { $0 = now }
    }

    var isActive: Bool { ProcessInfo.processInfo.systemUptime - last.withLock { $0 } < Self.calm }

    @MainActor private static var monitor: Any?

    @MainActor func start() {
        guard Self.monitor == nil else { return }
        Self.monitor = NSEvent.addLocalMonitorForEvents(matching: [.scrollWheel, .magnify, .leftMouseDown, .leftMouseDragged, .leftMouseUp, .keyDown]) { event in
            UserActivity.shared.note()
            return event
        }
        // once a scroll gesture runs, AppKit follows it on its own and the monitor sees nothing of it
        for name in [NSScrollView.willStartLiveScrollNotification, NSScrollView.didLiveScrollNotification] {
            NotificationCenter.default.addObserver(forName: name, object: nil, queue: nil) { _ in UserActivity.shared.note() }
        }
    }

    /// For the thread the model runs on: returns when the app is not being used any more. Never waits
    /// longer than `seconds`, so the recognition always gets on.
    func giveWay(atMost seconds: Double = 10) {
        let end = ProcessInfo.processInfo.systemUptime + seconds
        while isActive, !Task.isCancelled, ProcessInfo.processInfo.systemUptime < end { Thread.sleep(forTimeInterval: 0.03) }
    }
}
