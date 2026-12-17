// SPDX-License-Identifier: AGPL-3.0-or-later
// Adeona — page Statistiques de la fenêtre (consigne du 30/11, §6.3 et étape 7 ; croquis
// du 06/12, E1 à E5).
//
// Six blocs. Trois sont construits sur le dépôt local (`StatsStore`) et les événements : la frise,
// les courbes de RTT et la table sur 30 jours. La matrice et l'historique des sites viennent des
// sondes (F8). Le bloc des débits (F6, lot 1 du 12/12) montre les tests lancés à la main, jamais une
// valeur inventée (§6.3, §10.1). Tout le calcul est dans AdeonaCore (`StatsPage`, `Speedtest`,
// testés) ; cette vue dessine.
//
// Refonte du 12/12 : quatre onglets (Disponibilité, Réactivité, Débit, Sites) dans la barre
// d'outils, la période dans un menu à droite, chaque bloc dans une carte.
//
// Daltonisme (§7) : chaque série a son STYLE DE TRAIT, la couleur vient en second. Dans la frise,
// c'est l'épaisseur qui dit « porte le tunnel », et les marques sont des formes.

import Charts
import AdeonaCore
import SwiftUI

struct StatisticsView: View {
    @Environment(AppModel.self) private var model
    /// Période par défaut : 24 h (E4).
    @State private var period: StatsPeriod = .day
    @State private var snapshot: StatsSnapshot?
    @State private var failure: String?

    /// Onglets de la page (refonte du 12/12) : un sujet par onglet au lieu de six blocs empilés.
    enum Pane: String, CaseIterable, Identifiable {
        case availability, latency, throughput, sites
        var id: String { rawValue }
        var title: String {
            switch self {
            case .availability: return String(localized: "Disponibilité")
            case .latency: return String(localized: "Réactivité")
            case .throughput: return String(localized: "Débit")
            case .sites: return String(localized: "Sites")
            }
        }
    }

    @State private var pane: Pane = .availability

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(status).font(.callout).foregroundStyle(Theme.secondary)
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    switch pane {
                    case .availability:
                        if let snapshot, !snapshot.isEmpty {
                            TimelineBlock(snapshot: snapshot, order: model.prefs.fallbackOrder)
                        } else {
                            Block(title: "Quelle connexion portait le tunnel") { Pending(text: emptyText) }
                        }
                        if let snapshot, !snapshot.table.isEmpty {
                            TableBlock(snapshot: snapshot, order: model.prefs.fallbackOrder)
                        } else {
                            Block(title: "Par connexion · 30 jours") { Pending(text: emptyText) }
                        }
                    case .latency:
                        if let snapshot, !snapshot.isEmpty {
                            RttBlock(snapshot: snapshot, order: model.prefs.fallbackOrder)
                        } else {
                            Block(title: "Temps de réponse du tunnel") { Pending(text: emptyText) }
                        }
                    case .throughput:
                        SpeedtestBlock(period: period)
                    case .sites:
                        SitesBlock()
                        SiteHistoryBlock(period: period)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.bottom, 24)
            }
        }
        .padding(.horizontal, 24).padding(.top, 16)
        .toolbar {
            ToolbarItem(placement: .principal) {
                Picker("Vue", selection: $pane) {
                    ForEach(Pane.allCases) { Text($0.title).tag($0) }
                }
                .pickerStyle(.segmented).labelsHidden()
            }
            ToolbarItem {
                Picker("Période", selection: $period) {
                    ForEach(StatsPeriod.allCases) { Text($0.label).tag($0) }
                }
                .pickerStyle(.menu).labelsHidden()
                .help("Période affichée")
            }
        }
        // Rafraîchissement automatique tant que la page est affichée (E5) ; relancé si la période change.
        .task(id: period) {
            while !Task.isCancelled {
                reload()
                try? await Task.sleep(for: .seconds(30))
            }
        }
    }

    private var emptyText: String {
        failure ?? (model.stats.isRecording
            ? String(localized: "Aucune mesure encore. La première s'inscrit au prochain tour de la sonde, toutes les 30 s.")
            : String(localized: "Le dépôt des statistiques n'est pas ouvert : rien n'est enregistré. Voir le journal."))
    }

    /// « Mesures depuis le … · dernière il y a … ».
    private var status: String {
        guard let snapshot, let first = snapshot.firstMeasure else { return String(localized: "Aucune mesure enregistrée.") }
        var text = String(localized: "Mesures depuis le \(first.formatted(.dateTime.day().month(.abbreviated).hour().minute()))")
        if let last = snapshot.lastMeasure {
            let age = max(0, Int(snapshot.to.timeIntervalSince(last)))
            text += age < 90 ? String(localized: " · dernière il y a \(age) s")
                             : String(localized: " · dernière à \(last.formatted(.dateTime.hour().minute()))")
        }
        if snapshot.isPartial { text += String(localized: " · période incomplète") }
        return text
    }

    private func reload() {
        do {
            snapshot = try model.stats.snapshot(period: period, events: model.events.events)
            failure = nil
        } catch {
            failure = String(localized: "Lecture du dépôt impossible : \(String(describing: error))")
        }
    }
}

