import AppKit
import Charts
import KSSCore
import SwiftUI
import UniformTypeIdentifiers

/// The parts of "Lernen" in the middle column.
enum LearningCategory: String, Hashable, CaseIterable, Identifiable {
    case overview, rules, vocabulary, style
    var id: String { rawValue }

    var title: String {
        switch self {
        case .overview: return L("Übersicht")
        case .rules: return L("Korrekturregeln")
        case .vocabulary: return L("Wörterbuch")
        case .style: return L("Vorlieben & Handschrift")
        }
    }

    var symbol: String {
        switch self {
        case .overview: return "chart.bar.xaxis"
        case .rules: return "arrow.left.arrow.right"
        case .vocabulary: return "character.book.closed"
        case .style: return "scribble.variable"
        }
    }
}

// MARK: - middle column

struct LearningCategoryList: View {
    @Environment(AppModel.self) var model

    var body: some View {
        @Bindable var model = model
        let p = model.learning
        List(selection: $model.learningCategory) {
            ForEach(LearningCategory.allCases) { c in
                Label(c.title, systemImage: c.symbol).badge(count(c, p)).tag(c)
            }
        }
        .listStyle(.inset)
        .safeAreaInset(edge: .top, spacing: 0) {
            VStack(alignment: .leading, spacing: 4) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text("\(p.totals.autoFixes)").font(.system(size: 28, weight: .bold).monospacedDigit())
                    Text(L("automatisch korrigiert")).font(.callout).foregroundStyle(.secondary)
                }
                Text(statusLine(p)).font(.caption).foregroundStyle(.secondary).lineLimit(3)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 16).padding(.vertical, 12)
            .background(.bar)
        }
        .navigationTitle(L("Lernen"))
    }

    private func count(_ c: LearningCategory, _ p: LearningProfile) -> Int {
        switch c {
        case .overview: return 0
        case .rules: return p.rules.filter(\.state.applies).count
        case .vocabulary: return p.vocabulary.count
        case .style: return p.styles.filter(\.state.applies).count + p.confusions.filter { $0.count >= 2 }.count
        }
    }

    private func statusLine(_ p: LearningProfile) -> String {
        if !p.overrides.learn { return L("Lernen ist ausgeschaltet.") }
        if p.totals.correctedPages == 0 { return L("Sobald du Seiten korrigierst, lernt Scribe Sync daraus.") }
        return L("Gelernt aus %ld korrigierten Seiten · %ld Regeln aktiv", p.totals.correctedPages, p.activeRuleCount)
    }
}

// MARK: - detail

struct LearningDetailView: View {
    @Environment(AppModel.self) var model

    var body: some View {
        switch model.learningCategory ?? .overview {
        case .overview: LearningOverviewView()
        case .rules: LearningRulesView()
        case .vocabulary: LearningVocabularyView()
        case .style: LearningStyleView()
        }
    }
}

/// Series colours of the weekly chart (validated pair, separate light and dark steps).
enum LearningChartColors {
    static let manual = dynamic(light: 0x257DE0, dark: 0x338CED)
    static let auto = dynamic(light: 0xF47230, dark: 0xE76624)

    private static func dynamic(light: Int, dark: Int) -> Color {
        func c(_ v: Int) -> NSColor {
            NSColor(srgbRed: CGFloat((v >> 16) & 0xFF) / 255, green: CGFloat((v >> 8) & 0xFF) / 255,
                    blue: CGFloat(v & 0xFF) / 255, alpha: 1)
        }
        return Color(nsColor: NSColor(name: nil) { a in a.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? c(dark) : c(light) })
    }
}

struct LearningOverviewView: View {
    @Environment(AppModel.self) var model
    @State private var preview: (pages: Int, fixes: Int)?
    @State private var confirmApply = false
    @State private var confirmReset = false
    @State private var nothingToApply = false

