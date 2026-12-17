// SPDX-License-Identifier: AGPL-3.0-or-later
// Adeona — statistiques, lot 2 : ce que la page affiche (consigne §6.3, croquis
// du 06/12, E1 à E5).
//
// Fonctions pures : du dépôt (échantillons de 30 s, agrégats horaires) et des événements vers les
// traits de la frise, les courbes de RTT et la table. La vue ne calcule rien.
//
// Règle commune : une absence de mesure est un TROU. Deux points séparés de plus de `gapFactor`
// pas ne sont jamais reliés, ni dans la frise ni dans les courbes.

import Foundation

public enum StatsPeriod: String, Sendable, CaseIterable, Identifiable {
    case hour, day, week, month

    public var id: String { rawValue }

    public var label: String {
        switch self {
        case .hour: return tr("1 h")
        case .day: return tr("24 h")
        case .week: return tr("7 j")
        case .month: return tr("30 j")
        }
    }

    public var duration: TimeInterval {
        switch self {
        case .hour: return 3600
        case .day: return 86400
        case .week: return 7 * 86400
        case .month: return 30 * 86400
        }
    }

    /// Écart entre deux points affichés : le tour de 30 s sur 1 h, 5 min sur 24 h (2 880 tours par
    /// série seraient illisibles et lents à dessiner), l'heure au-delà.
    public var step: TimeInterval {
        switch self {
        case .hour: return 30
        case .day: return 300
        case .week, .month: return 3600
        }
    }

    /// Lue dans les agrégats horaires (les échantillons ne sont gardés que 48 h).
    public var usesHourly: Bool { self == .week || self == .month }
}

/// Une interface à un instant affiché (un tour, un paquet de 5 min ou une heure).
public struct StatsPoint: Sendable, Equatable {
    public var at: Date
    /// Nom affiché du service réseau.
    public var series: String
    public var kind: InterfaceKind
    public var usable: Bool
    public var carrier: Bool
    public var rttMs: Double?
    /// Haut de la plage : maximum du paquet, ou p95 de l'heure.
    public var rttHighMs: Double?

    public init(at: Date, series: String, kind: InterfaceKind, usable: Bool, carrier: Bool, rttMs: Double?, rttHighMs: Double?) {
        self.at = at
        self.series = series
        self.kind = kind
        self.usable = usable
        self.carrier = carrier
        self.rttMs = rttMs
        self.rttHighMs = rttHighMs
    }
}

public struct TunnelPoint: Sendable, Equatable {
    public var at: Date
    public var rttMs: Double?
    public var rttHighMs: Double?
    public var route: StatsRoute?

    public init(at: Date, rttMs: Double?, rttHighMs: Double?, route: StatsRoute?) {
        self.at = at
        self.rttMs = rttMs
        self.rttHighMs = rttHighMs
        self.route = route
    }
}

/// Trait de la frise : l'interface est disponible de `start` à `end`, et porte ou non le tunnel.
public struct StatsSpan: Sendable, Equatable {
    public var series: String
    public var start: Date
    public var end: Date
    public var carrier: Bool
}

public struct RouteSpan: Sendable, Equatable {
    public var start: Date
    public var end: Date
    public var route: StatsRoute
}

/// Morceau de courbe sans trou. `id` distingue les morceaux d'une même série.
public struct StatsCurve: Sendable, Equatable, Identifiable {
    public struct Sample: Sendable, Equatable {
        public var at: Date
        public var rttMs: Double
        public var highMs: Double?
    }
    public var id: String
    public var series: String
    public var samples: [Sample]
}

public struct StatsMark: Sendable, Equatable, Identifiable {
    public enum Symbol: String, Sendable {
        /// Bascule validée, relance sur place, bascule ratée ou annulée.
        case switched = "▲", rebound = "○", failed = "✕"

        public var label: String {
            switch self {
            case .switched: return tr("bascule validée")
            case .rebound: return tr("relance sur place")
            case .failed: return tr("bascule ratée")
            }
        }
    }
    public var id: UUID
    public var at: Date
    public var series: String
    public var symbol: Symbol
}

public struct StatsTableRow: Sendable, Equatable, Identifiable {
    public var series: String
    public var kind: InterfaceKind
    /// Parts des tours mesurés (0 à 1), pas du temps calendaire (E3).
    public var available: Double
    public var carried: Double
    public var scoreMedian: Int?
    public var rttP50Ms: Double?
    public var rttP95Ms: Double?
    public var lossPct: Double?
    public var switchesOK: Int
    public var switchesFailed: Int

    public var id: String { "\(series)#\(kind.rawValue)" }
}

