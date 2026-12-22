import AppKit
import KSSCore
import SwiftUI

/// Measures how long the main thread is unavailable: a background thread knocks every few
/// milliseconds and notes how long the answer takes. While nobody answers, no click, key or
/// scroll is handled either – from about 100 ms it feels sluggish, from two seconds macOS
/// shows the beachball.
final class HangWatch: @unchecked Sendable {
    /// `cpu` is what the main thread itself computed during its busiest stall. Unlike the waiting time it does
    /// not depend on how busy the machine is, or on the emulated graphics of a virtual one.
    /// `hitch` is what was missing for sixty frames a second, all stalls together.
    struct Result { var over16 = 0; var hitch = 0.0; var cpu = 0.0; var worst = 0.0; var over50 = 0; var over100 = 0; var over250 = 0; var blocked = 0.0; var worstAt = 0.0 }
    private let lock = NSLock()
    private var result = Result()
    private var stalls: [Double] = []
    private var running = true
    private var began = DispatchTime.now()

    @MainActor init() {
        let main = pthread_mach_thread_np(pthread_self())
        let t = Thread { [self] in
            while lock.withLock({ running }) {
                let t0 = DispatchTime.now(), c0 = Self.cpu(main)
                let answered = DispatchSemaphore(value: 0)
                DispatchQueue.main.async { answered.signal() }
                answered.wait()
                let ms = Double(DispatchTime.now().uptimeNanoseconds - t0.uptimeNanoseconds) / 1e6
                let cpu = Self.cpu(main) - c0
                lock.withLock {
                    result.cpu = max(result.cpu, cpu)
                    if ms > result.worst {
                        result.worst = ms
                        result.worstAt = Double(t0.uptimeNanoseconds &- began.uptimeNanoseconds) / 1e9
                    }
                    if ms > 20 { stalls.append(ms) }
                    if ms > 16.7 { result.over16 += 1; result.hitch += ms - 16.7 }
                    if ms > 50 { result.over50 += 1; result.blocked += ms }
                    if ms > 100 { result.over100 += 1 }
                    if ms > 250 { result.over250 += 1 }
                }
                usleep(2000)
            }
        }
        t.qualityOfService = .userInteractive
        t.start()
    }

    /// Milliseconds a thread has computed so far.
    private static func cpu(_ thread: thread_act_t) -> Double {
        var info = thread_basic_info()
        var count = mach_msg_type_number_t(MemoryLayout<thread_basic_info>.size / MemoryLayout<integer_t>.size)
        let ok = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { thread_info(thread, thread_flavor_t(THREAD_BASIC_INFO), $0, &count) }
        }
        guard ok == KERN_SUCCESS else { return 0 }
        return Double(info.user_time.seconds + info.system_time.seconds) * 1000
            + Double(info.user_time.microseconds + info.system_time.microseconds) / 1000
    }

    /// The numbers since the last call.
    func take() -> Result {
        lock.withLock { let r = result; result = Result(); began = .now(); return r }
    }
    /// The longest stall of a part, without resetting the whole.
    func mark() -> Int { lock.withLock { stalls.count } }
    func worst(since mark: Int) -> Double { lock.withLock { stalls.dropFirst(mark).max() ?? 0 } }
    func stop() { lock.withLock { running = false } }
}

/// `Scribe Sync --perf DIR` (with SCRIBE_SYNC_HOME pointing to an empty folder): a library of
/// realistic size, then what users do all day – with the longest main-thread stall of each.
@MainActor
enum PerfTest {
    static var requestedDirectory: URL? {
        guard let i = CommandLine.arguments.firstIndex(of: "--perf"), i + 1 < CommandLine.arguments.count else { return nil }
        return URL(fileURLWithPath: CommandLine.arguments[i + 1], isDirectory: true)
    }

    /// In the test: says when one piece of work on the main thread took longer than a frame.
    static func timed<T>(_ name: String, _ body: () -> T) -> T {
        guard requested else { return body() }
        let t0 = DispatchTime.now()
        defer {
            let ms = Double(DispatchTime.now().uptimeNanoseconds - t0.uptimeNanoseconds) / 1e6
            if ms > 16 { print("     \(name): \(Int(ms)) ms") }
        }
        return body()
    }
    private static let requested = requestedDirectory != nil