    var body: some View {
        let p = model.learning
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                VStack(alignment: .leading, spacing: 6) {
                    Text(L("Lernen aus deinen Korrekturen")).font(.system(size: 26, weight: .bold))
                    Text(L("Jede Korrektur zeigt Scribe Sync, wie du schreibst. Was du zweimal gleich korrigierst, wird künftig automatisch richtig gemacht – und die KI kennt deine Namen und Begriffe. Alles bleibt auf deinem Mac."))
                        .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
                tiles(p)
                LearningChartCard(weeks: Array(p.weeks.suffix(12)))
                switches(p)
                actions
            }
            .padding(28)
            .frame(maxWidth: 780, alignment: .leading)
            .frame(maxWidth: .infinity)
        }
        .background(Theme.paper)
        .navigationTitle(L("Lernen"))
        .confirmationDialog(L("Gelerntes auf %ld Seiten anwenden?", preview?.pages ?? 0), isPresented: $confirmApply) {
            Button(L("Anwenden")) { model.applyLearningToLibrary() }
        } message: {
            Text(L("%ld Korrekturen. Seiten, die du selbst korrigiert hast, bleiben unverändert. Jede Änderung lässt sich an der Seite zurücknehmen.", preview?.fixes ?? 0))
        }
        .confirmationDialog(L("Gelerntes vergessen?"), isPresented: $confirmReset) {
            Button(L("Vergessen"), role: .destructive) {
                model.updateLearning { o in
                    o.since = Date(); o.forced = []; o.disabled = []; o.hiddenWords = []
                }
            }
        } message: {
            Text(L("Frühere Korrekturen zählen nicht mehr. Deine selbst angelegten Regeln und Wörter bleiben."))
        }
        .alert(L("Alles ist auf dem neuesten Stand"), isPresented: $nothingToApply) {
            Button(L("OK")) {}
        } message: {
            Text(L("Auf deine vorhandenen Seiten ist schon alles Gelernte angewendet."))
        }
    }

    private func tiles(_ p: LearningProfile) -> some View {
        Grid(horizontalSpacing: 12, verticalSpacing: 12) {
            GridRow {
                StatTile(value: "\(p.totals.autoFixes)", label: L("Automatisch korrigiert"),
                         caption: L("Stellen, die du nicht mehr ändern musstest"), symbol: "wand.and.stars")
                StatTile(value: "\(p.activeRuleCount)", label: L("Aktive Regeln"),
                         caption: L("%ld weitere lernen noch", p.rules.filter { $0.state == .learning }.count),
                         symbol: "arrow.left.arrow.right")
            }
            GridRow {
                StatTile(value: "\(p.vocabulary.count)", label: L("Wörterbuch"),
                         caption: L("Namen und Begriffe, die die KI jetzt kennt"), symbol: "character.book.closed")
                StatTile(value: p.totals.recentEditRate.map { String(format: "%.1f", locale: Loc.locale, $0) } ?? "–",
                         label: L("Korrekturbedarf"), caption: rateCaption(p), symbol: "pencil.line",
                         trend: trend(p))
            }
        }
    }

    private func rateCaption(_ p: LearningProfile) -> String {
        guard p.totals.recentEditRate != nil else { return L("Noch keine Seiten in den letzten 30 Tagen") }
        if let e = p.totals.earlierEditRate {
            return L("geänderte Wörter pro 100 · 30 Tage (davor %@)", String(format: "%.1f", locale: Loc.locale, e))
        }
        return L("geänderte Wörter pro 100 · letzte 30 Tage")
    }

    private func trend(_ p: LearningProfile) -> StatTile.Trend? {
        guard let now = p.totals.recentEditRate, let before = p.totals.earlierEditRate, abs(now - before) >= 0.1 else { return nil }
        return now < before ? .better : .worse
    }

    private func switches(_ p: LearningProfile) -> some View {
        Surface(padding: 16) {
            VStack(alignment: .leading, spacing: 14) {
                Text(L("Einstellungen")).font(.headline)
                toggle(\.learn, L("Aus meinen Korrekturen lernen"),
                       L("Vergleicht, was die KI gelesen hat, mit dem, was du daraus gemacht hast."))
                toggle(\.autoApply, L("Sicher Gelerntes sofort anwenden"),
                       L("Falsch gelesene Wörter, die du bei zwei Gelegenheiten gleich korrigiert hast, werden in neuen Seiten direkt richtig gemacht. Ist das gelesene Wort selbst ein gültiges Wort, wird es nie automatisch geändert, nur passend zum Zusammenhang vorgeschlagen. Jede automatische Korrektur ist an der Seite markiert und lässt sich zurücknehmen."))
                toggle(\.hintModel, L("Wörterbuch und typische Verwechslungen an die KI geben"),
                       L("Die KI liest deine Namen und Fachbegriffe dann von Anfang an richtig."))
            }
        }
    }

    private func toggle(_ key: WritableKeyPath<LearningOverrides, Bool>, _ title: String, _ detail: String) -> some View {
        Toggle(isOn: Binding(get: { model.learning.overrides[keyPath: key] },
                             set: { v in model.updateLearning { $0[keyPath: key] = v } })) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                Text(detail).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }
        .toggleStyle(.switch)
    }

    private var actions: some View {
        Surface(padding: 16) {
            VStack(alignment: .leading, spacing: 12) {
                Text(L("Aktionen")).font(.headline)
                HStack(spacing: 10) {
                    Button {
                        Task {
                            preview = await model.learningPreview()
                            if (preview?.pages ?? 0) > 0 { confirmApply = true } else { nothingToApply = true }
                        }
                    } label: { Label(L("Auf vorhandene Seiten anwenden …"), systemImage: "wand.and.stars") }
                    .help(L("Gelernte Korrekturen auch in schon erkannten Seiten übernehmen"))
                    Menu {
                        Button(L("Gelerntes exportieren …")) { model.exportLearning() }
                        Button(L("Gelerntes importieren …")) { model.importLearning() }
                        Divider()
                        Button(L("Trainingsdaten exportieren …")) { model.exportTrainingData() }
                        Divider()
                        Button(L("Gelerntes vergessen …"), role: .destructive) { confirmReset = true }
                    } label: { Label(L("Mehr"), systemImage: "ellipsis.circle") }
                        .fixedSize()
                }
                Text(L("Export und Import übertragen Regeln und Wörterbuch auf einen anderen Mac. Trainingsdaten sind deine korrigierten Seiten mit Originalbild – zum Feinabstimmen eines eigenen Modells (z. B. mit mlx-vlm)."))
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

struct StatTile: View {
    enum Trend { case better, worse }
    let value: String
    let label: String
    let caption: String
    let symbol: String
    var trend: Trend?

    var body: some View {
        Surface(padding: 14) {
            VStack(alignment: .leading, spacing: 6) {
                Label(label, systemImage: symbol).font(.callout.weight(.medium)).foregroundStyle(.secondary)
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(value).font(.system(size: 30, weight: .bold).monospacedDigit())
                    if let trend {
                        Label(trend == .better ? L("weniger") : L("mehr"),
                              systemImage: trend == .better ? "arrow.down.right" : "arrow.up.right")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(trend == .better ? Theme.accent : Theme.warm)
                    }
                }
                Text(caption).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxHeight: .infinity, alignment: .topLeading)   // tiles in a row are equally tall
        }
    }
}

/// Words corrected by hand vs. fixed automatically, per week – the learning curve.
struct LearningChartCard: View {
    let weeks: [WeekStat]
    @State private var selected: Date?
    @State private var showTable = false

    private struct Bar: Identifiable {
        let week: Date
        let series: String
        let value: Int
        var id: String { "\(week.timeIntervalSince1970)-\(series)" }
    }

    private var manualName: String { L("Von dir korrigiert") }
    private var autoName: String { L("Automatisch korrigiert") }

    private var bars: [Bar] {
        weeks.flatMap { [Bar(week: $0.start, series: manualName, value: $0.manualEdits),
                         Bar(week: $0.start, series: autoName, value: $0.autoFixes)] }
    }

    private var selectedWeek: WeekStat? {
        guard let selected else { return nil }
        return weeks.min { abs($0.start.timeIntervalSince(selected)) < abs($1.start.timeIntervalSince(selected)) }
    }

    var body: some View {
        Surface(padding: 16) {
            VStack(alignment: .leading, spacing: 10) {
                Text(L("Korrekturen pro Woche")).font(.headline)
                Text(L("Je mehr gelernt ist, desto mehr erledigt Scribe Sync selbst und desto weniger musst du ändern."))
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                if weeks.isEmpty {
                    Text(L("Noch keine Daten – sobald Seiten erkannt und korrigiert sind, erscheint hier der Verlauf."))
                        .font(.callout).foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, minHeight: 120)
                } else {
                    chart.frame(height: 200)
                    DisclosureGroup(L("Werte als Tabelle"), isExpanded: $showTable) { table }
                        .font(.callout)
                }
            }
        }
    }

    private var chart: some View {
        Chart {
            ForEach(bars) { b in
                BarMark(x: .value(L("Woche"), b.week, unit: .weekOfYear), y: .value(L("Wörter"), b.value), width: .ratio(0.55))
                    .foregroundStyle(by: .value(L("Art"), b.series))
                    .cornerRadius(3)
            }
            if let w = selectedWeek {
                RuleMark(x: .value(L("Woche"), w.start, unit: .weekOfYear))
                    .foregroundStyle(Color.secondary.opacity(0.25))
                    .lineStyle(StrokeStyle(lineWidth: 1))
                    .annotation(position: .top, overflowResolution: .init(x: .fit(to: .chart), y: .disabled)) {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(L("Woche ab %@", w.start.formatted(.dateTime.day().month(.abbreviated).locale(Loc.locale))))
                                .font(.caption.weight(.semibold))
                            legendLine(LearningChartColors.manual, manualName, w.manualEdits)
                            legendLine(LearningChartColors.auto, autoName, w.autoFixes)
                            Text(L("%ld Seiten · %ld Wörter", w.pages, w.words)).font(.caption2).foregroundStyle(.secondary)
                        }
                        .padding(8)
                        .background(RoundedRectangle(cornerRadius: 8).fill(Color(nsColor: .windowBackgroundColor)).shadow(radius: 3, y: 1))
                    }
            }
        }
        .chartForegroundStyleScale([manualName: LearningChartColors.manual, autoName: LearningChartColors.auto])
        .chartLegend(position: .top, alignment: .leading)
        .chartXSelection(value: $selected)
        .chartXAxis {
            AxisMarks(values: .stride(by: .weekOfYear, count: weeks.count > 6 ? 2 : 1)) { _ in
                AxisValueLabel(format: .dateTime.day().month(.abbreviated).locale(Loc.locale))
            }
        }
        .chartYAxis {
            AxisMarks { _ in
                AxisGridLine(stroke: StrokeStyle(lineWidth: 0.5)).foregroundStyle(Theme.hairline)
                AxisValueLabel()
            }
        }
    }

    private func legendLine(_ color: Color, _ name: String, _ value: Int) -> some View {
        HStack(spacing: 6) {
            RoundedRectangle(cornerRadius: 2).fill(color).frame(width: 8, height: 8)
            Text(name).font(.caption)
            Spacer(minLength: 8)
            Text("\(value)").font(.caption.monospacedDigit().weight(.semibold))
        }
    }

    private var table: some View {
        Grid(alignment: .leading, horizontalSpacing: 18, verticalSpacing: 4) {
            GridRow {
                Text(L("Woche")); Text(manualName); Text(autoName); Text(L("Seiten"))
            }
            .font(.caption.weight(.semibold)).foregroundStyle(.secondary)
            ForEach(weeks.reversed()) { w in
                GridRow {
                    Text(w.start.formatted(.dateTime.day().month(.abbreviated).year().locale(Loc.locale)))
                    Text("\(w.manualEdits)").monospacedDigit()
                    Text("\(w.autoFixes)").monospacedDigit()
                    Text("\(w.pages)").monospacedDigit()
                }
                .font(.caption)
            }
        }
        .padding(.top, 6)
    }
}

