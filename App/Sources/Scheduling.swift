import Observation
import AppKit
import CoreSpotlight
import Foundation
import IOKit.ps
import IOKit.pwr_mgt
import KSSCore
import UniformTypeIdentifiers
import UserNotifications

/// Watches the power source and keeps background syncing reliable:
///
/// * On AC power the app opts out of App Nap (so timers fire on time while the
///   window is closed) and – if enabled – keeps the Mac from idle-sleeping, so
///   new notes reach Apple Notes/iCloud (and the iPhone) while you are away.
///   A closed lid still sends a MacBook to sleep; macOS does not let apps change that.
/// * On battery nothing is held: macOS naps the app and timers are coalesced.
@MainActor
@Observable
final class PowerManager {
    private(set) var state = PowerState.current()
    private(set) var holdingAwake = false
    @ObservationIgnored var onChange: ((PowerState) -> Void)?
    @ObservationIgnored var keepAwakeOnAC = true { didSet { apply() } }

    @ObservationIgnored private var activity: NSObjectProtocol?
    @ObservationIgnored private var assertion: IOPMAssertionID = 0
    @ObservationIgnored private var runLoopSource: CFRunLoopSource?

    func start() {
        let ctx = Unmanaged.passUnretained(self).toOpaque()
        if let src = IOPSNotificationCreateRunLoopSource({ ctx in
            guard let ctx else { return }
            let me = Unmanaged<PowerManager>.fromOpaque(ctx).takeUnretainedValue()
            MainActor.assumeIsolated { me.refresh() }
        }, ctx)?.takeRetainedValue() {
            CFRunLoopAddSource(CFRunLoopGetMain(), src, .defaultMode)
            runLoopSource = src
        }
        refresh()
    }

    func stop() {
        if let src = runLoopSource { CFRunLoopRemoveSource(CFRunLoopGetMain(), src, .defaultMode) }
        runLoopSource = nil
        releaseAll()
    }

    func refresh() {
        let new = PowerState.current()
        let changed = new != state
        if changed { state = new }
        apply()
        if changed { onChange?(new) }
    }

    private func apply() {
        if !state.onBattery {
            if activity == nil {
                activity = ProcessInfo.processInfo.beginActivity(
                    options: [.userInitiatedAllowingIdleSystemSleep],
                    reason: L("Regelmäßige Synchronisierung am Netzteil"))
            }
            if keepAwakeOnAC && assertion == 0 {
                var id: IOPMAssertionID = 0
                let ok = IOPMAssertionCreateWithName(kIOPMAssertionTypePreventUserIdleSystemSleep as CFString,
                                                     IOPMAssertionLevel(kIOPMAssertionLevelOn),
                                                     L("Scribe Sync synchronisiert am Netzteil im Hintergrund") as CFString,
                                                     &id)
                if ok == kIOReturnSuccess { assertion = id }
            } else if !keepAwakeOnAC && assertion != 0 {
                IOPMAssertionRelease(assertion); assertion = 0
            }
        } else {
            releaseAll()
        }
        if holdingAwake != (assertion != 0) { holdingAwake = assertion != 0 }
    }

    private func releaseAll() {
        if let a = activity { ProcessInfo.processInfo.endActivity(a); activity = nil }
        if assertion != 0 { IOPMAssertionRelease(assertion); assertion = 0 }
        holdingAwake = false
    }
}

/// A simple, cancellable sync loop. Interval comes from the settings; on battery
/// the system may stretch it (App Nap), on AC it fires on time.
@MainActor
@Observable
final class SyncScheduler {
    @ObservationIgnored private var task: Task<Void, Never>?
    private(set) var nextRun: Date?

    func start(interval: @escaping @MainActor () -> TimeInterval, tick: @escaping @MainActor () async -> Void) {
        task?.cancel()
        task = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                let seconds = interval()
                self?.nextRun = Date().addingTimeInterval(seconds)
                try? await Task.sleep(for: .seconds(seconds), tolerance: .seconds(min(60, seconds / 5)))
                if Task.isCancelled { break }
                await tick()
            }
        }
    }

    func stop() { task?.cancel(); task = nil; nextRun = nil }
}

// MARK: - Notifications

@MainActor
final class Notifier: NSObject, UNUserNotificationCenterDelegate {
    var onOpenNotebook: ((String) -> Void)?

    func setUp() { UNUserNotificationCenter.current().delegate = self }

    func requestAuthorization() async -> Bool {
        (try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound])) ?? false
    }

    func notifyRecognized(_ notebooks: [(id: String, title: String, pages: Int)]) {
        guard !notebooks.isEmpty else { return }
        let content = UNMutableNotificationContent()
        if notebooks.count == 1, let nb = notebooks.first {
            content.title = nb.title
            content.body = nb.pages == 1 ? L("1 Seite neu erkannt") : L("%ld Seiten neu erkannt", nb.pages)
            content.userInfo = ["notebook": nb.id]
        } else {
            content.title = L("Neue Notizen erkannt")
            content.body = notebooks.prefix(3).map(\.title).joined(separator: ", ")
                + (notebooks.count > 3 ? " …" : "")
            content.userInfo = ["notebook": notebooks[0].id]
        }
        content.threadIdentifier = "recognized"
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil))
    }

    func notifyAttention(_ title: String, _ body: String) {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: "attention", content: content, trigger: nil))
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                                            withCompletionHandler completionHandler: @escaping () -> Void) {
        let id = response.notification.request.content.userInfo["notebook"] as? String
        Task { @MainActor in
            if let id { self.onOpenNotebook?(id) }
            completionHandler()
        }
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                            withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler([.banner])
    }
}

// MARK: - Spotlight

enum SpotlightIndex {
    static let domain = "io.github.ata88.scribesync.notebooks"

    /// In the background: all text of the library goes into the attributes.
    static func index(_ notebooks: [NotebookRecord]) {
        Task.detached(priority: .utility) { replace(with: notebooks) }
    }

    private static func replace(with notebooks: [NotebookRecord]) {
        let items = notebooks.map { nb -> CSSearchableItem in
            let attrs = CSSearchableItemAttributeSet(contentType: .text)
            attrs.title = nb.title
            attrs.contentDescription = nb.pages.first?.text.prefix(300).description
            attrs.textContent = nb.pages.map(\.text).joined(separator: "\n\n")
            attrs.keywords = ["Kindle Scribe"] + nb.folderPath
            attrs.contentModificationDate = nb.syncedAt
            return CSSearchableItem(uniqueIdentifier: nb.id, domainIdentifier: domain, attributeSet: attrs)
        }
        // replace the whole set, so notebooks deleted on the Scribe disappear from Spotlight too
        let index = CSSearchableIndex.default()
        index.deleteSearchableItems(withDomainIdentifiers: [domain]) { @Sendable _ in
            index.indexSearchableItems(items) { @Sendable _ in }
        }
    }

    static func removeAll() {
        CSSearchableIndex.default().deleteSearchableItems(withDomainIdentifiers: [domain]) { @Sendable _ in }
    }
}