    static func run(into dir: URL) async {
        setvbuf(stdout, nil, _IONBF, 0)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let model = AppModel.shared
        makeLibrary(model.store)
        model.reloadNotebooks()
        model.sidebar = .all
        model.selectedNotebookID = "perf-000"
        await pause(2)
        guard let main = NSApp.windows.first(where: { ($0.identifier?.rawValue ?? "").hasPrefix("main") }) else {
            print("no main window"); exit(1)
        }
        let screen = (NSScreen.main ?? NSScreen.screens[0]).visibleFrame
        main.setFrame(screen.insetBy(dx: 8, dy: 8), display: true)
        main.makeKeyAndOrderFront(nil)
        await pause(3)
        print("perf library: \(model.notebooks.count) notebooks, \(model.notebooks.reduce(0) { $0 + $1.pages.count }) pages")

        /// How fast this machine is at the moment: about 20 ms on an idle M1.
        func speed(_ when: String) {
            let t0 = DispatchTime.now()
            var x: UInt64 = 1
            for i in 0..<20_000_000 as Range<UInt64> { x = (x ^ i) &* 1099511628211 }
            print("perf speed \(when): \(Int(Double(DispatchTime.now().uptimeNanoseconds - t0.uptimeNanoseconds) / 1e6)) ms\(x == 0 ? " " : "")")
        }
        speed("at the start")
        if let r = readerScrollView(main) {
            print("perf reader: \(r.convert(r.bounds, to: nil)) in \(main.frame.size), insets \(r.contentInsets.top), layout \(main.contentLayoutRect)")
        }
        // a launch of its own: the first visit of each section, under the sampler and far enough apart to tell
        // what belongs to which
        if CommandLine.arguments.contains("--first-visits") {
            let warmUp = sampler("warm-up", 1, dir)
            while warmUp.isRunning { await pause(0.2) }
            let watch = HangWatch()
            for (name, s) in [("tasks", SidebarItem.tasks), ("learning", .learning), ("reading", .readingList), ("kindle", .kindleLibrary)] {
                let p = sampler("visit-" + name, 5, dir)
                await pause(2.5)
                _ = watch.take()
                model.sidebar = s
                await pause(2)
                let r = watch.take()
                print("perf first visit of \(name): worst \(Int(r.worst)) ms (computing \(Int(r.cpu)) ms) at \(String(format: "%.1f", r.worstAt)) s, blocked \(Int(r.blocked)) ms")
                while p.isRunning { await pause(0.2) }
            }
            exit(0)
        }
        if CommandLine.arguments.contains("--text-probe") { await textProbe(main); exit(0) }
        // a launch of its own: scrolling through notebooks never shown before, full of corrections
        if CommandLine.arguments.contains("--first-scroll") {
            await firstScroll(model, main, dir)
        }
        // the first clicks after the start, under the sampler
        let warmUp = sampler("warm-up", 1, dir)   // its own first start takes many seconds
        while warmUp.isRunning { await pause(0.2) }
        let first = sampler("first", 6, dir)
        await pause(2.5)   // it takes a while to attach
        for i in 100..<106 { model.selectedNotebookID = id(i); await pause(0.35) }
        while first.isRunning { await pause(0.2) }

        let watch = HangWatch()
        var limitBroken = false
        // The virtual machines in CI vary by a factor of three in what a stall lasts – over a limit it is only
        // printed. The build fails when the main thread computes for longer than half a second in one go
        // (1.5.2: up to 9500 ms) or stands still for three seconds, whatever the reason.
        var failed = false
        func measure(_ name: String, limit: Double, _ body: () async -> Void) async {
            await pause(0.6)
            _ = watch.take()
            await body()
            let r = watch.take()
            let ok = r.worst <= limit
            if !ok { limitBroken = true }
            if r.cpu > 500 || r.worst > 3000 { failed = true }
            print("perf \(name): worst \(Int(r.worst)) ms (computing \(Int(r.cpu)) ms) at \(String(format: "%.1f", r.worstAt)) s, >50 ms \(r.over50)x, >100 ms \(r.over100)x, >250 ms \(r.over250)x, blocked \(Int(r.blocked)) ms\(ok ? "" : "  OVER LIMIT \(Int(limit)) ms")\(r.cpu > 500 || r.worst > 3000 ? "  FAILED" : "")")
        }

        /// One part of a measurement, printed when it alone was noticeable.
        func step(_ name: String, _ body: () async -> Void) async {
            let mark = watch.mark()
            await body()
            let worst = watch.worst(since: mark)
            if worst > 50 { print("     \(name): \(Int(worst)) ms") }
        }

        /// Fast is not enough: the pages must be there, where they belong.
        func check(_ name: String) {
            if let p = (readerScrollView(main) as? ReaderScrollView)?.problem { print("perf \(name): LAYOUT \(p)"); limitBroken = true; failed = true }
        }

        await measure("idle", limit: 100) { await pause(2) }
        await measure("open-short", limit: 150) {
            for i in 1...20 { model.selectedNotebookID = id(i); await pause(0.35); check("open-short \(i)") }
        }
        await measure("open-long", limit: 200) {
            for n in ["perf-long-0", "perf-003", "perf-long-1", "perf-004", "perf-long-2"] { model.selectedNotebookID = n; await pause(1.6); check("open-long") }
        }
        await measure("open-long-again", limit: 200) {
            for n in ["perf-long-0", "perf-003", "perf-long-1"] { model.selectedNotebookID = n; await pause(1.2) }
        }
        await measure("switch-fast", limit: 200) {
            for i in 0..<40 { model.selectedNotebookID = id((i * 7) % 110); await pause(0.06) }
            await pause(0.6)
        }
        check("switch-fast")
        // the first visit builds each view, after that it has to be quick
        for name in ["sidebar", "sidebar-again"] {
          await measure(name, limit: 250) {
            for s in [SidebarItem.recent, .tasks, .review, .learning, .all, .kindleLibrary, .readingList, .folder("Arbeit"), .all] {
                await step("\(s)") { model.sidebar = s; await pause(0.4) }
            }
          }
        }
        model.selectedNotebookID = "perf-long-0"
        await pause(2.5)
        await measure("scroll-long", limit: 100) { await scroll(main, steps: 260, by: 90) }
        check("scroll-long")
        await measure("scroll-fast", limit: 150) { await scroll(main, steps: 160, by: 700) }
        // while a sync runs: progress, log lines and the text being read keep arriving – for the very
        // notebook on the screen: some pages read, one being read, the others waiting
        func reading(_ on: Bool) {
            guard var nb = model.notebook("perf-long-0") else { return }
            for i in 1..<nb.pages.count {
                nb.pages[i].status = on && i < 40 ? .pending : .recognized
                if on, i > 1, i < 40 { nb.pages[i].ocrText = nil } else if nb.pages[i].ocrText == nil { nb.pages[i].ocrText = "Text" }
            }
            model.receive(nb)
        }
        for name in ["", "-again"] {
            model.selectedNotebookID = "perf-001"
            await pause(0.5)
            model.selectedNotebookID = "perf-long-0"
            reading(true)
            await pause(1)
            let p = sampler("reading" + name, 12, dir)
            await pause(2.5)
            await measure("reading-in-sight" + name, limit: 100) {
                for n in 1...15 {
                    model.publishPreview("perf-long-0", 1, String(repeating: "Text der gerade gelesen wird\n", count: n))
                    await pause(0.2)
                }
            }
            check("reading-in-sight" + name)
            await measure("scroll-during-sync" + name, limit: 100) {
                let noise = Task { @MainActor in
                    var n = 0
                    while !Task.isCancelled {
                        model.publishPreview("perf-long-0", 1, String(repeating: "Text der gerade gelesen wird\n", count: 15 + n % 20))
                        model.log.log(.sync, "Lauf \(n)")
                        n += 1
                        await pause(0.1)
                    }
                }
                await scroll(main, steps: 200, by: 90)
                noise.cancel()
            }
            check("scroll-during-sync" + name)
            while p.isRunning { await pause(0.2) }
            model.live.value = nil
            reading(false)
            await pause(0.5)
        }
        check("scroll-fast")
        await measure("jump", limit: 200) {
            for p in [120, 3, 77, 149, 0] { model.scrollTarget = p; await pause(0.7); check("jump \(p)") }
        }
        let opening = sampler("first-inspector", 6, dir)
        await pause(2.5)
        await measure("inspector", limit: 250) {
            for i in 0..<6 { await step(i % 2 == 0 ? "show" : "hide") { model.showInspector.toggle(); await pause(0.5) }; check("inspector") }
        }
        while opening.isRunning { await pause(0.2) }
        await measure("resize", limit: 250) {
            for i in 0..<24 {
                let w = screen.width - CGFloat(i % 12) * 22
                main.setFrame(NSRect(x: screen.minX, y: screen.minY, width: w, height: screen.height - 20), display: true)
                await pause(0.05)
            }
            await pause(0.5)
        }
        check("resize")
        speed("in the middle")
        await measure("search", limit: 200) {
            for q in ["P", "Ps", "Psa", "Psalm", "Psalm 11", ""] { model.search = q; await pause(0.25) }
        }
        await measure("reload+learning", limit: 150) {
            model.reloadNotebooks(); model.refreshLearning(); await pause(4)
        }
        watch.stop()

        // the same again under the sampler: where the time goes
        for (name, body) in [
            ("open", { () async in for n in ["perf-long-0", "perf-005", "perf-long-1", "perf-006", "perf-long-2"] { model.selectedNotebookID = n; await pause(1.5) } }),
            ("switch", { () async in for i in 0..<60 { model.selectedNotebookID = id((i * 11) % 110); await pause(0.1) } }),
            ("scroll", { () async in model.selectedNotebookID = "perf-long-1"; await pause(1.5); await scroll(main, steps: 300, by: 160) }),
            ("sidebar", { () async in for s in [SidebarItem.tasks, .all, .kindleLibrary, .all, .learning, .all, .readingList, .tasks, .all] { model.sidebar = s; await pause(0.6) } }),
            ("inspector", { () async in for _ in 0..<8 { model.showInspector.toggle(); await pause(0.6) } }),
        ] as [(String, () async -> Void)] {
            let p = sampler(name, 6, dir)
            await pause(0.5)
            await body()
            while p.isRunning { await pause(0.2) }
        }
        speed("at the end")
        print("perf done, limits \(limitBroken ? "broken" : "kept")")
        exit(failed && CommandLine.arguments.contains("--enforce") ? 4 : 0)
    }