// MARK: - rules

/// "aktiv", "lernt noch" …
struct RuleStatePill: View {
    let state: RuleState
    var body: some View {
        switch state {
        case .active: Pill(text: L("aktiv"), systemImage: "checkmark.seal", tint: Theme.accent)
        case .learning: Pill(text: L("lernt noch"), systemImage: "hourglass", tint: .secondary)
        case .off: Pill(text: L("aus"), systemImage: "nosign", tint: .secondary)
        case .manual: Pill(text: L("immer"), systemImage: "pin", tint: .blue)
        case .suggest: Pill(text: L("nur Vorschlag"), systemImage: "lightbulb", tint: Theme.warm)
        }
    }
}

struct LearningRulesView: View {
    @Environment(AppModel.self) var model
    @State private var from = ""
    @State private var to = ""

    private var rules: [LearnedRule] {
        let q = model.search.trimmingCharacters(in: .whitespaces).lowercased()
        let all = model.learning.rules
        return q.isEmpty ? all : all.filter { $0.from.lowercased().contains(q) || $0.to.lowercased().contains(q) }
    }

    var body: some View {
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 8) {
                Text(L("Korrekturregeln")).font(.title2.weight(.bold))
                Text(L("Was die KI falsch gelesen hat und was richtig ist. Aktive Regeln korrigieren neue Seiten automatisch; die übrigen bekommt die KI als Hinweis."))
                    .font(.callout).foregroundStyle(.secondary).lineLimit(4)
                HStack(spacing: 8) {
                    TextField(L("Gelesen"), text: $from).textFieldStyle(.roundedBorder).frame(maxWidth: 180)
                    Image(systemName: "arrow.right").foregroundStyle(.secondary)
                    TextField(L("Richtig"), text: $to).textFieldStyle(.roundedBorder).frame(maxWidth: 180)
                        .onSubmit(add)
                    Button(L("Regel hinzufügen"), action: add)
                        .disabled(from.trimmingCharacters(in: .whitespaces).isEmpty || to.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            }
            .padding(20)
            .frame(maxWidth: .infinity, alignment: .leading)
            Divider()
            if rules.isEmpty {
                ContentUnavailableView(L("Noch nichts gelernt"), systemImage: "arrow.left.arrow.right",
                                       description: Text(L("Korrigiere ein falsch gelesenes Wort – beim zweiten Mal wird daraus eine Regel.")))
            } else {
                List {
                    section(L("Aktiv"), rules.filter(\.state.applies))
                    let suggest = rules.filter { $0.state == .suggest }
                    if !suggest.isEmpty {
                        Section {
                            ForEach(suggest) { RuleRow(rule: $0) }
                        } header: {
                            Text(L("Nur als Vorschlag"))
                        } footer: {
                            Text(L("Das gelesene Wort ist selbst ein gültiges Wort und kann anderswo genau so gemeint sein. Es wird deshalb nie automatisch geändert – nur dort vorgeschlagen, wo die Nachbarwörter zu deiner Korrektur passen."))
                                .font(.caption).foregroundStyle(.secondary).lineLimit(4)
                        }
                    }
                    section(L("Lernt noch"), rules.filter { $0.state == .learning })
                    section(L("Ausgeschaltet"), rules.filter { $0.state == .off })
                }
                .listStyle(.inset)
            }
        }
        .background(Theme.paper)
        .navigationTitle(L("Korrekturregeln"))
    }

