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
        // neither is taking a bullet off a line: it stands on the paper
        let plain = (1...4).map { _ in sample("Titel\n- Text", "Titel\nText", now: now) }
        #expect(LearningProfile.build(samples: plain, overrides: .init(), now: now).styles.isEmpty)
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
        #expect(p.rules.map(\.from) == ["Anan"], "only what the user changed is evidence – not the accepted automatic fix")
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

/// The reported case: the last word corrected, later a new entry after a blank line – the model
/// glued it onto the corrected word, and learning picked the glue up as a "correction".
@Suite struct GluedNewEntryTests {
    @Test(arguments: [
        ("Einkauf\n\nTermin mit Anan# Neuer Eintrag\nBrot holen", "Einkauf\n\nTermin mit Anna.\n\n# Neuer Eintrag\nBrot holen"),
        ("Einkauf\n\nTermin mit AnanNeuer Eintrag\nBrot holen", "Einkauf\n\nTermin mit Anna.\n\nNeuer Eintrag\nBrot holen"),
        ("Einkauf\n\nTermin mit Anan Neuer Eintrag\nBrot holen", "Einkauf\n\nTermin mit Anna.\n\nNeuer Eintrag\nBrot holen"),
        ("Einkauf\n\nTermin mit Anan - Brot holen", "Einkauf\n\nTermin mit Anna.\n\n- Brot holen"),
    ])
    func newEntryStaysSeparateAndTeachesNothingWrong(reading: String, expected: String) async throws {
        let h = try Harness()
        let learning = LearningStore(root: h.dir)
        h.recognizer.outputs["v1"] = "<text>Einkauf\n\nTermin mit Anan</text><grafiken>[]</grafiken>"
        h.recognizer.outputs["v2"] = "<text>\(reading)</text><grafiken>[]</grafiken>"
        h.source.set("a", .init(title: "T", folder: [], mtime: 1, pages: [page("v1")]))
        let engine = h.engine(learning: learning)
        _ = try await engine.run()
        try await engine.saveCorrection(notebookID: "a", pageIndex: 0, text: "Einkauf\n\nTermin mit Anna.")
        h.source.mutate("a") { $0.pages = [page("v2")]; $0.mtime = 2 }
        _ = try await engine.run()
        #expect(h.store.notebook("a")?.pages[0].text == expected)
        #expect(learning.profile(library: h.store).rules.map { "\($0.from)→\($0.to)" } == ["Anan→Anna"])
    }

    @Test func shortLastLineDoesNotLoseTheNewText() async throws {
        let h = try Harness()
        h.recognizer.outputs["v1"] = "<text>Einkauf\n\nOk</text><grafiken>[]</grafiken>"
        h.recognizer.outputs["v2"] = "<text>Einkauf\n\nOkNeuer Eintrag</text><grafiken>[]</grafiken>"
        h.source.set("a", .init(title: "T", folder: [], mtime: 1, pages: [page("v1")]))
        let engine = h.engine()
        _ = try await engine.run()
        try await engine.saveCorrection(notebookID: "a", pageIndex: 0, text: "Einkauf\n\nOK")
        h.source.mutate("a") { $0.pages = [page("v2")]; $0.mtime = 2 }
        _ = try await engine.run()
        #expect(h.store.notebook("a")?.pages[0].text == "Einkauf\n\nOK\n\nNeuer Eintrag")
    }

    @Test func sameLineWrittenOnIsNotSplit() {
        // a word added to the last line, a longer reading, a new sentence on the same line
        #expect(Merge.separateGluedContinuation("Milch kaufen und Brot", earlier: ["Milch kaufen"]) == "Milch kaufen und Brot")
        #expect(Merge.separateGluedContinuation("Termin mit Anna Müller", earlier: ["Termin mit Anna"]) == "Termin mit Anna Müller")
        #expect(Merge.separateGluedContinuation("Einkaufsliste", earlier: ["Einkauf"]) == "Einkaufsliste")
    }

    @Test func glueAndMarkupNeverBecomeRules() {
        #expect(Learning.substitutions(from: "Termin mit Anan#", to: "Termin mit Anna.").isEmpty)
        #expect(Learning.substitutions(from: "mit AnanNeuer Eintrag", to: "mit Anna Neuer Eintrag").map(\.from).isEmpty)
        #expect(Learning.substitutions(from: "das iPhone", to: "das iPad").count == 1, "a capital early in a word is fine")
    }
}

@Suite struct ValidWordTests {
    let now = Date(timeIntervalSince1970: 1_790_000_000)
    /// A tiny dictionary: "Rad", "Rat", "geben", "einen" … are words; "Muller" is not.
    let dictionary: Set<String> = ["Rad", "Rat", "einen", "guten", "geben", "fahren", "Müller", "kommt", "Anruf"]
    var known: (String, String) -> Bool { { w, _ in dictionary.contains(w) } }

    func s(_ raw: String, _ final: String) -> LearningSample {
        LearningSample(raw: raw, final: final, edited: true, date: now)
    }