    /// Why text takes more lines in a window than measured outside of one.
    private static func textProbe(_ main: NSWindow) async {
        print("probe screen scale \(main.backingScaleFactor)")
        let md = "# 3.4.26 Psalm 115\n- Gnade Budget lesen Kinder Weg Hoffnung heute Abend\n- [ ] Vertrauen gemeinsam Antwort Predigt Geduld\nGottes Wort Weg Gnade Hirte Gemeinde Frage Termin Anna Budget Vertrauen wichtig heute morgen (Joh 10,11-14).\n- hören Freude Ruhe Lied[?]"
        guard case .text(let blocks)? = PageTextStyle.parts(md).first else { return }
        let text = PageTextStyle.attributed(blocks)
        func lines(_ m: NSLayoutManager, _ c: NSTextContainer) -> [String] {
            m.ensureLayout(for: c)
            var out: [String] = []
            m.enumerateLineFragments(forGlyphRange: m.glyphRange(for: c)) { rect, used, _, glyphs, _ in
                let chars = m.characterRange(forGlyphRange: glyphs, actualGlyphRange: nil)
                out.append("\(String(format: "%.2f/%.2f/%.1f", used.width, rect.width, rect.height)) \((m.textStorage!.string as NSString).substring(with: chars).replacingOccurrences(of: "\n", with: "|"))")
            }
            return out
        }
        func show(_ name: String, _ v: PageText.TextView) {
            guard let m = v.layoutManager, let c = v.textContainer else { print("probe \(name): no layout manager"); return }
            print("probe \(name): height \(v.height(for: v.probeWidth)), container \(c.size.width) padding \(c.lineFragmentPadding), frame \(v.frame.size), manager \(type(of: m)), tracks \(c.widthTracksTextView), screen fonts \(m.responds(to: NSSelectorFromString("usesScreenFonts")) ? "\(m.value(forKey: "usesScreenFonts") ?? "-")" : "gone")")
            for l in lines(m, c) { print("     \(l)") }
        }
        for width in [240, 391] as [CGFloat] {
            let storage = NSTextStorage(attributedString: text), m = NSLayoutManager(), c = NSTextContainer(size: NSSize(width: width, height: .greatestFiniteMagnitude))
            c.lineFragmentPadding = 0
            m.addTextContainer(c); storage.addLayoutManager(m)
            print("probe \(width) background"); for l in lines(m, c) { print("     \(l)") }
            for plain in [false, true] {
                let v = PageText.TextView.make()
                v.probeWidth = width
                if plain, let m = v.layoutManager, m.responds(to: NSSelectorFromString("setUsesScreenFonts:")) { m.setValue(false, forKey: "usesScreenFonts") }
                v.show(text)
                let tag = "\(width)\(plain ? " no screen fonts" : "")"
                show("\(tag) alone", v)
                v.frame = NSRect(x: 0, y: 0, width: width, height: v.height(for: width))
                v.forget(); show("\(tag) framed", v)
                main.contentView?.addSubview(v)
                v.forget(); show("\(tag) in window", v)
                await pause(0.3)
                v.forget(); show("\(tag) drawn", v)
                v.mark([NSRange(location: 20, length: 5)])
                v.forget(); show("\(tag) marked", v)
                v.removeFromSuperview()
            }
        }
    }

