import Foundation
import Testing
@testable import KSSCore

private func sample(_ raw: String, _ final: String, edited: Bool = true, daysAgo: Double = 1,
                    fixes: [AutoFix] = [], now: Date) -> LearningSample {
    LearningSample(raw: raw, final: final, edited: edited, date: now.addingTimeInterval(-daysAgo * 86_400),
                   autoFixes: fixes, source: "Test")
}

@Suite struct LearningTests {
    let now = Date(timeIntervalSince1970: 1_790_000_000)

    @Test func wordCorrectionsBecomeRules() {
        let subs = Learning.substitutions(from: "Termin mit Muller, danach Anan anrufen.",
                                          to: "Termin mit Müller, danach Anna anrufen.")
        #expect(subs.map { "\($0.from)>\($0.to)" } == ["Muller>Müller", "Anan>Anna"])
        #expect(subs.first?.context == "Termin mit Müller, danach Anna anrufen.")
    }

    @Test func editsThatAreNoMisreadingAreIgnored() {
        // punctuation, times, rewritten sentences, uncertainty marks and ticked boxes teach nothing
        #expect(Learning.substitutions(from: "Danach schicken", to: "Danach schicken.").isEmpty)
        #expect(Learning.substitutions(from: "Treffen 14:00", to: "Treffen 15:30").isEmpty)
        #expect(Learning.substitutions(from: "Morgen kommt Besuch", to: "Morgen fahren wir weg").isEmpty)
        #expect(Learning.substitutions(from: "Mit Rosi[?] reden", to: "Mit Rosi reden").isEmpty)
        #expect(Learning.substitutions(from: "- [ ] Milch", to: "- [x] Milch").isEmpty)
        #expect(Learning.substitutions(from: "**Wichtig** ist das", to: "Wichtig ist das").isEmpty)
    }

    @Test func splitAndAbbreviation() {
        #expect(Learning.substitutions(from: "nach Ober bayern", to: "nach Oberbayern").map(\.from) == ["Ober bayern"])
        #expect(Learning.substitutions(from: "Brot u. Milch", to: "Brot und Milch").map { "\($0.from)>\($0.to)" } == ["u.>und"])
    }

    @Test func ruleNeedsTwoCorrectionsAndNoCounterEvidence() {
        let once = LearningProfile.build(samples: [sample("Muller kommt", "Müller kommt", now: now)],
                                         overrides: .init(), now: now)
        #expect(once.rules.first?.state == .learning)
        #expect(once.apply("Muller kommt").fixes.isEmpty)
        #expect(once.promptHints().contains("„Muller“ ist „Müller“"), "seen once: already a hint for the model")

        let twice = LearningProfile.build(samples: [
            sample("Muller kommt", "Müller kommt", now: now),
            sample("Anruf Muller", "Anruf Müller", now: now),
        ], overrides: .init(), now: now)
        #expect(twice.rules.first?.state == .active)
        let applied = twice.apply("Muller und Mullers Hund. Muller!")
        #expect(applied.text == "Müller und Mullers Hund. Müller!")
        #expect(applied.fixes == [AutoFix(from: "Muller", to: "Müller", count: 2)])

        // the same reading was kept elsewhere on corrected pages: not sure enough
        let mixed = LearningProfile.build(samples: [
            sample("Muller kommt", "Müller kommt", now: now),
            sample("Anruf Muller", "Anruf Müller", now: now),
            sample("Herr Muller aus Bern", "Herr Muller aus Bern.", now: now),
        ], overrides: .init(), now: now)
        #expect(mixed.rules.first { $0.from == "Muller" }?.state == .learning)
    }

    @Test func pagesTheUserNeverEditedAreNoEvidence() {
        let p = LearningProfile.build(samples: [
            sample("Muller kommt", "Müller kommt", now: now),
            sample("Anruf Muller", "Anruf Müller", now: now),
            sample("Muller", "Muller", edited: false, now: now),
        ], overrides: .init(), now: now)
        #expect(p.rules.first?.state == .active)
    }

    @Test func userOverridesWin() {
        var o = LearningOverrides()
        let samples = [sample("Muller kommt", "Müller kommt", now: now), sample("Anruf Muller", "Anruf Müller", now: now)]
        o.disabled = [LearnedRule.id("Muller", "Müller")]
        #expect(LearningProfile.build(samples: samples, overrides: o, now: now).apply("Muller").fixes.isEmpty)

        o = LearningOverrides()
        o.manualRules = [.init(from: "KS", to: "Kindle Scribe")]
        o.forced = [LearnedRule.id("Muller", "Müller")]
        let p = LearningProfile.build(samples: [samples[0]], overrides: o, now: now)
        #expect(p.apply("KS von Muller").text == "Kindle Scribe von Müller")

        o.learn = false
        let off = LearningProfile.build(samples: samples, overrides: o, now: now)
        #expect(off.rules.map(\.from) == ["KS"], "learning off: only hand-made rules")
    }