public struct TunnelSummary: Sendable, Equatable {
    /// Part des échos revenus, en pourcentage ; `nil` sans mesure.
    public var answeredPct: Double?
    public var rttMedianMs: Double?
    public var outages: Int
}

public enum StatsPage {
    /// Au-delà de ce nombre de pas sans point, c'est un trou.
    public static let gapFactor = 2.5

    // MARK: - Échelle du RTT

    /// Haut de l'échelle du graphe RTT quand un pic l'écraserait, sinon `nil` (échelle ordinaire).
    /// Défaut D6 du 08/12 : sur 1 h, un point à 950 ms (changement de réseau) fixait l'échelle à
    /// 1 000 ms et collait à l'axe tout le reste, entre 17 et 50 ms. Règle validée : le 95ᵉ centile
    /// × 1,5 ; ce qui dépasse est dessiné en haut du graphe avec sa valeur, jamais caché.
    /// Moins de 20 valeurs : pas de centile qui ait un sens, échelle ordinaire.
    public static func rttCeiling(_ values: [Double]) -> Double? {
        let sorted = values.filter { $0.isFinite && $0 >= 0 }.sorted()
        guard sorted.count >= 20, let top = sorted.last else { return nil }
        let p95 = sorted[Int((Double(sorted.count - 1) * 0.95).rounded(.down))]
        let ceiling = max(p95 * 1.5, 10)
        return top > ceiling ? ceiling : nil
    }

    // MARK: - Points

    /// Échantillons regroupés par paquets de `step` secondes. Dans un paquet : disponible si elle
    /// l'a été à un tour, porteuse si elle l'a été à la majorité des tours, RTT médian des tours.
    public static func points(samples: [InterfaceSample], step: TimeInterval) -> [StatsPoint] {
        struct Key: Hashable {
            var bucket: TimeInterval
            var series: String
        }
        let groups = Dictionary(grouping: samples) {
            Key(bucket: ($0.at.timeIntervalSince1970 / step).rounded(.down) * step, series: $0.service)
        }
        return groups.map { key, rows in
            let medians = rows.compactMap(\.rttMedianMs)
            return StatsPoint(at: Date(timeIntervalSince1970: key.bucket), series: key.series,
                              kind: rows.last?.kind ?? .other,
                              usable: rows.contains(where: \.usable),
                              carrier: rows.filter(\.carrier).count * 2 > rows.count,
                              rttMs: InterfaceScore.median(medians), rttHighMs: rows.compactMap(\.rttMaxMs).max())
        }
        .sorted { ($0.at, $0.series) < ($1.at, $1.series) }
    }

    /// Agrégats horaires. Deux familles d'un même service dans la même heure (le dock passé d'un
    /// réseau à l'autre) : la ligne qui a le plus de tours l'emporte.
    public static func points(hours: [InterfaceHour]) -> [StatsPoint] {
        struct Key: Hashable {
            var hour: Date
            var series: String
        }
        return Dictionary(grouping: hours) { Key(hour: $0.hour, series: $0.service) }.compactMap { key, rows in
            guard let main = rows.max(by: { $0.rounds < $1.rounds }) else { return nil }
            let rounds = rows.reduce(0) { $0 + $1.rounds }
            return StatsPoint(at: key.hour, series: key.series, kind: main.kind,
                              usable: rows.contains { $0.usableRounds > 0 },
                              carrier: rows.reduce(0) { $0 + $1.carrierRounds } * 2 > rounds,
                              rttMs: main.rttP50Ms, rttHighMs: main.rttP95Ms)
        }
        .sorted { ($0.at, $0.series) < ($1.at, $1.series) }
    }

    public static func tunnelPoints(samples: [TunnelSample], step: TimeInterval) -> [TunnelPoint] {
        Dictionary(grouping: samples) { ($0.at.timeIntervalSince1970 / step).rounded(.down) * step }.map { bucket, rows in
            let hub = rows.filter { $0.route == .hub }.count, direct = rows.filter { $0.route == .direct }.count
            return TunnelPoint(at: Date(timeIntervalSince1970: bucket),
                               rttMs: InterfaceScore.median(rows.compactMap(\.rttMedianMs)),
                               rttHighMs: rows.compactMap(\.rttMaxMs).max(),
                               route: hub + direct == 0 ? nil : (hub >= direct ? .hub : .direct))
        }
        .sorted { $0.at < $1.at }
    }

    public static func tunnelPoints(hours: [TunnelHour]) -> [TunnelPoint] {
        hours.sorted { $0.hour < $1.hour }.map {
            TunnelPoint(at: $0.hour, rttMs: $0.rttP50Ms, rttHighMs: $0.rttP95Ms,
                        route: $0.hubRounds + $0.directRounds == 0 ? nil : ($0.hubRounds >= $0.directRounds ? .hub : .direct))
        }
    }