    /// Notebooks as they are after a while of use: corrected pages, learned words, sketches, unknown words. Each is
    /// opened for the first time and scrolled to its end right away, then up and down once more – both must be
    /// equally smooth.
    private static func firstScroll(_ model: AppModel, _ main: NSWindow, _ dir: URL) async -> Never {
        model.refreshLearning()
        for _ in 0..<100 where model.learning.vocabulary.isEmpty { await pause(0.2) }
        print("perf learned: \(model.learning.rules.count) rules, \(model.learning.vocabulary.count) words")
        let warmUp = sampler("warm-up", 1, dir)
        while warmUp.isRunning { await pause(0.2) }
        let watch = HangWatch()
        func report(_ name: String, _ seconds: Double, _ corrections: Int) {
            let r = watch.take()
            print("perf \(name): worst \(Int(r.worst)) ms (computing \(Int(r.cpu)) ms) at \(String(format: "%.1f", r.worstAt)) s, >16 ms \(r.over16)x, >50 ms \(r.over50)x, >100 ms \(r.over100)x, "
                  + "hitches \(Int(r.hitch / max(0.1, seconds))) ms per second, \(corrections) heights corrected in sight")
        }
        for n in 0..<5 {
            // the last round under the sampler: where the time goes
            let inspector = n == 2 || n == 3, sampled = n == 4, pointer = n % 2 == 1 || sampled
            if model.showInspector != inspector { model.showInspector = inspector; await pause(1.5) }
            model.selectedNotebookID = "perf-000"
            await pause(1)
            let p = sampled ? sampler("first-scroll-\(n)", 6, dir) : nil
            if sampled { await pause(2.5) }
            model.selectedNotebookID = "perf-fresh-\(n)"
            await pause(0.5)
            guard let view = readerScrollView(main) as? ReaderScrollView else { print("no reader"); exit(1) }
            // the pointer rests on the text while scrolling: some rounds with it, some without
            let frame = main.convertToScreen(view.convert(view.bounds, to: nil))
            let top = NSScreen.screens[0].frame.maxY
            CGWarpMouseCursorPosition(pointer ? CGPoint(x: frame.midX, y: top - frame.midY) : CGPoint(x: 2, y: top - 2))
            await pause(0.1)
            for (name, down) in [("first way down", true), ("up again", false), ("down again", true)] {
                _ = watch.take(); view.corrections = 0
                let t0 = Date()
                await glide(view, down: down)
                report("\(n)\(inspector ? " with original" : "")\(pointer ? " under the pointer" : "")\(sampled ? " (sampled)" : ""), \(name)", Date().timeIntervalSince(t0), view.corrections)
                await pause(0.3)
            }
            if let bad = view.problem { print("perf \(n): LAYOUT \(bad)") }
            while p?.isRunning == true { await pause(0.2) }
        }
        exit(0)
    }