// MARK: - Débits mesurés (F6, lots 1, 1b et 2)

/// Par interface utilisable : Cloudflare et Netflix, en direct. Puis le tunnel, par l'interface qui
/// le porte. Un lien au forfait demande confirmation, avec ce que le test consommera. Ensuite, les
/// tests de la période. Jamais de mesure automatique, jamais de valeur inventée (§10.1).
private struct SpeedtestBlock: View {
    @Environment(AppModel.self) private var model
    let period: StatsPeriod
    @State private var inPeriod: [SpeedtestResult] = []
    @State private var latest: [SpeedtestResult] = []
    @State private var failure: String?
    @State private var meteredTarget: MeteredChoice?

    private struct MeteredChoice: Equatable {
        var info: InterfaceInfo
        var nature: SpeedtestNature
    }

    private var candidates: [InterfaceInfo] {
        model.state.rows.map(\.info).filter { $0.isUsable && $0.kind != .other }
    }

    private var tunnelCarrier: InterfaceInfo? {
        model.tunnelPhase == .up ? model.state.carrier : nil
    }

    var body: some View {
        Block(title: "Débits mesurés") {
            VStack(alignment: .leading, spacing: 8) {
                if candidates.isEmpty {
                    Text("Aucune interface utilisable pour un test.").foregroundStyle(Theme.secondary)
                }
                ForEach(candidates) { info in
                    row(info.displayName, info: info, natures: [.publicInternet, .netflix])
                }
                if let carrier = tunnelCarrier {
                    row(String(localized: "Tunnel (par \(carrier.displayName))"), info: carrier, natures: [.tunnelPath])
                } else {
                    Text("Tunnel : test possible quand le tunnel est monté.").font(Theme.font(Theme.small)).foregroundStyle(Theme.secondary)
                }
                if let running = model.speedtestRunning {
                    Text("⟳ \(running.service) : \(running.phase)").foregroundStyle(Theme.amber)
                }
                if let failure { Text(failure).foregroundStyle(Theme.secondary) }
                if inPeriod.isEmpty {
                    Text("Aucun test sur la période. Un test se lance à la main, il n'y a jamais de mesure automatique.")
                        .foregroundStyle(Theme.secondary)
                } else {
                    ForEach(inPeriod) { r in
                        HStack(alignment: .firstTextBaseline, spacing: 10) {
                            Text(r.at.formatted(.dateTime.day().month(.abbreviated).hour().minute()))
                                .frame(width: 110, alignment: .leading)
                            Text(r.nature.label).frame(width: 80, alignment: .leading)
                            Text(r.service).frame(width: 150, alignment: .leading)
                            Text(SpeedtestText.summary(r, hubCeilingMbps: SiteProfileStore.shared.profile.hub?.speedtestCeilingMbps))
                            if let why = r.failure { Text("✕ " + why).foregroundStyle(Theme.secondary).lineLimit(1) }
                        }
                        .font(Theme.font(Theme.small))
                    }
                }
                ForEach(SpeedtestNature.allCases, id: \.self) { nature in
                    Text("\(nature.label) : \(nature.meaning(hubCeilingMbps: SiteProfileStore.shared.profile.hub?.speedtestCeilingMbps)).").font(Theme.font(Theme.small)).foregroundStyle(Theme.secondary)
                }
            }
        }
        .task(id: period) { reload() }
        .onChange(of: model.lastSpeedtest) { reload() }
        .confirmationDialog("Test sur un lien au forfait", isPresented: Binding(
            get: { meteredTarget != nil }, set: { if !$0 { meteredTarget = nil } }), presenting: meteredTarget) { pending in
            Button("Lancer le test") { start(pending.info, pending.nature) }
            Button("Annuler", role: .cancel) {}
        } message: { pending in
            Text(SpeedtestText.meteredWarning(service: pending.info.displayName, plan: SpeedtestPlan.for(pending.info.kind)))
        }
    }