    @ViewBuilder private func section(_ title: String, _ list: [LearnedRule]) -> some View {
        if !list.isEmpty {
            Section(title) { ForEach(list) { RuleRow(rule: $0) } }
        }
    }

    private func add() {
        let f = from.trimmingCharacters(in: .whitespaces), t = to.trimmingCharacters(in: .whitespaces)
        guard !f.isEmpty, !t.isEmpty, f != t else { return }
        model.updateLearning { o in
            o.manualRules.removeAll { $0.from == f }
            o.manualRules.append(.init(from: f, to: t))
            o.disabled.remove(LearnedRule.id(f, t))
        }
        from = ""; to = ""
    }
}

struct RuleRow: View {
    @Environment(AppModel.self) var model
    let rule: LearnedRule

    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 8) {
                    Text(rule.from).strikethrough(color: .secondary).foregroundStyle(.secondary)
                    Image(systemName: "arrow.right").font(.caption).foregroundStyle(.tertiary)
                    Text(rule.to).fontWeight(.semibold)
                }
                .font(.body)
                Text(evidence).font(.caption).foregroundStyle(.secondary)
                if !rule.example.isEmpty {
                    Text("„\(rule.example)“" + (rule.source.isEmpty ? "" : " – \(rule.source)"))
                        .font(.caption).foregroundStyle(.tertiary).lineLimit(1).truncationMode(.tail)
                }
            }
            Spacer(minLength: 8)
            RuleStatePill(state: rule.state)
            Menu {
                RuleMenu(id: rule.id, state: rule.state, learned: rule.count > 0, manual: isManual,
                         forget: rule.count > 0 ? { model.forgetRule(rule) } : nil)
            } label: { Image(systemName: "ellipsis.circle") }
                .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
        }
        .padding(.vertical, 4)
        .contextMenu {
            RuleMenu(id: rule.id, state: rule.state, learned: rule.count > 0, manual: isManual,
                     forget: rule.count > 0 ? { model.forgetRule(rule) } : nil)
        }
    }

    private var isManual: Bool { model.learning.overrides.manualRules.contains { $0.from == rule.from && $0.to == rule.to } }

    private var evidence: String {
        var parts: [String] = []
        if rule.count == 1 { parts.append(L("einmal von dir korrigiert")) }
        if rule.count > 1 { parts.append(L("%ld-mal von dir korrigiert", rule.count)) }
        if rule.applied > 0 { parts.append(L("%ld× automatisch", rule.applied)) }
        if rule.kept > 0 { parts.append(L("%ld× so belassen", rule.kept)) }
        if rule.rejected > 0 { parts.append(L("%ld× rückgängig gemacht", rule.rejected)) }
        if isManual { parts.append(L("von dir angelegt")) }
        if rule.state == .learning && rule.rejected == 0 && rule.kept == 0 {
            parts.append(L("wird aktiv, wenn du es ein zweites Mal so korrigierst"))
        }
        return parts.joined(separator: " · ")
    }
}