    /// One way to the end or the start, as fast as a good flick on the trackpad.
    private static func glide(_ view: ReaderScrollView, down: Bool) async {
        for _ in 0..<2000 {
            let clip = view.contentView
            let maxY = max(0, (view.documentView?.frame.height ?? 0) - clip.bounds.height)
            let y = min(max(0, clip.bounds.origin.y + (down ? 40 : -40)), maxY)
            if y == clip.bounds.origin.y { break }
            UserActivity.shared.note()
            clip.scroll(to: NSPoint(x: clip.bounds.origin.x, y: y))
            view.reflectScrolledClipView(clip)
            try? await Task.sleep(for: .milliseconds(8))
        }
    }

    private static func sampler(_ name: String, _ seconds: Int, _ dir: URL) -> Process {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/sample")
        p.arguments = [String(ProcessInfo.processInfo.processIdentifier), "\(seconds)", "1", "-mayDie",
                       "-file", dir.appendingPathComponent("sample-\(name).txt").path]
        p.standardOutput = FileHandle.nullDevice; p.standardError = FileHandle.nullDevice
        try? p.run()
        return p
    }

    private static func id(_ i: Int) -> String { String(format: "perf-%03d", i) }

    private static func pause(_ s: Double) async { try? await Task.sleep(for: .seconds(s)) }