    private func row(_ title: String, info: InterfaceInfo, natures: [SpeedtestNature]) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                Text(title).frame(width: 230, alignment: .leading)
                Spacer()
                ForEach(natures, id: \.self) { nature in
                    Button(SpeedtestPlan.isMetered(info.kind) ? String(localized: "\(nature.label) (forfait)") : nature.label) {
                        if SpeedtestPlan.isMetered(info.kind) { meteredTarget = MeteredChoice(info: info, nature: nature) } else { start(info, nature) }
                    }
                    .disabled(model.speedtestRunning != nil)
                }
            }
            ForEach(natures, id: \.self) { nature in
                Text("\(nature.label) : \(lastLine(info, nature))").font(Theme.font(Theme.small)).foregroundStyle(Theme.secondary)
            }
        }
    }

    private func lastLine(_ info: InterfaceInfo, _ nature: SpeedtestNature) -> String {
        guard let r = latest.first(where: { $0.service == info.displayName && $0.nature == nature }) else { return String(localized: "jamais mesuré") }
        return SpeedtestText.summary(r, hubCeilingMbps: SiteProfileStore.shared.profile.hub?.speedtestCeilingMbps) + " · " + r.at.formatted(.dateTime.day().month(.abbreviated).hour().minute())
    }

    private func start(_ info: InterfaceInfo, _ nature: SpeedtestNature) {
        meteredTarget = nil
        Task { await model.runSpeedtest(info, nature: nature) }
    }

    private func reload() {
        do {
            (inPeriod, latest) = try model.stats.speedtests(period: period)
            failure = nil
        } catch {
            failure = String(localized: "Lecture des tests impossible : \(String(describing: error))")
        }
    }
}

// MARK: - Habillage commun

/// Un titre écrit en dur est traduit par le catalogue ; un titre calculé est montré tel quel.
private struct Block<Content: View>: View {
    let title: Text
    @ViewBuilder var content: Content

    init(title: LocalizedStringKey, @ViewBuilder content: () -> Content) {
        self.title = Text(title)
        self.content = content()
    }

    @_disfavoredOverload
    init<S: StringProtocol>(title: S, @ViewBuilder content: () -> Content) {
        self.title = Text(title)
        self.content = content()
    }

    var body: some View {
        Card(title) { content }
    }
}

private struct Pending: View {
    let text: Text

    init(text: LocalizedStringKey) { self.text = Text(text) }
    @_disfavoredOverload
    init<S: StringProtocol>(text: S) { self.text = Text(text) }

    var body: some View { text.foregroundStyle(Theme.secondary) }
}

/// Style d'une série : la forme du trait d'abord, la couleur ensuite.
private struct SeriesStyle {
    var color: Color
    var dash: [CGFloat]
    var width: CGFloat = 2

    static let tunnel = SeriesStyle(color: Theme.text, dash: [10, 3, 2, 3], width: 2.5)

    static func of(_ kind: InterfaceKind?) -> SeriesStyle {
        switch kind {
        case .wifi: return SeriesStyle(color: Theme.accent, dash: [])
        case .ethernet: return SeriesStyle(color: Theme.indigo, dash: [9, 4])
        case .iphone: return SeriesStyle(color: Theme.amber, dash: [4, 3])
        case .mobileRouter: return SeriesStyle(color: Theme.pink, dash: [3, 3], width: 3)
        case .other, .none: return SeriesStyle(color: Theme.inactive, dash: [6, 2, 1, 2])
        }
    }

    var stroke: StrokeStyle { StrokeStyle(lineWidth: width, lineCap: .butt, dash: dash) }
}

/// Séries dans l'ordre de repli, puis par nom.
private func ordered(_ kinds: [String: InterfaceKind], by order: FallbackOrder) -> [String] {
    kinds.keys.sorted { (order.rank(kinds[$0] ?? .other), $0) < (order.rank(kinds[$1] ?? .other), $1) }
}