/// Always / automatic / off for a rule or a style preference.
struct RuleMenu: View {
    @Environment(AppModel.self) var model
    let id: String
    let state: RuleState
    let learned: Bool
    let manual: Bool
    var forget: (() -> Void)?

    var body: some View {
        Button(L("Immer anwenden")) { model.updateLearning { $0.forced.insert(id); $0.disabled.remove(id) } }
            .disabled(state == .manual)
        if learned {
            Button(L("Automatisch entscheiden")) { model.updateLearning { $0.forced.remove(id); $0.disabled.remove(id) } }
                .disabled(!manual && state != .off && !model.learning.overrides.forced.contains(id))
        }
        Button(L("Ausschalten")) { model.updateLearning { $0.disabled.insert(id); $0.forced.remove(id) } }
            .disabled(state == .off)
        if let forget {
            Divider()
            Button(L("Vergessen (war falsch gelernt)"), role: .destructive, action: forget)
        }
        if manual {
            Divider()
            Button(L("Regel löschen"), role: .destructive) {
                model.updateLearning { o in
                    o.manualRules.removeAll { LearnedRule.id($0.from, $0.to) == id }
                    o.forced.remove(id)
                }
            }
        }
    }
}

// MARK: - vocabulary

struct LearningVocabularyView: View {
    @Environment(AppModel.self) var model
    @State private var word = ""