    @Test func caseOnlyRuleDoesNotCountCorrectWords() {
        #expect(Learning.replaceWord(in: "Anna und anna", "anna", with: "Anna") == ("Anna und Anna", 1))
    }

    @Test func correctionAfterStartOverCountsEvenOnAnOldPage() {
        var o = LearningOverrides()
        o.since = now.addingTimeInterval(-86_400)
        var s = sample("Muller kommt", "Müller kommt", daysAgo: 20, now: now)
        #expect(LearningProfile.build(samples: [s], overrides: o, now: now).rules.isEmpty)
        s.correctedAt = now
        #expect(LearningProfile.build(samples: [s], overrides: o, now: now).rules.count == 1)
    }

    @Test func capitalizedAtSentenceStart() {
        #expect(Learning.replaceWord(in: "Dei Sonne. Und dei Wolken", "dei", with: "die").0 == "Die Sonne. Und die Wolken")
        #expect(Learning.replaceWord(in: "Treffen [[Grafik 1]]", "Grafik", with: "Grafiken").1 == 0)
    }

    @Test func vocabularyFromWhatTheUserHadToType() {
        let p = LearningProfile.build(samples: [
            sample("Call mit Kubanetes Team", "Call mit Kubernetes Team", now: now),
            sample("Notiz", "Notiz\nTermin bei Dr. Schwarzenegger", now: now),
            sample("dei Woche", "die Woche", now: now),
        ], overrides: .init(), now: now)
        let words = Set(p.vocabulary.map(\.word))
        #expect(words.contains("Kubernetes"))
        #expect(!words.contains("die") && !words.contains("Woche"))
        #expect(p.suggestion(for: "Kubernetis") == "Kubernetes")
        #expect(p.suggestion(for: "Kino") == nil)
        #expect(p.promptHints().contains("Kubernetes"))

        var o = LearningOverrides()
        o.hiddenWords = ["Kubernetes"]
        o.words = ["Scribe"]
        let q = LearningProfile.build(samples: [sample("Call mit Kubanetes Team", "Call mit Kubernetes Team", now: now)],
                                      overrides: o, now: now)
        #expect(q.vocabulary.map(\.word) == ["Scribe"])
    }

    @Test func handwritingConfusions() {
        let p = LearningProfile.build(samples: [
            sample("Muller", "Müller", now: now), sample("Burg Muller", "Burg Müller", now: now),
            sample("Sud Tirol", "Süd Tirol", now: now), sample("Garten", "Gorten", now: now),
        ], overrides: .init(), now: now)
        #expect(p.confusions.first.map { "\($0.read)>\($0.meant)" } == "u>ü")
        #expect(p.confusions.first?.count == 3)
        #expect(p.promptHints().contains("„ü“ (nicht „u“)"))
    }

    @Test func stylePreferences() {
        let lists = (1...3).map { _ in sample("Einkauf\n- Milch\n- Brot", "Einkauf\n- [ ] Milch\n- [ ] Brot", now: now) }
        let p = LearningProfile.build(samples: lists, overrides: .init(), now: now)
        #expect(p.styles.first?.change == .line(from: .bullet, to: .check))
        #expect(p.styles.first?.state == .active)
        let out = p.apply("Packen\n- Zelt\n  - Heringe\nfertig")
        #expect(out.text == "Packen\n- [ ] Zelt\n  - [ ] Heringe\nfertig")
        #expect(out.fixes == [AutoFix(from: "bullet", to: "check", kind: .style, count: 2)])

        let bold = (1...3).map { _ in sample("Das ist **wichtig** hier", "Das ist wichtig hier", now: now) }
        let b = LearningProfile.build(samples: bold, overrides: .init(), now: now)
        #expect(b.apply("Nur **so** und **so**").text == "Nur so und so")

        // ticking a task or writing plain text as a heading is never a style to repeat
        let ticks = (1...4).map { _ in sample("- [ ] Milch", "- [x] Milch", now: now) }
        #expect(LearningProfile.build(samples: ticks, overrides: .init(), now: now).styles.isEmpty)
        let heads = (1...4).map { _ in sample("Titel\nText", "# Titel\nText", now: now) }
        #expect(LearningProfile.build(samples: heads, overrides: .init(), now: now).styles.isEmpty)
    }