/// Échantillon de trait pour une légende.
private struct LineSample: View {
    let style: SeriesStyle
    var body: some View {
        Path { path in
            path.move(to: CGPoint(x: 0, y: 5))
            path.addLine(to: CGPoint(x: 34, y: 5))
        }
        .stroke(style.color, style: style.stroke)
        .frame(width: 34, height: 10)
        .accessibilityHidden(true)
    }
}

// MARK: - Qui a porté le tunnel

private struct TimelineBlock: View {
    let snapshot: StatsSnapshot
    let order: FallbackOrder

    private static let routeRow = String(localized: "Route maison")

    var body: some View {
        let series = ordered(snapshot.kinds, by: order)
        let rows = series + (snapshot.routeSpans.isEmpty ? [] : [Self.routeRow])
        Block(title: "Quelle connexion portait le tunnel") {
            Chart {
                ForEach(Array(snapshot.spans.enumerated()), id: \.offset) { _, span in
                    RuleMark(xStart: .value("Début", span.start), xEnd: .value("Fin", span.end), y: .value("Interface", span.series))
                        .lineStyle(StrokeStyle(lineWidth: span.carrier ? 9 : 2, lineCap: .butt))
                        .foregroundStyle(span.carrier ? Theme.accent : Theme.inactive)
                        .accessibilityLabel(span.carrier ? String(localized: "\(span.series), porte le tunnel")
                                                         : String(localized: "\(span.series), disponible"))
                }
                ForEach(Array(snapshot.routeSpans.enumerated()), id: \.offset) { _, span in
                    // En direct : trait épais plein. Par le hub : trait fin en tirets.
                    RuleMark(xStart: .value("Début", span.start), xEnd: .value("Fin", span.end), y: .value("Interface", Self.routeRow))
                        .lineStyle(StrokeStyle(lineWidth: span.route == .direct ? 6 : 2, lineCap: .butt, dash: span.route == .direct ? [] : [6, 3]))
                        .foregroundStyle(span.route == .direct ? Theme.cyan : Theme.indigo)
                        .accessibilityLabel(span.route == .direct ? String(localized: "Route maison, en direct")
                                                                  : String(localized: "Route maison, par le hub"))
                }
                ForEach(snapshot.marks) { mark in
                    PointMark(x: .value("Heure", mark.at), y: .value("Interface", mark.series))
                        .symbol {
                            Text(mark.symbol.rawValue).font(Theme.font(Theme.small, weight: .bold))
                                .foregroundStyle(mark.symbol == .failed ? Theme.red : Theme.text)
                        }
                        .accessibilityLabel(Text(verbatim: "\(mark.symbol.label), \(mark.series)"))
                }
            }
            .chartXScale(domain: snapshot.from...snapshot.to)
            .chartYScale(domain: rows)
            .chartYAxis {
                AxisMarks(position: .leading) { _ in
                    AxisValueLabel(centered: true).font(Theme.font(Theme.small)).foregroundStyle(Theme.text)
                }
            }
            .chartXAxis { timeAxis }
            .frame(height: CGFloat(rows.count) * 30 + 36)

            Text("Trait épais : porte le tunnel · trait fin : disponible · rien : absente ou non mesurée")
                .font(Theme.font(Theme.small)).foregroundStyle(Theme.secondary)
            Text("▲ bascule validée   ○ relance sur place   ✕ bascule ratée   ·   Route maison : trait épais en direct, tirets par le hub")
                .font(Theme.font(Theme.small)).foregroundStyle(Theme.secondary)
        }
    }
}

@AxisContentBuilder
private var timeAxis: some AxisContent {
    AxisMarks(values: .automatic(desiredCount: 6)) { _ in
        AxisGridLine().foregroundStyle(Theme.rule)
        AxisValueLabel().font(Theme.font(Theme.badge)).foregroundStyle(Theme.secondary)
    }
}

// MARK: - RTT vers le hub

private struct RttBlock: View {
    let snapshot: StatsSnapshot
    let order: FallbackOrder