    private var words: [VocabWord] {
        let q = model.search.trimmingCharacters(in: .whitespaces).lowercased()
        let all = model.learning.vocabulary
        return q.isEmpty ? all : all.filter { $0.word.lowercased().contains(q) }
    }

    var body: some View {
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 8) {
                Text(L("Wörterbuch")).font(.title2.weight(.bold))
                Text(L("Namen und Begriffe, die du der KI erst beibringen musstest. Sie bekommt die Liste beim Lesen jeder Seite – und ähnlich gelesene Wörter werden dir als Korrektur vorgeschlagen. Die Rechtschreibprüfung markiert sie nicht mehr."))
                    .font(.callout).foregroundStyle(.secondary).lineLimit(4)
                HStack(spacing: 8) {
                    TextField(L("Wort oder Name"), text: $word).textFieldStyle(.roundedBorder).frame(maxWidth: 260)
                        .onSubmit(add)
                    Button(L("Hinzufügen"), action: add).disabled(word.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            }
            .padding(20)
            .frame(maxWidth: .infinity, alignment: .leading)
            Divider()
            if words.isEmpty {
                ContentUnavailableView(L("Noch leer"), systemImage: "character.book.closed",
                                       description: Text(L("Tippst du beim Korrigieren einen Namen oder Fachbegriff ein, landet er hier.")))
            } else {
                List {
                    ForEach(words) { w in
                        HStack {
                            Text(w.word).font(.body.weight(.medium))
                            Spacer()
                            Text(w.manual ? L("von dir hinzugefügt") : L("%ld× von dir getippt", w.count))
                                .font(.caption).foregroundStyle(.secondary)
                            Button { remove(w) } label: { Image(systemName: "minus.circle") }
                                .buttonStyle(.borderless).help(L("Aus dem Wörterbuch entfernen"))
                        }
                        .padding(.vertical, 2)
                    }
                }
                .listStyle(.inset)
            }
        }
        .background(Theme.paper)
        .navigationTitle(L("Wörterbuch"))
    }

    private func add() {
        let w = word.trimmingCharacters(in: .whitespaces)
        guard !w.isEmpty else { return }
        model.updateLearning { o in
            if !o.words.contains(w) { o.words.append(w) }
            o.hiddenWords.remove(w)
        }
        word = ""
    }

    private func remove(_ w: VocabWord) {
        model.updateLearning { o in
            o.words.removeAll { $0 == w.word }
            if !w.manual || w.count > 0 { o.hiddenWords.insert(w.word) }
        }
    }
}