    // MARK: - Frise

    /// Traits de la frise : les points consécutifs d'une série dans le même état sont fondus. Une
    /// interface inutilisable ne donne aucun trait ; un trou de mesure coupe le trait.
    public static func spans(_ points: [StatsPoint], step: TimeInterval) -> [StatsSpan] {
        var result: [StatsSpan] = []
        for (series, rows) in Dictionary(grouping: points, by: \.series).sorted(by: { $0.key < $1.key }) {
            var open: StatsSpan?
            for point in rows.sorted(by: { $0.at < $1.at }) {
                guard point.usable else {
                    // Mesurée et inutilisable : le trait s'arrête là, il ne saute pas par-dessus.
                    if let current = open { result.append(closing(current, before: point.at)) }
                    open = nil
                    continue
                }
                let end = point.at.addingTimeInterval(step)
                if var current = open, current.carrier == point.carrier,
                   point.at.timeIntervalSince(current.end) <= step * (gapFactor - 1) {
                    current.end = end
                    open = current
                } else {
                    if let current = open { result.append(closing(current, before: point.at)) }
                    open = StatsSpan(series: series, start: point.at, end: end, carrier: point.carrier)
                }
            }
            if let current = open { result.append(current) }
        }
        return result
    }

    /// Un trait ne déborde pas sur le suivant de la même série.
    private static func closing(_ span: StatsSpan, before next: Date) -> StatsSpan {
        var closed = span
        closed.end = min(span.end, next)
        return closed
    }

    public static func routeSpans(_ points: [TunnelPoint], step: TimeInterval) -> [RouteSpan] {
        var result: [RouteSpan] = []
        var open: RouteSpan?
        for point in points.sorted(by: { $0.at < $1.at }) {
            guard let route = point.route else { continue }
            let end = point.at.addingTimeInterval(step)
            if var current = open, current.route == route, point.at.timeIntervalSince(current.end) <= step * (gapFactor - 1) {
                current.end = end
                open = current
            } else {
                if var current = open {
                    current.end = min(current.end, point.at)
                    result.append(current)
                }
                open = RouteSpan(start: point.at, end: end, route: route)
            }
        }
        if let current = open { result.append(current) }
        return result
    }

    /// Série qui portait le tunnel à `date`, d'après la frise.
    public static func carrier(at date: Date, in spans: [StatsSpan]) -> String? {
        spans.first { $0.carrier && $0.start <= date && date < $0.end }?.series
    }

    /// Marques de la frise, depuis les événements structurés de la période. Une bascule se pose sur
    /// la ligne de son arrivée, une relance sur celle qui portait le tunnel. Un événement sans champ
    /// structuré (avant le 06/12) ou sans ligne connue ne donne pas de marque.
    public static func marks(events: [AppEvent], from: Date, to: Date, spans: [StatsSpan]) -> [StatsMark] {
        let known = Set(spans.map(\.series))
        return events.compactMap { event in
            guard event.date >= from, event.date < to, let nature = event.nature else { return nil }
            let symbol: StatsMark.Symbol
            let target: String?
            switch nature {
            case .switched:
                symbol = .switched
                target = event.detail?.to
            case .switchFailed:
                symbol = .failed
                target = event.detail?.to
            case .rebound:
                symbol = .rebound
                target = carrier(at: event.date, in: spans)
            default:
                return nil
            }
            guard let series = target, known.contains(series) else { return nil }
            return StatsMark(id: event.id, at: event.date, series: series, symbol: symbol)
        }
    }

    // MARK: - Courbes

    /// Courbes de RTT, coupées aux trous et aux points sans réponse.
    public static func curves(_ points: [StatsPoint], step: TimeInterval) -> [StatsCurve] {
        Dictionary(grouping: points, by: \.series).sorted { $0.key < $1.key }.flatMap { series, rows in
            pieces(rows.sorted { $0.at < $1.at }.map { ($0.at, $0.rttMs, $0.rttHighMs) }, series: series, step: step)
        }
    }

    public static func tunnelCurves(_ points: [TunnelPoint], step: TimeInterval, series: String = "par le tunnel") -> [StatsCurve] {
        pieces(points.sorted { $0.at < $1.at }.map { ($0.at, $0.rttMs, $0.rttHighMs) }, series: series, step: step)
    }

    private static func pieces(_ rows: [(Date, Double?, Double?)], series: String, step: TimeInterval) -> [StatsCurve] {
        var result: [StatsCurve] = []
        var current: [StatsCurve.Sample] = []
        func close() {
            if !current.isEmpty { result.append(StatsCurve(id: "\(series)#\(result.count)", series: series, samples: current)) }
            current = []
        }
        for (at, rtt, high) in rows {
            guard let rtt else { close(); continue }
            if let last = current.last, at.timeIntervalSince(last.at) > step * gapFactor { close() }
            current.append(StatsCurve.Sample(at: at, rttMs: rtt, highMs: high))
        }
        close()
        return result
    }