    var body: some View {
        let series = ordered(snapshot.kinds, by: order)
        // D6 du 08/12 : un pic ne fixe plus l'échelle ; il est dessiné en haut, avec sa valeur.
        let ceiling = StatsPage.rttCeiling(plotted)
        Block(title: "Temps de réponse du tunnel") {
            if snapshot.curves.isEmpty && snapshot.tunnelCurves.isEmpty {
                Pending(text: "Aucun écho revenu sur cette période.")
            } else {
                Chart {
                    ForEach(snapshot.curves) { curve in
                        let style = SeriesStyle.of(snapshot.kinds[curve.series])
                        lines(curve, style: style, ceiling: ceiling)
                    }
                    ForEach(snapshot.tunnelCurves) { curve in
                        lines(curve, style: .tunnel, ceiling: ceiling)
                    }
                }
                .chartXScale(domain: snapshot.from...snapshot.to)
                .rttScale(ceiling)
                .chartYAxis {
                    AxisMarks(position: .leading) { value in
                        AxisGridLine().foregroundStyle(Theme.rule)
                        AxisValueLabel {
                            if let ms = value.as(Double.self) { Text("\(Int(ms)) ms") }
                        }
                        .font(Theme.font(Theme.badge)).foregroundStyle(Theme.secondary)
                    }
                }
                .chartXAxis { timeAxis }
                .frame(height: 220)

                HStack(spacing: 18) {
                    ForEach(series, id: \.self) { name in
                        HStack(spacing: 6) {
                            LineSample(style: .of(snapshot.kinds[name]))
                            Text(name)
                        }
                    }
                    HStack(spacing: 6) {
                        LineSample(style: .tunnel)
                        Text("par le tunnel")
                    }
                }
                .font(Theme.font(Theme.small)).foregroundStyle(Theme.secondary)
                Text(snapshot.period.usesHourly
                     ? "Médiane de chaque heure ; le trait pâle au-dessus est son 95ᵉ centile. Une heure sans mesure coupe la courbe."
                     : "RTT médian vers le hub, par cette interface. Une absence de mesure coupe la courbe.")
                    .font(Theme.font(Theme.small)).foregroundStyle(Theme.secondary)
                if ceiling != nil {
                    Text("↑ suivi d'un nombre : pic au-dessus de l'échelle, avec sa valeur en millisecondes.")
                        .font(Theme.font(Theme.small)).foregroundStyle(Theme.secondary)
                }
            }
        }
    }

    /// Toutes les valeurs dessinées, pour décider de l'échelle.
    private var plotted: [Double] {
        (snapshot.curves + snapshot.tunnelCurves).flatMap { curve in
            curve.samples.flatMap { sample in
                snapshot.period.usesHourly ? [sample.rttMs] + (sample.highMs.map { [$0] } ?? []) : [sample.rttMs]
            }
        }
    }

    /// Un morceau de courbe ; sur 7 j et 30 j, le 95ᵉ centile de l'heure en trait pâle au-dessus.
    /// `ceiling` : haut de l'échelle quand un pic l'écraserait ; la courbe s'y arrête et le pic y
    /// est marqué avec sa vraie valeur.
    @ChartContentBuilder
    private func lines(_ curve: StatsCurve, style: SeriesStyle, ceiling: Double?) -> some ChartContent {
        let top = ceiling ?? .infinity
        ForEach(Array(curve.samples.enumerated()), id: \.offset) { _, sample in
            LineMark(x: .value("Heure", sample.at), y: .value("RTT", min(sample.rttMs, top)), series: .value("Série", curve.id))
                .lineStyle(style.stroke)
                .foregroundStyle(style.color)
        }
        ForEach(Array(curve.samples.enumerated()), id: \.offset) { _, sample in
            if sample.rttMs > top {
                PointMark(x: .value("Heure", sample.at), y: .value("RTT", top))
                    .symbol {
                        Text(verbatim: "↑\(Int(sample.rttMs.rounded()))").font(Theme.font(Theme.badge, weight: .bold))
                            .foregroundStyle(style.color).offset(y: 9)
                    }
                    .accessibilityLabel("Pic de \(Int(sample.rttMs.rounded())) millisecondes, au-dessus de l'échelle")
            }
        }
        if curve.samples.count == 1, let only = curve.samples.first {
            // Un point isolé ne trace pas de ligne : on le montre quand même.
            PointMark(x: .value("Heure", only.at), y: .value("RTT", only.rttMs))
                .symbolSize(18).foregroundStyle(style.color)
        }
        if snapshot.period.usesHourly {
            ForEach(Array(curve.samples.enumerated()), id: \.offset) { _, sample in
                if let high = sample.highMs {
                    LineMark(x: .value("Heure", sample.at), y: .value("RTT", min(high, top)), series: .value("Série", curve.id + "#p95"))
                        .lineStyle(StrokeStyle(lineWidth: 1, dash: style.dash))
                        .foregroundStyle(style.color.opacity(0.35))
                }
            }
        }
    }
}