// MARK: - style and handwriting

struct LearningStyleView: View {
    @Environment(AppModel.self) var model

    var body: some View {
        let p = model.learning
        List {
            Section {
                if p.styles.isEmpty {
                    Text(L("Noch keine Vorlieben erkannt. Wandelst du z. B. Aufzählungen immer in Checkboxen um, merkt sich Scribe Sync das nach dem dritten Mal."))
                        .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
                ForEach(p.styles) { s in
                    HStack(spacing: 12) {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(Self.title(s.change)).font(.body.weight(.medium))
                            Text(L("%ld× so geändert, %ld× belassen", s.count, s.kept)).font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        RuleStatePill(state: s.state)
                        Menu { RuleMenu(id: s.id, state: s.state, learned: true, manual: false) } label: {
                            Image(systemName: "ellipsis.circle")
                        }
                            .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                    }
                    .padding(.vertical, 4)
                }
            } header: {
                Text(L("Vorlieben"))
            }
            Section {
                if p.confusions.isEmpty {
                    Text(L("Noch keine Muster. Sie entstehen aus deinen Wort-Korrekturen."))
                        .font(.callout).foregroundStyle(.secondary)
                }
                ForEach(p.confusions.prefix(12)) { c in
                    HStack(spacing: 12) {
                        HStack(spacing: 6) {
                            Text(c.meant).font(.system(size: 20, weight: .semibold))
                            Text(L("statt")).font(.caption).foregroundStyle(.secondary)
                            Text(c.read).font(.system(size: 20)).foregroundStyle(.secondary)
                        }
                        .frame(minWidth: 110, alignment: .leading)
                        Text(c.examples.joined(separator: " · ")).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                        Spacer()
                        Text(L("%ld×", c.count)).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                    }
                    .padding(.vertical, 3)
                }
            } header: {
                Text(L("Deine Handschrift"))
            } footer: {
                Text(L("Buchstaben, die die KI bei dir öfter verwechselt. Ab zwei Fällen achtet sie beim Lesen gezielt darauf."))
                    .font(.caption).foregroundStyle(.secondary).lineLimit(3)
            }
        }
        .listStyle(.inset)
        .background(Theme.paper)
        .navigationTitle(L("Vorlieben & Handschrift"))
    }

    static func title(_ c: StyleRule.Change) -> String {
        switch c {
        case .line(let a, let b): return L("%@ → %@", kindName(a), kindName(b))
        case .dropBold: return L("Unterstrichenes nicht fett")
        }
    }

    static func kindName(_ k: LineKind) -> String {
        switch k {
        case .plain: return L("Text")
        case .h1: return L("Überschrift 1")
        case .h2: return L("Überschrift 2")
        case .h3: return L("Überschrift 3")
        case .bullet: return L("Aufzählung")
        case .check: return L("Checkbox")
        case .number: return L("Nummerierung")
        case .quote: return L("Zitat")
        }
    }
}

// MARK: - on a page: what was fixed automatically, and suggestions

struct LearnedFixesPopover: View {
    @Environment(AppModel.self) var model
    let notebook: NotebookRecord
    let page: PageRecord
    let suggestions: [WordSuggestion]
    @Binding var isPresented: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            let fixes = page.autoFixes ?? []
            if !fixes.isEmpty {
                Text(L("Automatisch korrigiert")).font(.headline)
                Text(L("Aus deinen früheren Korrekturen gelernt.")).font(.caption).foregroundStyle(.secondary)
                ForEach(fixes, id: \.self) { f in
                    HStack(spacing: 8) {
                        Text(display(f.from, f)).strikethrough(color: .secondary).foregroundStyle(.secondary)
                        Image(systemName: "arrow.right").font(.caption).foregroundStyle(.tertiary)
                        Text(display(f.to, f)).fontWeight(.medium)
                        if f.count > 1 { Text(L("%ld×", f.count)).font(.caption).foregroundStyle(.secondary) }
                        Spacer(minLength: 12)
                        Menu {
                            Button(L("Nur hier rückgängig")) { revert(f, never: false) }
                            Button(L("Rückgängig und nie mehr anwenden")) { revert(f, never: true) }
                        } label: { Text(L("Rückgängig")) }
                            .menuStyle(.borderlessButton).fixedSize()
                    }
                }
            }
            if !suggestions.isEmpty {
                if !fixes.isEmpty { Divider() }
                Text(L("Vorschläge aus deinem Wörterbuch")).font(.headline)
                ForEach(suggestions, id: \.word) { s in
                    HStack(spacing: 8) {
                        Text(s.word).foregroundStyle(.secondary)
                        Image(systemName: "arrow.right").font(.caption).foregroundStyle(.tertiary)
                        Text(s.replacement).fontWeight(.medium)
                        Spacer(minLength: 12)
                        Button(L("Übernehmen")) {
                            isPresented = false
                            Task { await model.acceptSuggestion(notebookID: notebook.id, page: page.index, word: s.word, replacement: s.replacement) }
                        }
                        .controlSize(.small)
                    }
                }
            }
            Divider()
            Button(L("Alles Gelernte ansehen")) {
                isPresented = false
                model.learningCategory = .rules
                model.sidebar = .learning
            }
            .buttonStyle(.link)
        }
        .padding(14)
        .frame(width: 360, alignment: .leading)
    }

    private func display(_ s: String, _ f: AutoFix) -> String {
        guard f.kind == .style else { return s }
        if f.from == "**" { return s == "**" ? L("fett") : L("normal") }
        return LineKind(rawValue: s).map(LearningStyleView.kindName) ?? s
    }

    private func revert(_ f: AutoFix, never: Bool) {
        isPresented = false
        Task { await model.revertAutoFix(notebookID: notebook.id, page: page.index, fix: f, never: never) }
    }
}