    @Test func validWordIsOnlySuggestedInContext() {
        let p = LearningProfile.build(samples: [s("einen guten Rad geben", "einen guten Rat geben"),
                                                s("Er wollte einen Rad geben", "Er wollte einen Rat geben")],
                                      overrides: .init(), now: now, knownWord: known)
        let r = try! #require(p.rules.first)
        #expect(r.from == "Rad" && r.state == .suggest && r.fromIsWord)
        #expect(p.apply("Rad fahren und einen Rad geben").fixes.isEmpty, "never applied on its own")
        // suggested only where a neighbouring word matches
        #expect(p.ruleSuggestions(in: "Wir wollen Rad fahren").isEmpty)
        #expect(p.ruleSuggestions(in: "Kannst du mir einen Rad geben?").map(\.replacement) == ["Rat"])
        // the model hears it only with its context, never as "Rad is Rat"
        let hints = p.promptHints()
        #expect(!hints.contains("„Rad“ ist „Rat“"))
        #expect(hints.contains("„guten Rad geben“ war „guten Rat geben“") || hints.contains("„einen Rad geben“ war „einen Rat geben“"))
    }

    @Test func misreadingThatIsNoWordStillBecomesARule() {
        let p = LearningProfile.build(samples: [s("Muller kommt", "Müller kommt"), s("Anruf Muller", "Anruf Müller")],
                                      overrides: .init(), now: now, knownWord: known)
        #expect(p.rules.first?.state == .active)
        #expect(p.apply("Muller").text == "Müller")
    }

    @Test func vocabularyOnlyHoldsWhatNoDictionaryKnows() {
        let p = LearningProfile.build(samples: [s("Kubanetes und Rad", "Kubernetes und Rat")],
                                      overrides: .init(), now: now, knownWord: known)
        #expect(p.vocabulary.map(\.word) == ["Kubernetes"])
    }

    @Test func userCanStillForceAValidWordRule() {
        var o = LearningOverrides()
        o.forced = [LearnedRule.id("Rad", "Rat")]
        let p = LearningProfile.build(samples: [s("einen Rad geben", "einen Rat geben")], overrides: o, now: now, knownWord: known)
        #expect(p.apply("ein Rad").text == "ein Rat")
    }
}

@Suite struct CorrectionLogTests {
    let now = Date(timeIntervalSince1970: 1_790_000_000)

    @Test func twiceOnOnePageIsOneOccasion() {
        let p = LearningProfile.build(samples: [
            LearningSample(raw: "Muller und Muller", final: "Müller und Müller", edited: true, date: now),
        ], overrides: .init(), now: now)
        #expect(p.rules.first?.count == 1 && p.rules.first?.state == .learning)
    }

    @Test func tickingABoxIsNoProofreading() {
        let p = LearningProfile.build(samples: [
            LearningSample(raw: "Muller kommt", final: "Müller kommt", edited: true, date: now),
            LearningSample(raw: "Anruf Muller", final: "Anruf Müller", edited: true, date: now),
            LearningSample(raw: "- [ ] Muller anrufen", final: "- [x] Muller anrufen", edited: true, date: now),
        ], overrides: .init(), now: now)
        #expect(p.rules.first?.kept == 0 && p.rules.first?.state == .active)
    }

    @Test func recordEdits() {
        let t0 = Date()
        // a correction, corrected again (A → B → C), and changed back
        var r = Learning.recordEdits([], before: "Termin mit Anan", after: "Termin mit Anne", autoFixes: [], date: t0)
        #expect(r.edits.map { "\($0.from)→\($0.to)" } == ["Anan→Anne"])
        #expect(r.edits.first?.before == "mit" && r.edits.first?.after == "")
        r = Learning.recordEdits(r.edits, before: "Termin mit Anne", after: "Termin mit Anna", autoFixes: [], date: t0)
        #expect(r.edits.map { "\($0.from)→\($0.to)" } == ["Anan→Anna"])
        r = Learning.recordEdits(r.edits, before: "Termin mit Anna", after: "Termin mit Anan", autoFixes: [], date: t0)
        #expect(r.edits.isEmpty)
        // undoing an automatic fix by hand is a rejection, not a "Müller → Muller" correction
        let fix = AutoFix(from: "Muller", to: "Müller")
        r = Learning.recordEdits([], before: "Brief an Müller", after: "Brief an Muller", autoFixes: [fix], date: t0)
        #expect(r.edits.isEmpty && r.rejected == [fix])
    }

    @Test func forgetRuleRemovesItsEvidence() async throws {
        let h = try Harness()
        let learning = LearningStore(root: h.dir)
        for (id, text) in [("a", "Treffen mit Muller"), ("b", "Muller anrufen")] {
            h.recognizer.outputs[id] = "<text>\(text)</text><grafiken>[]</grafiken>"
            h.source.set(id, .init(title: id, folder: [], mtime: 1, pages: [page(id)]))
        }
        let engine = h.engine(learning: learning)
        _ = try await engine.run()
        try await engine.saveCorrection(notebookID: "a", pageIndex: 0, text: "Treffen mit Müller")
        try await engine.saveCorrection(notebookID: "b", pageIndex: 0, text: "Müller anrufen")
        #expect(learning.profile(library: h.store).rules.first?.state == .active)
        try await engine.forgetRule(from: "Muller", to: "Müller")
        #expect(learning.profile(library: h.store).rules.isEmpty)
        #expect(h.store.notebook("a")?.pages[0].text == "Treffen mit Müller", "the user's text stays as corrected")
    }

    @Test func pagesCorrectedBeforeTheLogExistedStillTeach() {
        // no log: derived from what the user was shown and kept – with all filters
        let p = LearningProfile.build(samples: [
            LearningSample(raw: "Termin mit Anan# Neuer Eintrag", final: "Termin mit Anna. Neuer Eintrag", edited: true, date: now),
            LearningSample(raw: "Muller kommt", final: "Müller kommt", edited: true, date: now),
        ], overrides: .init(), now: now)
        #expect(p.rules.map(\.from) == ["Muller"])
    }
}