// MARK: - Par interface, 30 jours

private struct TableBlock: View {
    let snapshot: StatsSnapshot
    let order: FallbackOrder

    var body: some View {
        let rows = snapshot.table.sorted { (order.rank($0.kind), $0.series) < (order.rank($1.kind), $1.series) }
        // Un même service sous deux familles (le dock sur un Ethernet, puis sur un routeur mobile) :
        // la famille s'ajoute au nom.
        let twice = Dictionary(grouping: rows, by: \.series).filter { $0.value.count > 1 }.keys
        Block(title: "Par connexion · 30 jours") {
            Grid(alignment: .trailing, horizontalSpacing: 22, verticalSpacing: 6) {
                GridRow {
                    Text(verbatim: "").gridColumnAlignment(.leading)
                    Text("Disponible")
                    Text("Score")
                    Text("RTT p50 / p95")
                    Text("Perte")
                    Text("A porté")
                    Text("Bascules").gridColumnAlignment(.leading)
                }
                .font(Theme.font(Theme.small)).foregroundStyle(Theme.label)
                ForEach(rows) { row in
                    GridRow {
                        Text(verbatim: twice.contains(row.series) ? "\(row.series) · \(row.kind.label)" : row.series)
                        Text(StatsPage.percent(row.available))
                        Text(row.scoreMedian.map(String.init) ?? "—")
                        Text(verbatim: "\(StatsPage.milliseconds(row.rttP50Ms)) / \(StatsPage.milliseconds(row.rttP95Ms)) ms")
                        Text(StatsPage.loss(row.lossPct))
                        Text(StatsPage.percent(row.carried))
                        Text(StatsPage.switches(ok: row.switchesOK, failed: row.switchesFailed))
                    }
                }
            }
            Text(StatsPage.tunnelSentence(snapshot.tunnel))
            Text("Parts calculées sur les tours mesurés : l'app fermée ou le Mac en veille ne comptent ni pour ni contre. RTT : valeurs de l'heure médiane.")
                .font(Theme.font(Theme.small)).foregroundStyle(Theme.secondary)
        }
    }
}

private extension View {
    /// Échelle du RTT plafonnée quand un pic l'écraserait ; sinon celle que Charts choisit.
    @ViewBuilder
    func rttScale(_ ceiling: Double?) -> some View {
        if let ceiling { chartYScale(domain: 0...ceiling) } else { self }
    }
}

// MARK: - Matrice des sites (F8, lot 4)

/// Dernières mesures publiées par les sondes du hub et de la maison. Relue toutes les 5 s tant que
/// la page est affichée. Une mesure trop vieille n'est plus une mesure : « non mesuré », avec son âge.
private struct SitesBlock: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        Block(title: "Ce que voient les sondes") {
            TimelineView(.periodic(from: .now, by: 5)) { context in
                let rows = model.probeChannel.board.rows(now: context.date)
                VStack(alignment: .leading, spacing: 10) {
                    Text("Canal des sondes : \(model.probeChannel.state.displayLabel)")
                        .font(Theme.font(Theme.small)).foregroundStyle(Theme.secondary)
                    if rows.isEmpty {
                        Pending(text: "Aucune mesure reçue des sondes.")
                    } else {
                        Grid(alignment: .leading, horizontalSpacing: 18, verticalSpacing: 6) {
                            GridRow {
                                ForEach([String(localized: "Depuis"), String(localized: "Cible"), String(localized: "Ce que ça dit"),
                                         String(localized: "État"), "RTT", String(localized: "Mesure")], id: \.self) { title in
                                    Text(title).font(Theme.font(Theme.small)).foregroundStyle(Theme.label)
                                }
                            }
                            ForEach(rows) { row in
                                GridRow {
                                    Text(ProbeTargets.siteLabel(row.site, homeName: model.homeName, homeSite: model.probeHomeSite))
                                    Text(row.target)
                                    Text(ProbeTargets.meaning(site: row.site, target: row.target, homeSite: model.probeHomeSite) ?? "—").foregroundStyle(Theme.secondary)
                                    Text(VerdictText.reach(row.reach))
                                        .foregroundStyle(row.reach == .ko ? Theme.red : (row.reach == .ok ? Theme.green : Theme.secondary))
                                    Text(row.rttMs.map { "\(Int($0.rounded())) ms" } ?? "—").monospacedDigit()
                                    Text(VerdictText.age(row.age)).monospacedDigit()
                                        .foregroundStyle(row.isFresh ? Theme.secondary : Theme.amber)
                                }
                                .font(Theme.font(Theme.small))
                                .foregroundStyle(row.isFresh ? Theme.text : Theme.inactive)
                            }
                        }
                        Text("◉ répond · ✕ ne répond pas · — non mesuré (une mesure de plus de 2 minutes ne compte plus).")
                            .font(Theme.font(Theme.small)).foregroundStyle(Theme.secondary)
                    }
                }
            }
        }
    }
}