    /// Scrolls the reader like a trackpad would: small steps, one per frame, down and back up.
    private static func scroll(_ window: NSWindow, steps: Int, by dy: CGFloat) async {
        guard let view = readerScrollView(window) else { print("   no reader scroll view"); return }
        var dir: CGFloat = 1
        for _ in 0..<steps {
            let clip = view.contentView
            let maxY = max(0, (view.documentView?.frame.height ?? 0) - clip.bounds.height)
            var y = clip.bounds.origin.y + dy * dir
            if y >= maxY { y = maxY; dir = -1 } else if y <= 0 { y = 0; dir = 1 }
            UserActivity.shared.note()   // what a trackpad would do
            clip.scroll(to: NSPoint(x: clip.bounds.origin.x, y: y))
            view.reflectScrolledClipView(clip)
            try? await Task.sleep(for: .milliseconds(12))
        }
    }

    /// The tallest document in the window that is not a list.
    private static func readerScrollView(_ window: NSWindow) -> NSScrollView? {
        var found: [NSScrollView] = []
        func walk(_ v: NSView) {
            if let s = v as? NSScrollView, !(s.documentView is NSTableView), s.frame.width > 300 { found.append(s) }
            v.subviews.forEach(walk)
        }
        if let c = window.contentView { walk(c) }
        return found.max { ($0.documentView?.frame.height ?? 0) < ($1.documentView?.frame.height ?? 0) }
    }

    // MARK: library