/// After a correction: the same misreading elsewhere, one click to fix it there too.
struct PropagationBanner: View {
    @Environment(AppModel.self) var model
    let propagation: Propagation

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if !propagation.activated.isEmpty {
                HStack(spacing: 12) {
                    Image(systemName: "brain.head.profile").font(.title3).foregroundStyle(Theme.accent)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(L("Ab jetzt automatisch: %@", propagation.activated.map { "„\($0.from)“ → „\($0.to)“" }.joined(separator: ", ")))
                            .font(.callout.weight(.semibold)).lineLimit(1)
                        Text(L("Du hast das zum zweiten Mal so korrigiert. Automatische Korrekturen bleiben an der Seite markiert."))
                            .font(.caption).foregroundStyle(.secondary).lineLimit(2)
                    }
                    Spacer(minLength: 12)
                    Button(L("Nicht automatisch")) {
                        let ids = propagation.activated.map { LearnedRule.id($0.from, $0.to) }
                        model.updateLearning { $0.disabled.formUnion(ids) }
                        withAnimation(.snappy) { model.propagation = nil }
                    }
                    if propagation.changes.isEmpty {
                        Button(L("OK")) { withAnimation(.snappy) { model.propagation = nil } }
                            .buttonStyle(.borderedProminent).tint(Theme.accent)
                    }
                }
            }
            if !propagation.changes.isEmpty {
                HStack(spacing: 12) {
                    Image(systemName: "wand.and.stars").font(.title3).foregroundStyle(Theme.accent)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(propagation.pages == 1 ? L("Auch auf 1 weiteren Seite korrigieren?")
                             : L("Auch auf %ld weiteren Seiten korrigieren?", propagation.pages))
                            .font(.callout.weight(.semibold))
                        Text(propagation.changes.map { "\($0.from) → \($0.to)" }.joined(separator: ", "))
                            .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    }
                    Spacer(minLength: 12)
                    Button(L("Nur hier")) { withAnimation(.snappy) { model.propagation = nil } }
                    Button(L("Überall korrigieren")) { withAnimation(.snappy) { model.applyPropagation() } }
                        .buttonStyle(.borderedProminent).tint(Theme.accent)
                }
            }
        }
        .padding(.horizontal, 14).padding(.vertical, 10)
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(.regularMaterial))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(Theme.hairline, lineWidth: 0.5))
        .shadow(color: .black.opacity(0.12), radius: 10, y: 3)
        .frame(maxWidth: 640)
        .padding(16)
    }
}

struct WordSuggestion: Hashable {
    let word: String
    let replacement: String
}

struct Propagation: Equatable {
    struct Change: Hashable {
        let from: String
        let to: String
        let pages: Int
    }
    let notebookID: String
    let page: Int
    let changes: [Change]
    let pages: Int
    /// Rules this correction just made automatic.
    var activated: [Change] = []
}