// MARK: - Historique des sites (F8, lot 5)

/// Résumés publiés par le service d'historique des sondes pour la période choisie (croquis C1 à C4
/// du 09/12, §7). Une ligne par cible ; ▸ ouvre
/// sa courbe. Redessiné toutes les 30 s pour qu'un résumé vieilli se signale (C3).
private struct SiteHistoryBlock: View {
    @Environment(AppModel.self) private var model
    let period: StatsPeriod
    @State private var selected: String?

    var body: some View {
        TimelineView(.periodic(from: .now, by: 30)) { context in
            let histories = model.probeChannel.board.histories(for: period)
            Block(title: "Historique des sondes · \(period.label)") {
                if histories.isEmpty {
                    Pending(text: "Historique : aucun résumé reçu.")
                } else {
                    Text(scope(histories))
                        .font(Theme.font(Theme.small)).foregroundStyle(Theme.secondary)
                    Grid(alignment: .leading, horizontalSpacing: 18, verticalSpacing: 6) {
                        GridRow {
                            ForEach(Array([String(localized: "Depuis"), String(localized: "Cible"), String(localized: "Ce que ça dit"),
                                           String(localized: "Réponses"), String(localized: "RTT médian"), "p95", "", ""].enumerated()),
                                    id: \.offset) { _, title in
                                Text(title).font(Theme.font(Theme.small)).foregroundStyle(Theme.label)
                            }
                        }
                        ForEach(histories) { history in
                            row(history, now: context.date)
                        }
                    }
                    if let history = histories.first(where: { $0.id == selected }) {
                        HistoryChart(history: history)
                    }
                    Text("◉ au moins 99 % de réponses · ◎ de 90 à 99 % · ✕ en dessous. Une case sans mesure laisse un trou.")
                        .font(Theme.font(Theme.small)).foregroundStyle(Theme.secondary)
                }
            }
        }
    }

    /// « Heures pleines, jusqu'à 12:00 » (24 h et au-delà) ou « Dernière heure, jusqu'à 12:04 » (1 h).
    private func scope(_ histories: [ProbeHistory]) -> String {
        guard let to = histories.map(\.to).max() else { return "" }
        let time = to.formatted(.dateTime.hour().minute())
        return period == .hour ? String(localized: "Dernière heure, jusqu'à \(time)") : String(localized: "Heures pleines, jusqu'à \(time)")
    }

    @ViewBuilder
    private func row(_ history: ProbeHistory, now: Date) -> some View {
        let open = selected == history.id
        GridRow {
            Text(ProbeTargets.siteLabel(history.site, homeName: model.homeName, homeSite: model.probeHomeSite))
            Text(history.target)
            Text(ProbeTargets.meaning(site: history.site, target: history.target, homeSite: model.probeHomeSite) ?? "—").foregroundStyle(Theme.secondary)
            if let share = history.answeredShare {
                let line = VerdictText.share(share)
                Text(line.text).foregroundStyle(Theme.color(for: line.tone)).monospacedDigit()
            } else {
                Text("— non mesuré").foregroundStyle(Theme.secondary)
            }
            Text(history.rttP50Ms.map { "\(Int($0.rounded())) ms" } ?? "—").monospacedDigit()
            // C4 : au-delà d'une heure, médiane et 95ᵉ centile sont approchés à partir des heures.
            Text((history.rttP95Ms.map { "\(Int($0.rounded())) ms" } ?? "—") + (history.exact ? "" : String(localized: " · approché")))
                .monospacedDigit()
            Text(VerdictText.historyStamp(history, now: now) ?? "").foregroundStyle(Theme.amber)
            Button { selected = open ? nil : history.id } label: { Text(verbatim: open ? "▾" : "▸") }
                .buttonStyle(.borderless)
                .accessibilityLabel(open ? "Fermer la courbe de \(history.target)" : "Ouvrir la courbe de \(history.target)")
        }
        .font(Theme.font(Theme.small))
    }
}