    private static func makeLibrary(_ store: LibraryStore) {
        let words = ["Gottes", "Wort", "Weg", "Gnade", "Hirte", "Gemeinde", "Frage", "Termin", "Anna", "Müller", "Budget", "Vertrauen", "Kubernetis",
                     "Projetkplan", "wichtig", "heute", "morgen", "gemeinsam", "lesen", "hören", "Antwort", "Leben", "Hoffnung", "Schwarzeneger",
                     "Angebot", "prüfen", "Lied", "Predigt", "Beispiel", "Geduld", "Freude", "Arbeit", "Ruhe", "Kinder", "Abend", "Brot"]
        let refs = ["Psalm 115,1-18", "Joh 10,11-14", "Röm 8,28", "1. Kor 13", "Ps 23,1", "Mt 5,3"]
        var seed: UInt64 = 42
        func next(_ n: Int) -> Int { seed = seed &* 6364136223846793005 &+ 1442695040888963407; return Int((seed >> 33) % UInt64(n)) }
        func sentence(_ n: Int) -> String { (0..<n).map { _ in words[next(words.count)] }.joined(separator: " ") }
        func text(_ p: Int) -> String {
            var l = ["# \(1 + next(28)).\(1 + next(12)).26 \(refs[next(refs.count)])"]
            for i in 0..<(10 + next(10)) {
                switch next(9) {
                case 0: l += ["", "## \(sentence(3))"]
                case 1: l.append("- [ ] \(sentence(5))")
                case 2: l += ["", "\(sentence(14)) **\(sentence(2))** (\(refs[next(refs.count)]))."]
                case 3: l.append("> \(sentence(9))")
                default: l.append("- \(sentence(4 + next(8)))\(i % 7 == 0 ? "[?]" : "")")
                }
            }
            return l.joined(separator: "\n")
        }
        let png = SelfTest.syntheticPage(lines: ["Psalm 115", "- Gottes Wort", "- und so weiter"], sketch: true)
        let first = (try? store.writeImage(png, notebookID: "perf-shared", name: "page.png")) ?? ""
        func notebook(_ id: String, _ pages: Int, _ i: Int) {
            var nb = NotebookRecord(id: id, title: "\(sentence(2)) \(i)", folderPath: i % 3 == 0 ? ["Arbeit"] : i % 3 == 1 ? ["Privat"] : [],
                                    modificationTime: "1", status: .done, syncedAt: Date().addingTimeInterval(-Double(i) * 7200),
                                    noteID: "x-coredata://perf/\(i)")
            for p in 0..<pages {
                let name = String(format: "page-%04d.png", p + 1)
                let rel = LibraryStore.safeID(id) + "/" + name
                let url = store.url(for: rel)
                try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                try? FileManager.default.copyItem(at: store.url(for: first), to: url)
                let t = text(p)
                // every eighth page corrected by hand: something to learn from
                let fixed = p % 8 == 0 ? t.replacingOccurrences(of: "Schwarzeneger", with: "Schwarzenegger").replacingOccurrences(of: "Projetkplan", with: "Projektplan") : nil
                nb.pages.append(PageRecord(index: p, imageHash: "\(id)-\(p)", imageFile: rel, ocrText: t, userText: fixed == t ? nil : fixed,
                                           status: .recognized, model: "Qwen 3.5 · 9B", recognizedAt: Date().addingTimeInterval(-Double(i) * 7200)))
            }
            try? store.save(nb)
        }
        for i in 0..<110 { notebook(self.id(i), 1 + next(9), i) }
        for i in 0..<3 { notebook("perf-long-\(i)", 150, 200 + i) }
        guard CommandLine.arguments.contains("--first-scroll") else { return }
        // misread the way a model does: one letter off
        func misread(_ w: String) -> String {
            let from = Array("eanuirstlo"), to = Array("couvtnfhia")
            var c = Array(w)
            for k in 1..<max(2, c.count) where k < c.count { if let j = from.firstIndex(of: c[k]) { c[k] = to[j]; break } }
            return String(c)
        }
        for n in 0..<5 {
            var nb = NotebookRecord(id: "perf-fresh-\(n)", title: "Korrigiert \(n)", folderPath: ["Arbeit"], modificationTime: "1", status: .done,
                                    syncedAt: Date().addingTimeInterval(-Double(n) * 60), noteID: "x-coredata://perf/f\(n)")
            for p in 0..<14 {
                let rel = "perf-fresh-\(n)/page-\(p).png"
                let url = store.url(for: rel)
                try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                try? png.write(to: url)
                var lines = text(p).components(separatedBy: "\n")
                var figures: [Figure] = []
                if p % 3 == 1 {
                    figures = [Figure(id: 1, box: NormRect(x0: 0.2, y0: 0.4, x1: 0.8, y1: 0.7), imageFile: rel)]
                    lines.insert("[[Grafik 1]]", at: lines.count / 2)
                }
                let right = lines.joined(separator: "\n")
                var read = right, edits: [CorrectionEdit] = []
                for k in 0..<6 {
                    let w = words[next(words.count)], m = misread(w)
                    guard m != w, read.contains(" \(w) ") else { continue }
                    read = read.replacingOccurrences(of: " \(w) ", with: " \(m) ")
                    if k < 4 { edits.append(CorrectionEdit(from: m, to: w, line: "\(m) und mehr")) }
                }
                // some of it corrected, some left as it was read
                var mine = read
                for e in edits { mine = mine.replacingOccurrences(of: " \(e.from) ", with: " \(e.to) ") }
                var page = PageRecord(index: p, imageHash: "fresh-\(n)-\(p)", imageFile: rel, ocrText: read, userText: mine, figures: figures,
                                      status: .recognized, model: "Qwen 3.5 · 9B", recognizedAt: Date().addingTimeInterval(-7200))
                page.edits = edits
                page.correctedAt = Date().addingTimeInterval(-3600)
                if p % 2 == 0 { page.autoFixes = [AutoFix(from: "Kubernetis", to: "Kubernetes")] }
                nb.pages.append(page)
            }
            try? store.save(nb)
        }
    }
}