    // MARK: - Table

    /// Une ligne par service et par famille. `hours` : agrégats de la période (heures pleines, plus
    /// l'heure en cours calculée à la volée par l'appelant).
    /// Dénominateur des parts : le nombre de tours MESURÉS de la période, c'est-à-dire, heure par
    /// heure, le plus grand nombre de tours d'une ligne. Une interface débranchée n'a pas de ligne
    /// à ces tours-là : elle compte bien comme indisponible, sans qu'une app fermée y ajoute rien.
    public static func table(hours: [InterfaceHour], events: [AppEvent]) -> [StatsTableRow] {
        let measured = Dictionary(grouping: hours, by: \.hour).values.reduce(0) { $0 + ($1.map(\.rounds).max() ?? 0) }
        guard measured > 0 else { return [] }
        struct Key: Hashable {
            var series: String
            var kind: InterfaceKind
        }
        return Dictionary(grouping: hours) { Key(series: $0.service, kind: $0.kind) }.compactMap { key, rows in
            // Jamais utilisable sur la période (le dock vu sans adresse, classé sous une autre
            // famille) : pas de ligne.
            guard rows.contains(where: { $0.usableRounds > 0 }) else { return nil }
            let sent = rows.reduce(0) { $0 + $1.sent }, received = rows.reduce(0) { $0 + $1.received }
            let scores = rows.compactMap(\.scoreMedian).map(Double.init)
            return StatsTableRow(
                series: key.series, kind: key.kind,
                available: Double(rows.reduce(0) { $0 + $1.usableRounds }) / Double(measured),
                carried: Double(rows.reduce(0) { $0 + $1.carrierRounds }) / Double(measured),
                scoreMedian: InterfaceScore.median(scores).map { Int($0.rounded()) },
                rttP50Ms: InterfaceScore.median(rows.compactMap(\.rttP50Ms)),
                rttP95Ms: InterfaceScore.median(rows.compactMap(\.rttP95Ms)),
                lossPct: sent > 0 ? 100 * (1 - Double(received) / Double(sent)) : nil,
                switchesOK: events.filter { $0.nature == .switched && $0.detail?.to == key.series }.count,
                switchesFailed: events.filter { $0.nature == .switchFailed && $0.detail?.to == key.series }.count)
        }
        .sorted { ($0.series, $0.kind.rawValue) < ($1.series, $1.kind.rawValue) }
    }

    public static func tunnelSummary(hours: [TunnelHour], events: [AppEvent]) -> TunnelSummary {
        let sent = hours.reduce(0) { $0 + $1.sent }, received = hours.reduce(0) { $0 + $1.received }
        return TunnelSummary(answeredPct: sent > 0 ? 100 * Double(received) / Double(sent) : nil,
                             rttMedianMs: InterfaceScore.median(hours.compactMap(\.rttP50Ms)),
                             outages: events.filter { $0.nature == .outage }.count)
    }

    // MARK: - Textes

    public static func percent(_ share: Double) -> String {
        let value = 100 * share
        if value > 0, value < 1 { return "< 1 %" }
        return "\(Int(value.rounded())) %"
    }

    public static func loss(_ pct: Double?) -> String {
        guard let pct else { return "—" }
        return PlainText.decimal(pct, digits: 1) + " %"
    }

    public static func milliseconds(_ value: Double?) -> String {
        value.map { "\(Int($0.rounded()))" } ?? "—"
    }

    public static func switches(ok: Int, failed: Int) -> String {
        if ok == 0, failed == 0 { return "—" }
        var parts: [String] = []
        if ok > 0 { parts.append(tr("\(ok) ok")) }
        if failed > 0 { parts.append(failed == 1 ? tr("1 ratée") : tr("\(failed) ratées")) }
        return parts.joined(separator: " · ")
    }

    /// Phrase de synthèse du tunnel, sous la table.
    public static func tunnelSentence(_ summary: TunnelSummary) -> String {
        guard let answered = summary.answeredPct else { return tr("Tunnel : aucune mesure sur la période.") }
        let share = PlainText.decimal(answered, digits: 1) + " %"
        let rtt = summary.rttMedianMs.map { tr(" · médiane \(Int($0.rounded())) ms") } ?? ""
        let outages = summary.outages == 0 ? tr("aucune panne") : summary.outages == 1 ? tr("1 panne") : tr("\(summary.outages) pannes")
        return tr("Tunnel : \(share) des échos revenus\(rtt) · \(outages)")
    }
}