/// Courbe d'une cible (C1) : le RTT médian par case, coupé aux trous ; sous elle, la part de réponses
/// de chaque case (bande pleine = tout a répondu, creusée = pertes, absente = rien n'a été mesuré).
private struct HistoryChart: View {
    @Environment(AppModel.self) private var model
    let history: ProbeHistory

    var body: some View {
        let step = TimeInterval(max(history.bucketSeconds, 60))
        VStack(alignment: .leading, spacing: 6) {
            Text(verbatim: "\(ProbeTargets.siteLabel(history.site, homeName: model.homeName, homeSite: model.probeHomeSite)) → \(history.target)")
                .font(Theme.font(Theme.small, weight: .semibold)).foregroundStyle(Theme.text)
            if history.rttSegments.isEmpty {
                // Une cible mesurée par TCP ou HTTP n'a pas de RTT d'écho : ne pas dire qu'elle n'a
                // pas répondu quand elle a répondu.
                Pending(text: history.answered > 0
                        ? "Pas de courbe : cette cible est mesurée par une connexion (TCP ou HTTP), pas par un écho. Sa part de réponses est ci-dessous."
                        : "Aucune réponse sur cette période.")
            } else {
                Chart {
                    ForEach(Array(history.rttSegments.enumerated()), id: \.offset) { index, segment in
                        ForEach(Array(segment.enumerated()), id: \.offset) { _, bucket in
                            LineMark(x: .value("Heure", bucket.start.addingTimeInterval(step / 2)),
                                     y: .value("RTT", bucket.rttP50Ms ?? 0),
                                     series: .value("Morceau", index))
                                .lineStyle(SeriesStyle.tunnel.stroke)
                                .foregroundStyle(SeriesStyle.tunnel.color)
                        }
                        if segment.count == 1, let only = segment.first {
                            PointMark(x: .value("Heure", only.start.addingTimeInterval(step / 2)), y: .value("RTT", only.rttP50Ms ?? 0))
                                .symbolSize(18).foregroundStyle(SeriesStyle.tunnel.color)
                        }
                    }
                }
                .chartXScale(domain: history.from...history.to)
                .chartYAxis {
                    AxisMarks(position: .leading) { value in
                        AxisGridLine().foregroundStyle(Theme.rule)
                        AxisValueLabel {
                            if let ms = value.as(Double.self) { Text("\(Int(ms)) ms") }
                        }
                        .font(Theme.font(Theme.badge)).foregroundStyle(Theme.secondary)
                    }
                }
                .chartXAxis { timeAxis }
                .frame(height: 160)
            }
            Chart {
                ForEach(Array(history.buckets.enumerated()), id: \.offset) { _, bucket in
                    if let share = bucket.answeredShare {
                        RectangleMark(xStart: .value("Début", bucket.start), xEnd: .value("Fin", bucket.start.addingTimeInterval(step)),
                                      yStart: .value("Part", 0.0), yEnd: .value("Part", share))
                            .foregroundStyle(Theme.color(for: VerdictText.share(share).tone).opacity(0.7))
                            .accessibilityLabel(VerdictText.share(share).text)
                    }
                }
            }
            .chartXScale(domain: history.from...history.to)
            .chartYScale(domain: 0...1)
            .chartYAxis {
                AxisMarks(position: .leading, values: [0.0, 1.0]) { value in
                    AxisValueLabel {
                        if let share = value.as(Double.self) { Text((share >= 1 ? 1.0 : 0.0).formatted(.percent)) }
                    }
                    .font(Theme.font(Theme.badge)).foregroundStyle(Theme.secondary)
                }
            }
            .chartXAxis(.hidden)
            .frame(height: 44)
            Text("En haut : RTT médian par case de \(caseLabel(step)). En bas : part des tours qui ont répondu ; un creux est une perte, un vide une absence de mesure.")
                .font(Theme.font(Theme.small)).foregroundStyle(Theme.secondary)
        }
        .padding(.top, 6)
    }

    private func caseLabel(_ step: TimeInterval) -> String {
        if step >= 86400 { return String(localized: "un jour") }
        if step >= 3600 { return String(localized: "une heure") }
        return String(localized: "\(Int(step / 60)) min")
    }
}
