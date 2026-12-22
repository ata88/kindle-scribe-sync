import AppKit
import KSSCore
import PDFKit
import SwiftUI

extension Notification.Name {
    static let openDiagnosticsWindow = Notification.Name("ScribeSync.openDiagnostics")
}

/// `Scribe Sync --screenshots DIR` (with SCRIBE_SYNC_HOME pointing to an empty
/// folder): fills a demo library, opens the windows, saves PNGs and quits.
/// CI uses this so the UI can be reviewed without a Mac at hand.
@MainActor
enum Screenshots {
    static var requestedDirectory: URL? {
        guard let i = CommandLine.arguments.firstIndex(of: "--screenshots"), i + 1 < CommandLine.arguments.count else { return nil }
        return URL(fileURLWithPath: CommandLine.arguments[i + 1], isDirectory: true)
    }

    static func run(into dir: URL) async {
        setvbuf(stdout, nil, _IONBF, 0)   // keep the progress if CI has to kill us
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let model = AppModel.shared
        makeDemoLibrary(model.store)
        model.reloadNotebooks()
        model.refreshLearning()
        // sermons from a demo Logos folder (never the real one)
        let logos = model.store.root.appendingPathComponent("LogosDemo", isDirectory: true)
        try? SermonDemo.writeFixture(root: logos)
        model.sermons.update { $0.settings.logosFolder = logos.path }
        model.sermons.refresh(force: true)
        model.selectedNotebookID = "demo-kickoff"
        model.sidebar = .all
        await pause(1.5)

        guard let main = NSApp.windows.first(where: { ($0.identifier?.rawValue ?? "").hasPrefix("main") }) else {
            print("no main window"); exit(1)
        }
        let screen = (NSScreen.main ?? NSScreen.screens[0]).visibleFrame
        print("screen \(screen) default window \(main.frame)")
        main.setFrame(screen.insetBy(dx: 8, dy: 8), display: true)
        main.makeKeyAndOrderFront(nil)
        await pause(2)
        if CommandLine.arguments.contains("--probe-toolbar") { await probeToolbar(main, dir); exit(0) }
        watchWindowGrowth(main, model)

        for appearance in [NSAppearance.Name.aqua, .darkAqua] {
            NSApp.appearance = NSAppearance(named: appearance)
            let suffix = appearance == .aqua ? "light" : "dark"
            model.showInspector = false
            model.selectedNotebookID = "demo-kickoff"
            await pause(1.5)
            capture(main, dir, "1-reader-\(suffix)")
            model.showInspector = true
            await pause(1.5)
            capture(main, dir, "2-reader-inspector-\(suffix)")
            if suffix == "light" {   // a click on the second thumbnail must show page 2
                model.showOriginal(page: 1)
                await pause(1.5)
                capture(main, dir, "2b-reader-inspector-page2")
                print("inspector page after picking page 2: \(model.inspectorPage + 1)")
            }
            model.showInspector = false
            model.selectedNotebookID = "demo-ideas"
            await pause(1.5)
            capture(main, dir, "3-figures-\(suffix)")
            model.selectedNotebookID = "demo-pending"
            await pause(1.2)
            capture(main, dir, "4-pending-\(suffix)")
            model.sidebar = .tasks
            await pause(1.2)
            capture(main, dir, "5-tasks-\(suffix)")
            if suffix == "light" { model.sendToKindle.loadShowcase() }
            model.sidebar = .sendToKindle
            await pause(1.5)
            capture(main, dir, "11-send-to-kindle-\(suffix)")
            if suffix == "light" {
                model.kindleLibrary.showcaseSignIn()
                model.sidebar = .kindleLibrary
                await pause(1.5)
                capture(main, dir, "12a-kindle-library-signin")
                model.kindleLibrary.loadShowcase()
            }
            model.selectedLibraryItem = "D2"
            model.sidebar = .kindleLibrary
            await pause(1.5)
            capture(main, dir, "12-kindle-library-\(suffix)")
            model.learningCategory = .overview
            model.sidebar = .learning
            await pause(1.8)
            capture(main, dir, "13-learning-\(suffix)")
            if suffix == "light" {
                print("learning: \(model.learning.rules.count) rules, \(model.learning.vocabulary.count) words, \(model.learning.totals.autoFixes) auto fixes")
                for (c, name) in [(LearningCategory.rules, "13b-learning-rules"), (.vocabulary, "13c-learning-vocabulary"),
                                  (.style, "13d-learning-style")] {
                    model.learningCategory = c
                    await pause(1.2)
                    capture(main, dir, name)
                }
            }
            // sermons: one already on the Scribe, the others waiting for the first go
            prepareSermonShowcase(model)
            model.selectedSermonID = model.sermons.sermons.first?.id
            UserDefaults.standard.set("overview", forKey: "sermonDetailTab")
            model.sidebar = .sermons
            await pause(1.8)
            capture(main, dir, "18-sermons-\(suffix)")
            if suffix == "light" {
                UserDefaults.standard.set("preview", forKey: "sermonDetailTab")
                await pause(4)
                capture(main, dir, "18b-sermon-preview")
                UserDefaults.standard.set("overview", forKey: "sermonDetailTab")
                print("sermons: \(model.sermons.sermons.count), source \(model.sermons.source)")
            }
            model.sidebar = .all
        }
        NSApp.appearance = NSAppearance(named: .aqua)

        NotificationCenter.default.post(name: .openDiagnosticsWindow, object: nil)
        await pause(2)
        if let diag = NSApp.windows.first(where: { ($0.identifier?.rawValue ?? "").hasPrefix("diagnostics") }) {
            diag.setFrame(screen.insetBy(dx: 30, dy: 20), display: true)
            await pause(1)
            capture(diag, dir, "6-diagnostics")
        }
        // settings tabs, rendered one by one (the Settings scene can't be opened programmatically)
        let tabs: [(String, AnyView)] = [
            ("general", AnyView(GeneralSettings())), ("sync", AnyView(SyncSettingsView())),
            ("recognition", AnyView(RecognitionSettings())), ("notes", AnyView(NotesSettings())),
            ("amazon", AnyView(AccountSettings())), ("updates", AnyView(UpdateSettings())),
        ]
        for (name, view) in tabs {
            render(view.environment(model).tint(Theme.accent), size: NSSize(width: 600, height: 560), dir, "7-settings-\(name)")
        }

        // views that live in popovers / other states, rendered offscreen
        render(MenuBarPanel().environment(model).tint(Theme.accent), size: NSSize(width: 330, height: 520), dir, "8-menubar")
        render(ActivityPanel().environment(model).tint(Theme.accent), size: NSSize(width: 340, height: 360), dir, "9-activity")
        render(OnboardingView().environment(model).tint(Theme.accent), size: NSSize(width: 900, height: 820), dir, "10-onboarding")
        if let nb = model.notebook("demo-journal"), let p = nb.pages.last {
            render(LearnedFixesPopover(notebook: nb, page: p, suggestions: [WordSuggestion(word: "Kubernetis", replacement: "Kubernetes")],
                                       isPresented: .constant(true)).environment(model).tint(Theme.accent),
                   size: NSSize(width: 360, height: 330), dir, "14-learned-popover")
        }
        // the way back: a draft with handwriting shared to a (demo) Drive folder, taken in for real
        if let s = model.sermons.sermons.first {
            let title = SermonPlan.kindleTitle(s, stamp: s.modified, english: false)
            if let sent = try? await model.sermons.renderFile(s, kindleTitle: title, fileName: AppModel.safeFileName(title) + ".pdf") {
                model.sermons.update { st in
                    st.records[s.id, default: SermonRecord()].versions.append(
                        SentVersion(hash: SermonPlan.contentHash(s), kindleTitle: title, stamp: s.modified, sentAt: Date(), state: .sent))
                }
                let drive = model.store.root.appendingPathComponent("DriveDemo", isDirectory: true)
                try? FileManager.default.createDirectory(at: drive, withIntermediateDirectories: true)
                try? DraftAnnotations.simulateAnnotations(original: sent, notes: [
                    (page: 0, x: 305, y: 255, text: "Beispiel: Navi im Tunnel – kein Empfang, trotzdem weiterfahren"),
                    (page: 0, x: 305, y: 430, text: "V. 4 langsam lesen!"),
                    (page: 1, x: 40, y: 330, text: "Frage an die Gemeinde: Wem folgst du blind?"),
                ], to: drive.appendingPathComponent(AppModel.safeFileName(title) + ".pdf"))
                model.sermons.update { $0.settings.importFolder = drive.path }
                await model.sermons.scanImports(force: true)
                // no AI model in CI: show what it would read
                let demo = ["Beispiel: Navi im Tunnel – kein Empfang, trotzdem weiterfahren", "V. 4 langsam lesen!",
                            "Frage an die Gemeinde: Wem folgst du blind?"]
                model.sermons.update { st in
                    guard var r = st.records[s.id] else { return }
                    for i in r.draftNotes.indices where r.draftNotes[i].text == nil { r.draftNotes[i].text = demo[min(i, demo.count - 1)] }
                    if !r.draftNotes.isEmpty { r.draftNotes[r.draftNotes.count - 1].integrated = true }
                    st.records[s.id] = r
                }
                print("draft notes imported: \(model.sermons.state.records[s.id]?.draftNotes.count ?? 0)")
                model.selectedSermonID = s.id
                UserDefaults.standard.set("overview", forKey: "sermonDetailTab")
                model.sidebar = .sermons
                await pause(2)
                capture(main, dir, "18d-sermon-draft-notes")
                render(DraftNotesCard(service: model.sermons, sermon: s).environment(model).tint(Theme.accent),
                       size: NSSize(width: 620, height: 520), dir, "18e-draft-notes-card")
                model.sidebar = .all
            }
        }
        // the reading list: a page on the Scribe (real reader PDF), one on its way, one cleaned up
        await prepareReadingListShowcase(model)
        model.sidebar = .readingList
        await pause(1.5)
        capture(main, dir, "21-reading-list")
        model.readingList.selectedID = nil
        await pause(0.8)
        capture(main, dir, "21b-reading-list-settings")
        print("reading list: \(model.readingList.items.map { "\($0.state.rawValue) \($0.pages ?? 0)p" })")

        // ⌘K quick open with a query, and the toast
        model.showQuickOpen = false
        render(QuickOpenSearchPreview(query: "Hirte").environment(model).tint(Theme.accent),
               size: NSSize(width: 680, height: 520), dir, "19-quick-open")
        render(QuickOpenSearchPreview(query: "Joh 10").environment(model).tint(Theme.accent),
               size: NSSize(width: 680, height: 520), dir, "20b-quick-open-bible")
        model.sidebar = .all
        model.selectedNotebookID = "demo-quiet"
        await pause(1.0)
        capture(main, dir, "20-bible-refs")
        if let s = model.sermons.sermons.first(where: { !$0.passages.isEmpty }) {
            render(PassageNotesCard(sermon: s).environment(model).tint(Theme.accent).padding(20).frame(width: 640),
                   size: NSSize(width: 680, height: 420), dir, "20c-sermon-passage-notes")
        }
        print("bible: quick open \(QuickOpenView.search("Joh 10", model: model).count) hits, sermon passages \(model.sermons.sermons.map { $0.passages.count })")
        model.selectedNotebookID = "demo-kickoff"
        model.sidebar = .all
        model.showQuickOpen = true
        await pause(1.2)
        capture(main, dir, "19b-quick-open-window")
        model.showQuickOpen = false
        model.toast("Text kopiert", symbol: "doc.on.doc")
        await pause(0.6)
        capture(main, dir, "19c-toast")
        render(SermonSettingsView(service: model.sermons).environment(model).tint(Theme.accent),
               size: NSSize(width: 520, height: 640), dir, "18c-sermon-settings")
        if let s = model.sermons.sermons.first, let url = await model.sermons.preview(s), let doc = PDFDocument(url: url) {
            print("sermon pdf: \(doc.pageCount) pages")
            for i in 0..<min(3, doc.pageCount) {
                guard let page = doc.page(at: i) else { continue }
                let img = page.thumbnail(of: NSSize(width: ScribePage.width * 2, height: ScribePage.height * 2), for: .mediaBox)
                if let tiff = img.tiffRepresentation, let rep = NSBitmapImageRep(data: tiff), let png = rep.representation(using: .png, properties: [:]) {
                    try? png.write(to: dir.appendingPathComponent("17-sermon-pdf-\(i + 1).png"))
                }
            }
        }
        render(LearningChartCard(weeks: model.learning.weeks).environment(model).tint(Theme.accent),
               size: NSSize(width: 720, height: 340), dir, "16-learning-chart")
        render(PropagationBanner(propagation: Propagation(notebookID: "demo-kickoff", page: 0,
                                                          changes: [.init(from: "Muller", to: "Müller", pages: 3)], pages: 3,
                                                          activated: [.init(from: "Muller", to: "Müller", pages: 2)]))
                .environment(model).tint(Theme.accent), size: NSSize(width: 680, height: 160), dir, "15-propagation")
        print("screenshots written to \(dir.path)")

        // stress: what users do all day – open/close the original, switch notebooks and appearance
        if CommandLine.arguments.contains("--stress") {
            let ids = ["demo-kickoff", "demo-ideas", "demo-pending", "demo-shopping"]
            // a window wider or taller than the screen means a view pushes it: the start of the loop
            // that ended 1.5.0's stress test at 6920 px – fail right away and name the view
            func checkWindow(_ what: String) {
                let screen = (main.screen ?? NSScreen.main)?.visibleFrame ?? main.frame
                guard main.frame.width > screen.width + 2 || main.frame.height > screen.height + 2 else { return }
                print("== window grew beyond the screen: \(Int(main.frame.width))x\(Int(main.frame.height)) on \(what), sidebar \(model.sidebar.map { "\($0)" } ?? "-")")
                fflush(stdout)
                exit(3)
            }
            func stressRound(_ i: Int) async {
                if i % 25 == 0 { print("stress round \(i)") }
                if i % 11 == 0 {
                    // resize like a user can: setFrame ignores minSize, the mouse does not – so stay inside
                    // [minSize, screen]; going below the minimum is a state users can never reach
                    let f = main.frame
                    let screen = (main.screen ?? NSScreen.main)?.visibleFrame ?? f
                    let minW = max(main.minSize.width, 980), minH = max(main.minSize.height, 652)
                    let w = i % 22 == 0 ? minW : min(screen.width, minW + 60)
                    let h = i % 33 == 0 ? minH : min(screen.height, minH + 40)
                    print("stress \(i) resize \(Int(w))x\(Int(h)) on \(model.sidebar.map { "\($0)" } ?? "-") nb=\(model.selectedNotebookID ?? "-") inspector=\(model.showInspector) quickOpen=\(model.showQuickOpen)")
                    main.setFrame(NSRect(x: screen.minX, y: screen.maxY - h, width: w, height: h), display: true)
                }
                model.selectedNotebookID = ids[i % ids.count]
                await pause(0.25)
                model.showInspector.toggle()
                await pause(0.25)
                if i % 7 == 0 { NSApp.appearance = NSAppearance(named: i % 14 == 0 ? .darkAqua : .aqua) }
                if i % 9 == 0 { model.sidebar = [SidebarItem.tasks, .all, .learning][(i / 9) % 3] }
                if i % 13 == 0 { model.learningCategory = LearningCategory.allCases[(i / 13) % 4] }
                if i % 17 == 0, !model.sermons.sermons.isEmpty {   // every sermon in turn, with and without passages
                    model.sidebar = .sermons
                    model.selectedSermonID = model.sermons.sermons[(i / 17) % model.sermons.sermons.count].id
                }
                if i % 29 == 0 { model.sidebar = .readingList; model.readingList.selectedID = i % 58 == 0 ? nil : "demo-read-1" }
                if i % 19 == 0 { model.showQuickOpen.toggle() }
                if i % 23 == 0 { model.toast("Stress \(i)") }
                model.scrollTarget = i % 2
                await pause(0.15)
                // where it was, should the next round hang
                print("stress \(i): \(model.sidebar.map { "\($0)" } ?? "-") nb=\(model.selectedNotebookID ?? "-") sermon=\(model.selectedSermonID ?? "-") size=\(Int(main.frame.width))x\(Int(main.frame.height))")
                if model.sidebar == .readingList, let split = findSplit(main.contentView) {
                    print("   cols \(split.arrangedSubviews.map { "\(Int($0.frame.width))" }.joined(separator: "|"))")
                }
                checkWindow("stress \(i)")
            }
            // a resize while the toast fades out – the 1.5.0 crash: a global animated transaction (the toast
            // fading 1.6 s after it appeared) made SwiftUI animate the window size, 44 px wider each pass,
            // until AppKit gave up at 7008 px. Without the fix this hit at 1.76 s; it runs first, a crash ends the run
            do {
                let screen = (main.screen ?? NSScreen.main)?.visibleFrame ?? main.frame
                let minW = max(main.minSize.width, 980), minH = max(main.minSize.height, 652)
                func size(_ w: CGFloat) { main.setFrame(NSRect(x: screen.minX, y: screen.maxY - minH - 25, width: w, height: minH + 25), display: true) }
                model.sidebar = .readingList; model.readingList.selectedID = "demo-read-1"
                size(minW + 44); await pause(1)
                for k in 0..<20 {
                    let delay = 1.40 + 0.03 * Double(k)   // the toast fades out from 1.6 s on
                    model.toast("Toast \(k)")
                    await pause(delay)
                    print("toast-resize \(k): resize \(String(format: "%.2f", delay)) s after a toast")
                    size(minW); await pause(0.6); checkWindow("toast-resize \(k)")
                    size(minW + 44); await pause(0.8)
                }
                print("toast-resize done")
            }
            for i in 0..<450 { await stressRound(i) }   // three times the day: the layout trouble it hunts shows up only now and then
            // replay of the stretch where 1.5.0 crashed twice the same way (round 440, window at 6920 px): the
            // quick-open palette open across a switch to the reading list, closed with a toast, then a resize
            for rep in 0..<10 {
                print("replay \(rep)")
                for i in 418...440 { await stressRound(i) }
            }
            print("stress done")

            // resize sweep: every view through many window sizes – a layout that feeds back into
            // the window size loops or throws here, and the log names the view
            let screen = (main.screen ?? NSScreen.main)?.visibleFrame ?? main.frame
            let minW = max(main.minSize.width, 980), minH = max(main.minSize.height, 652)
            var views: [(String, () -> Void)] = [
                ("all", { model.sidebar = .all; model.selectedNotebookID = "demo-kickoff" }),
                ("quiet", { model.sidebar = .all; model.selectedNotebookID = "demo-quiet" }),
                ("tasks", { model.sidebar = .tasks }),
                ("learning", { model.sidebar = .learning; model.learningCategory = .overview }),
                ("send", { model.sidebar = .sendToKindle }),
                ("library", { model.sidebar = .kindleLibrary }),
                ("reading-settings", { model.sidebar = .readingList; model.readingList.selectedID = nil }),
                ("reading-pdf", { model.sidebar = .readingList; model.readingList.selectedID = "demo-read-1" }),
                ("reading-fetching", { model.sidebar = .readingList; model.readingList.selectedID = "demo-read-4" }),
            ]
            for s in model.sermons.sermons {
                views.append(("sermon \(s.title)", { model.sidebar = .sermons; model.selectedSermonID = s.id }))
            }
            for (name, show) in views {
                show()
                await pause(0.4)
                for step in 0..<8 {
                    let w = minW + (screen.width - minW) * CGFloat([0, 1, 0.5, 0.1, 0.9, 0.3, 0, 0.7][step])
                    let h = minH + (screen.height - minH) * CGFloat([0, 1, 0.2, 0.8, 0, 0.5, 1, 0.1][step])
                    print("sweep \(name) \(Int(w))x\(Int(h))")
                    main.setFrame(NSRect(x: screen.minX, y: screen.maxY - h, width: w, height: h), display: true)
                    await pause(0.25)
                    checkWindow("sweep \(name)")
                }
            }
            print("sweep done")

            // the PDF previews in the main window, narrowed and widened in quick succession: a preview that
            // scales its page to its width and reports that as its size pushes the window wider each time
            var previews: [(String, () -> Void)] = [
                ("reading-pdf", { model.sidebar = .readingList; model.readingList.selectedID = "demo-read-1" }),
            ]
            for s in model.sermons.sermons {
                previews.append(("sermon \(s.title)", { model.sidebar = .sermons; model.selectedSermonID = s.id }))
            }
            for (name, show) in previews {
                show()
                for step in 0..<12 {
                    let w = step % 2 == 0 ? minW : min(screen.width, minW + 44)
                    let h = step % 3 == 0 ? minH : min(screen.height, minH + 25)
                    print("pdf \(name) \(Int(w))x\(Int(h))")
                    main.setFrame(NSRect(x: screen.minX, y: screen.maxY - h, width: w, height: h), display: true)
                    await pause([0.05, 0.4, 0.15][step % 3])
                    checkWindow("pdf \(name)")
                }
            }
            print("pdf done")

            // the original at the narrowest window: open and close it on every notebook, quickly and
            // slowly, animated like the toolbar button, while the reader scrolls – the 1.5.0 hang
            main.setFrame(NSRect(x: screen.minX, y: screen.maxY - minH, width: minW, height: minH), display: true)
            model.sidebar = .all
            model.showInspector = false
            for i in 0..<240 {
                if i % 30 == 0 { model.selectedNotebookID = (ids + ["demo-quiet"])[(i / 30) % 5] }
                if i % 3 == 0 { model.scrollTarget = i % 2 }
                print("inspector \(i) nb=\(model.selectedNotebookID ?? "-") shown=\(model.showInspector) \(Int(main.frame.width))x\(Int(main.frame.height))")
                if i % 2 == 0 { withAnimation(.snappy) { model.showInspector.toggle() } } else { model.showInspector.toggle() }
                await pause([0.02, 0.3, 0.08, 0.5, 0.15][i % 5])
                checkWindow("inspector \(i)")
            }
            model.showInspector = false
            print("inspector done")
        }
        exit(0)
    }