    @Test func statistics() {
        let p = LearningProfile.build(samples: [
            sample("Muller kommt heute", "Müller kommt heute", daysAgo: 2, now: now),
            sample("eins zwei drei vier", "eins zwei drei vier", edited: false, daysAgo: 3,
                   fixes: [AutoFix(from: "a", to: "b", count: 2)], now: now),
            sample("Anan ruft an", "Anna ruft an", daysAgo: 40, now: now),
        ], overrides: .init(), now: now)
        #expect(p.totals.pages == 3 && p.totals.correctedPages == 2)
        #expect(p.totals.manualEdits == 2 && p.totals.autoFixes == 2)
        #expect(p.totals.words == 10)
        #expect(abs((p.totals.recentEditRate ?? 0) - 100.0 / 7) < 0.01)
        #expect(abs((p.totals.earlierEditRate ?? 0) - 100.0 / 3) < 0.01)
        #expect(p.weeks.reduce(0) { $0 + $1.pages } == 3)
    }

    @Test func automaticFixesAreNotCountedAsTheUsersWork() {
        let s = LearningSample(raw: "Muller und Anan", shown: "Müller und Anan", final: "Müller und Anna", edited: true,
                               date: now, autoFixes: [AutoFix(from: "Muller", to: "Müller")])
        let p = LearningProfile.build(samples: [s], overrides: .init(), now: now)
        #expect(p.totals.manualEdits == 1 && p.totals.autoFixes == 1)
        #expect(p.rules.contains { $0.from == "Muller" }, "the rule still learns from the raw reading")
    }

    @Test func similarityAndDistance() {
        #expect(Learning.similarity("Muller", "Müller") > 0.5)
        #expect(Learning.editDistance("Muller", "Müller") == 1)
        #expect(Learning.editDistance("abc", "xyzabc", limit: 2) == 3)
        #expect(Learning.editDistance("", "ab") == 2)
    }

    @Test func exportImportAndStartOver() {
        let samples = [sample("Muller kommt", "Müller kommt", daysAgo: 5, now: now),
                       sample("Anruf Muller bei Kubanetes", "Anruf Müller bei Kubernetes", daysAgo: 1, now: now)]
        let p = LearningProfile.build(samples: samples, overrides: .init(), now: now)
        let exported = LearningOverrides.exported(from: p)
        #expect(exported.manualRules == [.init(from: "Muller", to: "Müller")])
        #expect(exported.words.contains("Kubernetes"))
        var other = LearningOverrides()
        other.merge(exported)
        other.merge(exported)
        #expect(other.manualRules.count == 1)
        #expect(LearningProfile.build(samples: [], overrides: other, now: now).apply("Muller").text == "Müller")

        var fresh = LearningOverrides()
        fresh.since = now.addingTimeInterval(-3 * 86_400)
        let q = LearningProfile.build(samples: samples, overrides: fresh, now: now)
        #expect(q.rules.first { $0.from == "Muller" }?.count == 1, "only the correction after the restart counts")
    }