    /// The 1.5.0 crash: something made SwiftUI widen the window to 6920 px within one display cycle,
    /// until AppKit gave up. When the window outgrows the screen, write down at once what asks for
    /// the width – the state, every split view column and every hosting view that wants more than the screen.
    private static func findSplit(_ v: NSView?) -> NSSplitView? {
        guard let v else { return nil }
        if let s = v as? NSSplitView, s.arrangedSubviews.count == 3 { return s }
        for sub in v.subviews { if let s = findSplit(sub) { return s } }
        return nil
    }

    private static func watchWindowGrowth(_ main: NSWindow, _ model: AppModel) {
        var reports = 0
        NotificationCenter.default.addObserver(forName: NSWindow.didResizeNotification, object: main, queue: nil) { _ in
            MainActor.assumeIsolated {
                let screen = (main.screen ?? NSScreen.main)?.visibleFrame ?? .zero
                guard reports < 4, main.frame.width > screen.width + 2 else { return }
                reports += 1
                print("== window grows: \(Int(main.frame.width))x\(Int(main.frame.height)) – sidebar \(model.sidebar.map { "\($0)" } ?? "-") nb=\(model.selectedNotebookID ?? "-") reading=\(model.readingList.selectedID ?? "-") sermon=\(model.selectedSermonID ?? "-") inspector=\(model.showInspector) quickOpen=\(model.showQuickOpen)")
                let responder = main.firstResponder
                let field = (responder as? NSTextView).flatMap { $0.isFieldEditor ? $0.delegate : nil }
                print("   focus: \(responder.map { String(describing: type(of: $0)) } ?? "none")\(field.map { " editing \(String(describing: type(of: $0)))" } ?? "")")
                func walk(_ v: NSView, _ depth: Int) {
                    guard depth < 40 else { return }
                    let name = String(describing: type(of: v))
                    if let split = v as? NSSplitView {
                        let cols = split.arrangedSubviews.map { "\(Int($0.frame.width))(fits \(Int($0.fittingSize.width)))" }
                        print("   split depth \(depth): \(cols.joined(separator: " | "))")
                        // inside the list column: every view that reports more than the column's maximum
                        if split.arrangedSubviews.count == 3 {
                            var lines = 0
                            func wide(_ w: NSView, _ d: Int) {
                                guard lines < 45, d < depth + 30 else { return }
                                let fit = w.fittingSize.width, intrinsic = w.intrinsicContentSize.width
                                if fit > 440 || intrinsic > 440 || w.frame.width > 440 {
                                    lines += 1
                                    print("     \(String(repeating: " ", count: d - depth))\(type(of: w)) frame \(Int(w.frame.width)) fits \(Int(fit)) intrinsic \(Int(intrinsic)) constraints \(w.constraints.filter { $0.firstAttribute == .width }.map { "\($0.relation == .equal ? "=" : $0.relation == .lessThanOrEqual ? "<=" : ">=")\(Int($0.constant))@\(Int($0.priority.rawValue))" }.joined(separator: ","))")
                                }
                                w.subviews.forEach { wide($0, d + 1) }
                            }
                            wide(split.arrangedSubviews[1], depth + 1)
                        }
                    } else if name.contains("Hosting"), v.fittingSize.width > screen.width {
                        print("   \(name) depth \(depth): frame \(Int(v.frame.width)) fits \(Int(v.fittingSize.width))")
                    } else if v is NSTextField || v is NSTextView {
                        print("   \(name) depth \(depth): frame \(Int(v.frame.width)) intrinsic \(Int(v.intrinsicContentSize.width)) fits \(Int(v.fittingSize.width))")
                    }
                    v.subviews.forEach { walk($0, depth + 1) }
                }
                if let root = main.contentView?.superview ?? main.contentView { walk(root, 0) }
                fflush(stdout)
            }
        }
    }