    @Test func overridesSurviveMissingFields() throws {
        let o = try JSONDecoder().decode(LearningOverrides.self, from: Data(#"{"autoApply":false}"#.utf8))
        #expect(o.autoApply == false && o.learn && o.hintModel)
    }
}

@Suite struct LearningEngineTests {
    @Test func learnedCorrectionIsAppliedAndCanBeUndone() async throws {
        let h = try Harness()
        let learning = LearningStore(root: h.dir)
        for (id, text) in [("a", "Treffen mit Muller"), ("b", "Muller anrufen"), ("c", "Brief an Muller")] {
            h.recognizer.outputs[id] = "<text>\(text)</text><grafiken>[]</grafiken>"
        }
        h.source.set("a", .init(title: "A", folder: [], mtime: 1, pages: [page("a")]))
        h.source.set("b", .init(title: "B", folder: [], mtime: 1, pages: [page("b")]))
        let engine = h.engine(learning: learning)
        _ = try await engine.run()
        try await engine.saveCorrection(notebookID: "a", pageIndex: 0, text: "Treffen mit Müller")
        try await engine.saveCorrection(notebookID: "b", pageIndex: 0, text: "Müller anrufen")

        // a new page: the model gets the hints, and its reading is fixed right away
        h.source.set("c", .init(title: "C", folder: [], mtime: 1, pages: [page("c")]))
        _ = try await engine.run()
        #expect(h.recognizer.contexts.last?.personalHints.contains("„Muller“ ist „Müller“") == true)
        let c = try #require(h.store.notebook("c")?.pages.first)
        #expect(c.text == "Brief an Müller")
        #expect(c.rawText == "Brief an Muller")
        #expect(c.autoFixes == [AutoFix(from: "Muller", to: "Müller")])
        #expect(!c.isCorrected, "a learned fix is not the user's correction")
        #expect(h.notes.notes.values.contains { $0.html.contains("Brief an Müller") })

        // undo: back to the reading, and the page now counts against the rule
        try await engine.revertAutoFix(notebookID: "c", pageIndex: 0, fix: c.autoFixes![0])
        let undone = try #require(h.store.notebook("c")?.pages.first)
        #expect(undone.text == "Brief an Muller" && undone.autoFixes == nil)
        let rule = learning.profile(library: h.store).rules.first { $0.from == "Muller" }
        #expect(rule?.kept == 1 && rule?.count == 2 && rule?.state == .learning)
    }

    @Test func applyToExistingPagesAndEverywhere() async throws {
        let h = try Harness()
        let learning = LearningStore(root: h.dir)
        for (id, text) in [("a", "Anan kommt"), ("b", "mit Anan"), ("c", "Anan und Ben")] {
            h.recognizer.outputs[id] = "<text>\(text)</text><grafiken>[]</grafiken>"
            h.source.set(id, .init(title: id.uppercased(), folder: [], mtime: 1, pages: [page(id)]))
        }
        let engine = h.engine(learning: learning)
        _ = try await engine.run()

        // "correct everywhere" after one edit
        try await engine.saveCorrection(notebookID: "a", pageIndex: 0, text: "Anna kommt")
        let others = await engine.pages(containing: "Anan", except: ("a", 0))
        #expect(others.map(\.notebookID).sorted() == ["b", "c"])
        let n = try await engine.replaceEverywhere([("Anan", "Anna")], except: ("a", 0))
        #expect(n == 2)
        #expect(h.store.notebook("b")?.pages[0].text == "mit Anna")

        // a hand-made rule applied to pages already read; corrected pages stay as they are
        h.recognizer.outputs["d"] = "<text>KS ist da</text><grafiken>[]</grafiken>"
        h.source.set("d", .init(title: "D", folder: [], mtime: 1, pages: [page("d")]))
        _ = try await engine.run()
        try learning.update { $0.manualRules = [.init(from: "KS", to: "Kindle Scribe")] }
        let preview = try await engine.applyLearning(dryRun: true)
        #expect(preview.pages == 1 && h.store.notebook("d")?.pages[0].text == "KS ist da")
        _ = try await engine.applyLearning()
        #expect(h.store.notebook("d")?.pages[0].text == "Kindle Scribe ist da")
        // switching the rule off takes the fix back
        try learning.update { $0.disabled = [LearnedRule.id("KS", "Kindle Scribe")] }
        _ = try await engine.applyLearning()
        let d = try #require(h.store.notebook("d")?.pages[0])
        #expect(d.text == "KS ist da" && d.rawText == nil && d.autoFixes == nil)
    }

    @Test func rereadPageKeepsRawReadingAsMergeBase() async throws {
        let h = try Harness()
        let learning = LearningStore(root: h.dir)
        try learning.update { $0.manualRules = [.init(from: "Muller", to: "Müller")] }
        h.recognizer.outputs["v1"] = "<text>Termin mit Muller</text><grafiken>[]</grafiken>"
        h.recognizer.outputs["v2"] = "<text>Termin mit Muller\n\nDanach Sport</text><grafiken>[]</grafiken>"
        h.source.set("a", .init(title: "Tag", folder: [], mtime: 1, pages: [page("v1")]))
        let engine = h.engine(learning: learning)
        _ = try await engine.run()
        try await engine.saveCorrection(notebookID: "a", pageIndex: 0, text: "Termin mit Müller um 9")
        h.source.mutate("a") { $0.pages = [page("v2")]; $0.mtime = 2 }
        _ = try await engine.run()
        let p = try #require(h.store.notebook("a")?.pages[0])
        #expect(p.text == "Termin mit Müller um 9\n\nDanach Sport")
        #expect(p.rawText == "Termin mit Muller\n\nDanach Sport")
    }
}