    /// Demo state of the sermon area: content seen a while ago, one sermon already on the Scribe.
    private static func prepareSermonShowcase(_ model: AppModel) {
        let past = Date().addingTimeInterval(-900)
        let list = model.sermons.sermons
        model.sermons.update { st in
            for (i, s) in list.enumerated() {
                var r = st.records[s.id] ?? SermonRecord()
                r.seenHash = SermonPlan.contentHash(s)
                r.seenAt = past
                if i == 1 && r.versions.isEmpty {
                    r.versions = [SentVersion(hash: r.seenHash!, kindleTitle: SermonPlan.kindleTitle(s, stamp: s.modified, english: false),
                                              stamp: s.modified, sentAt: past, state: .sent)]
                }
                st.records[s.id] = r
            }
        }
    }

    private static func prepareReadingListShowcase(_ model: AppModel) async {
        let rl = model.readingList
        let now = Date()
        let body = (1...14).map { i in
            "<p>\(i == 1 ? "Wer auf Papier liest, liest anders." : "Absatz \(i).") Tiefes Lesen braucht Zeit und Ruhe – und einen Ort ohne Benachrichtigungen. Der Scribe ist so ein Ort: kein Feed, kein Werbebanner, nur der Text.</p>"
        }.joined()
        let page = "<html><head><title>Die Kunst des langsamen Lesens</title></head><body><nav>Start · Abo</nav><article><h1>Die Kunst des langsamen Lesens</h1><p class=\"byline\">Von Anna Beispiel</p><h2>Warum Papier anders wirkt</h2>\(body)<blockquote>Lesen ist Denken mit fremdem Gehirn.</blockquote></article></body></html>"
        var sent = ReadingItem(id: "demo-read-1", url: "https://blog.example.com/langsam-lesen", title: "Die Kunst des langsamen Lesens",
                               site: "blog.example.com", addedAt: now.addingTimeInterval(-3 * 86_400), state: .sent)
        sent.sentAt = sent.addedAt; sent.kindleTitle = sent.title; sent.byline = "Anna Beispiel"
        sent.excerpt = "Tiefes Lesen braucht Zeit und Ruhe – und einen Ort ohne Benachrichtigungen."
        if let a = try? await WebArticleFetcher.extract(html: page, baseURL: URL(string: sent.url)!) {
            var layout = SermonLayout(); layout.margin = .none
            if let out = try? await SermonPDF.render(html: ReaderHTML.document(a), layout: layout, footer: "blog.example.com · " + a.title,
                                                     ruledMargin: false, prepare: ReaderHTML.prepareScript, baseURL: a.url, pageScripts: false) {
                try? out.data.write(to: rl.store.folder.appendingPathComponent(sent.id + ".pdf"))
                sent.fileName = sent.id + ".pdf"; sent.pages = out.pages; sent.words = a.words
            }
        }
        var pinned = ReadingItem(id: "demo-read-2", url: "https://theologie.example.org/psalm-23", title: "Psalm 23 im Zusammenhang gelesen",
                                 site: "theologie.example.org", addedAt: now.addingTimeInterval(-12 * 86_400), state: .sent, pinned: true)
        pinned.sentAt = pinned.addedAt; pinned.words = 2400; pinned.kindleTitle = pinned.title
        var soon = ReadingItem(id: "demo-read-3", url: "https://news.example.com/kirche-und-ki", title: "Was KI für Gemeinden bedeutet",
                               site: "news.example.com", addedAt: now.addingTimeInterval(-13 * 86_400), state: .sent)
        soon.sentAt = soon.addedAt; soon.words = 1300; soon.kindleTitle = soon.title
        let fetching = ReadingItem(id: "demo-read-4", url: "https://zeit.example.de/wissen/schlaf", title: "", site: "zeit.example.de", addedAt: now, state: .fetching)
        var removed = ReadingItem(id: "demo-read-5", url: "https://blog.example.com/fokus", title: "Fokus in lauten Zeiten",
                                  site: "blog.example.com", addedAt: now.addingTimeInterval(-20 * 86_400), state: .removed)
        removed.removedAt = now.addingTimeInterval(-5 * 86_400)
        rl.update { $0.items = [removed, soon, pinned, sent, fetching] }
        rl.selectedID = sent.id
    }

    private static func pause(_ seconds: Double) async {
        let t0 = Date()
        try? await Task.sleep(for: .seconds(seconds))
        let late = Date().timeIntervalSince(t0) - seconds
        if late > 1 { print("main thread was blocked for \(Int(late)) s") }
    }

    /// Real window pixels via screencapture (needs Screen Recording permission – CI grants it);
    /// falls back to drawing the view hierarchy, which misses materials and Metal layers.
    private static func capture(_ window: NSWindow, _ dir: URL, _ name: String) {
        print("capturing \(name) …")
        let url = dir.appendingPathComponent(name + ".png")
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
        p.arguments = ["-x", "-o", "-l", String(window.windowNumber), url.path]
        try? p.run()
        p.waitUntilExit()
        if p.terminationStatus == 0, let size = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? Int,
           size > 20_000 {
            print("saved \(name) (screencapture)")
            return
        }
        guard let view = window.contentView?.superview ?? window.contentView else { return }
        save(view, dir, name)
    }

    private static func probeToolbar(_ w: NSWindow, _ dir: URL) async {
        NSApp.appearance = NSAppearance(named: .aqua)
        NSApp.activate(ignoringOtherApps: true)
        await pause(1.5)
        func dump(_ v: NSView, _ depth: Int) {
            let f = v.convert(v.bounds, to: nil)
            guard f.maxY > w.frame.height - 50, depth < 24 else { return }
            let bg = v.layer?.backgroundColor.map { "\($0.components ?? [])" } ?? "-"
            print(String(repeating: " ", count: depth) + "\(type(of: v)) \(Int(f.minX)),\(Int(f.minY)) \(Int(f.width))x\(Int(f.height)) hidden=\(v.isHidden) a=\(v.alphaValue) bg=\(bg)")
            v.subviews.forEach { dump($0, depth + 1) }
        }
        if let root = w.contentView?.superview { dump(root, 0) }
        guard let r = PerfTest.readerScrollView(w) else { print("no reader"); return }
        func shot(_ name: String) async {
            await pause(0.7)
            capture(w, dir, name)
            r.contentView.setBoundsOrigin(NSPoint(x: 0, y: 60)); r.reflectScrolledClipView(r.contentView)
            await pause(0.7)
            capture(w, dir, name + "-scrolled")
            r.contentView.setBoundsOrigin(NSPoint(x: 0, y: -r.contentInsets.top)); r.reflectScrolledClipView(r.contentView)
        }
        await shot("a-now")
        r.drawsBackground = false
        await shot("b-clear-scrollview")
        r.drawsBackground = true
        w.titlebarAppearsTransparent = true
        await shot("c-transparent-titlebar")
        r.drawsBackground = false
        await shot("d-both")
        w.titlebarAppearsTransparent = false
        r.drawsBackground = true
        UserDefaults.standard.set(true, forKey: "probeToolbar")
        await shot("e-swiftui-hidden")
        r.drawsBackground = false
        await shot("f-swiftui-hidden-clear")
        UserDefaults.standard.set(false, forKey: "probeToolbar")
    }

    private static func render<V: View>(_ view: V, size: NSSize, _ dir: URL, _ name: String) {
        let host = NSHostingView(rootView: view.frame(width: size.width, height: size.height)
            .background(Color(nsColor: .windowBackgroundColor)))
        host.frame = NSRect(origin: .zero, size: size)
        let w = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        w.contentView = host
        w.orderFront(nil)
        host.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(1.2))
        save(host, dir, name)
        w.orderOut(nil)
    }

    private static func save(_ view: NSView, _ dir: URL, _ name: String) {
        guard let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return }
        view.cacheDisplay(in: view.bounds, to: rep)
        if let data = rep.representation(using: .png, properties: [:]) {
            try? data.write(to: dir.appendingPathComponent(name + ".png"))
            print("saved \(name)")
        }
    }

    // MARK: demo content

    private static func makeDemoLibrary(_ store: LibraryStore) {
        let tools = MacImageTools()
        func page(_ lines: [String], sketch: Bool = false) -> Data { SelfTest.syntheticPage(lines: lines, sketch: sketch) }

        let kickoffPages = [
            page(["Projekt Kickoff", "- Ziele klären", "- Budget prüfen", "Termin: Montag 10 Uhr"]),
            page(["Nächste Schritte", "- Angebot einholen", "- Team informieren"]),
        ]
        var kickoff = NotebookRecord(id: "demo-kickoff", title: "Projekt Kickoff", folderPath: ["Arbeit"],
                                     modificationTime: "1", status: .done, syncedAt: Date().addingTimeInterval(-3600),
                                     noteID: "x-coredata://demo/1", noteFolder: "Kindle Scribe/Arbeit")
        kickoff.pages = [
            PageRecord(index: 0, imageHash: "k0", imageFile: (try? store.writeImage(kickoffPages[0], notebookID: kickoff.id, name: "page-0001.png")) ?? "",
                       ocrText: "# Projekt Kickoff\n\nZiele für das **erste Quartal**:\n\n- Ziele klären mit dem Team\n- Budget prüfen und *freigeben*\n- [ ] Angebot von Müller einholen\n- [x] Raum reservieren\n\nTermin: Montag 10 Uhr im Konferenzraum[?]\n\n> Wichtig: Projetkplan bis Freitag fertigstellen.",
                       status: .recognized, model: "Qwen 3.5 · 9B", recognizedAt: Date()),
            PageRecord(index: 1, imageHash: "k1", imageFile: (try? store.writeImage(kickoffPages[1], notebookID: kickoff.id, name: "page-0002.png")) ?? "",
                       ocrText: "## Nächste Schritte\n\n1. Angebot einholen\n2. Team informieren\n3. Zeitplan abstimmen\n\n| Wer | Was | Bis |\n|---|---|---|\n| Anna | Budget | Fr |\n| Tom | Angebot | Mo |",
                       userText: "## Nächste Schritte\n\n1. Angebot einholen\n2. Team informieren\n3. Zeitplan abstimmen\n\n| Wer | Was | Bis |\n|---|---|---|\n| Anna | Budget | Freitag |\n| Tom | Angebot | Montag |",
                       status: .recognized, model: "Qwen 3.5 · 9B", recognizedAt: Date()),
        ]
        try? store.save(kickoff)

        let ideaPNG = page(["Idee: Gartenhaus", "Maße grob 3 x 2 m"], sketch: true)
        var ideas = NotebookRecord(id: "demo-ideas", title: "Ideen & Skizzen", folderPath: ["Privat"], modificationTime: "1",
                                   status: .done, syncedAt: Date().addingTimeInterval(-86_400))
        let ideaFile = (try? store.writeImage(ideaPNG, notebookID: ideas.id, name: "page-0001.png")) ?? ""
        var fig = Figure(id: 1, box: NormRect(x0: 0.58, y0: 0.53, x1: 0.88, y1: 0.78))
        if let crop = tools.cropFigure(ideaPNG, box: fig.box) {
            fig.box = crop.box
            fig.imageFile = try? store.writeImage(crop.png, notebookID: ideas.id, name: "fig-0001-1.png")
        }
        ideas.pages = [PageRecord(index: 0, imageHash: "i0", imageFile: ideaFile,
                                  ocrText: "# Idee: Gartenhaus\n\nMaße grob 3 x 2 m, Dach leicht geneigt.\n\n[[Grafik 1]]\n\nMaterial: Lärche, unbehandelt.",
                                  figures: [fig], status: .recognized, model: "Qwen 3.5 · 9B", recognizedAt: Date())]
        try? store.save(ideas)

        var pending = NotebookRecord(id: "demo-pending", title: "Besprechung Dienstag", folderPath: ["Arbeit"],
                                     modificationTime: "1", status: .recognizing, syncedAt: Date())
        let pendingPNG = page(["Besprechung", "- Punkt eins"])
        pending.pages = [
            PageRecord(index: 0, imageHash: "p0", imageFile: (try? store.writeImage(pendingPNG, notebookID: pending.id, name: "page-0001.png")) ?? "",
                       status: .pending),
            PageRecord(index: 1, imageHash: "p1", imageFile: (try? store.writeImage(pendingPNG, notebookID: pending.id, name: "page-0002.png")) ?? "",
                       status: .failed, error: "Das KI-Modell ist noch nicht geladen."),
        ]
        try? store.save(pending)

        // quiet time: Bible references become links and lead to the sermon on the same passage
        var quiet = NotebookRecord(id: "demo-quiet", title: "Stille Zeit", folderPath: ["Privat"], modificationTime: "1",
                                   status: .done, syncedAt: Date().addingTimeInterval(-1800))
        let quietPNG = page(["Stille Zeit", "Joh 10,11-14", "Ps 23"])
        quiet.pages = [PageRecord(index: 0, imageHash: "q0",
                                  imageFile: (try? store.writeImage(quietPNG, notebookID: quiet.id, name: "page-0001.png")) ?? "",
                                  ocrText: "# Stille Zeit\nJoh 10,11-14 – der gute Hirte kennt die Seinen.\n\n- Vgl. Ps 23,1 und Hes 34,11\n- [ ] Röm 8,28 für Sonntag nachlesen\n\n> Er geht voran, nicht hinterher.",
                                  status: .recognized, model: "Qwen 3.5 · 9B", recognizedAt: Date())]
        try? store.save(quiet)

        var shopping = NotebookRecord(id: "demo-shopping", title: "Einkauf", modificationTime: "1", status: .done,
                                      syncedAt: Date().addingTimeInterval(-7200))
        let shopPNG = page(["Einkaufsliste", "- Milch", "- Brot"])
        shopping.pages = [PageRecord(index: 0, imageHash: "s0",
                                     imageFile: (try? store.writeImage(shopPNG, notebookID: shopping.id, name: "page-0001.png")) ?? "",
                                     ocrText: "# Einkaufsliste\n\n- [ ] Milch\n- [ ] Brot\n- [x] Äpfel\n- [ ] Kaffee",
                                     status: .recognized, model: "Qwen 3.5 · 9B", recognizedAt: Date())]
        try? store.save(shopping)

        // a diary corrected over ten weeks: first by hand, then more and more by learned rules
        let truth = "Treffen mit Müller und Anna im Büro\n\nKubernetes Cluster für das Süd-Team planen\n\n- [ ] Angebot an Schwarzenegger GmbH\n- [ ] Lärche bestellen, Dach prüfen"
        let errors = [("Müller", "Muller"), ("Anna", "Anan"), ("Büro", "Buro"), ("Kubernetes", "Kubanetes"),
                      ("Süd", "Sud"), ("Schwarzenegger", "Schwarzeneger"), ("Dach", "Doch")]
        var journal = NotebookRecord(id: "demo-journal", title: "Wochennotizen", folderPath: ["Arbeit"], modificationTime: "1",
                                     status: .done, syncedAt: Date().addingTimeInterval(-2 * 86_400))
        let journalPNG = page(["Wochennotizen", "Treffen mit Müller"])
        for w in 0..<10 {
            var raw = truth
            for (t, e) in errors { raw = raw.replacingOccurrences(of: t, with: e) }
            var p = PageRecord(index: w, imageHash: "j\(w)",
                               imageFile: (try? store.writeImage(journalPNG, notebookID: journal.id, name: String(format: "page-%04d.png", w + 1))) ?? "",
                               status: .recognized, model: "Qwen 3.5 · 9B",
                               recognizedAt: Date().addingTimeInterval(-Double(9 - w) * 7 * 86_400 - 3600))
            if w < 4 {
                p.ocrText = raw
                p.userText = truth
            } else {
                var ocr = raw
                var fixes: [AutoFix] = []
                for (t, e) in errors.prefix(min(errors.count - 1, w)) {
                    ocr = ocr.replacingOccurrences(of: e, with: t)
                    fixes.append(AutoFix(from: e, to: t))
                }
                p.ocrText = ocr
                p.rawText = raw
                p.autoFixes = fixes
                p.userText = ocr == truth ? nil : truth
            }
            journal.pages.append(p)
        }
        try? store.save(journal)

        // the notebook with the notes on a sermon (matched by its title)
        var notes = NotebookRecord(id: "demo-sermon-notes", title: "Der gute Hirte", folderPath: ["Predigten"], modificationTime: "1",
                                   status: .done, syncedAt: Date().addingTimeInterval(-5400))
        let notesPNG = page(["Der gute Hirte", "Beispiel Bergführerin"])
        notes.pages = [
            PageRecord(index: 0, imageHash: "sn0", imageFile: (try? store.writeImage(notesPNG, notebookID: notes.id, name: "page-0001.png")) ?? "",
                       ocrText: "Zu 1: Beispiel mit der Bergführerin ausbauen – sie kannte den Weg, weil sie ihn oft gegangen ist.\n\n- Frage an die Gemeinde: Wem folgst du, wenn du nichts siehst?",
                       status: .recognized, model: "Qwen 3.5 · 9B", recognizedAt: Date().addingTimeInterval(-5400)),
            PageRecord(index: 1, imageHash: "sn1", imageFile: (try? store.writeImage(notesPNG, notebookID: notes.id, name: "page-0002.png")) ?? "",
                       ocrText: "Schluss: Psalm 23,6 ganz vorlesen. Lied danach: „Der Herr ist mein getreuer Hirt“.",
                       status: .recognized, model: "Qwen 3.5 · 9B", recognizedAt: Date().addingTimeInterval(-3600)),
        ]
        try? store.save(notes)

        // the kickoff page got one learned fix
        if var k = store.notebook("demo-kickoff"), let text = k.pages[0].ocrText {
            k.pages[0].rawText = text.replacingOccurrences(of: "Müller", with: "Muller")
            k.pages[0].autoFixes = [AutoFix(from: "Muller", to: "Müller")]
            try? store.save(k)
        }
    }
}
