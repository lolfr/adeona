// SPDX-License-Identifier: AGPL-3.0-or-later
// Adeona — statistiques, lot 2 : une lecture du dépôt pour la page (croquis du 06/12).
// Tout ce que la page affiche pour une période, calculé en une fois. Coût : quelques millisecondes.

import Foundation

public struct StatsSnapshot: Sendable, Equatable {
    public var period: StatsPeriod
    public var from: Date
    public var to: Date
    /// Première mesure du dépôt ; `nil` s'il est vide.
    public var firstMeasure: Date?
    /// Dernier tour enregistré.
    public var lastMeasure: Date?
    public var spans: [StatsSpan]
    public var routeSpans: [RouteSpan]
    public var marks: [StatsMark]
    public var curves: [StatsCurve]
    public var tunnelCurves: [StatsCurve]
    /// Famille de chaque série (la plus récente), pour l'ordre et le style du trait.
    public var kinds: [String: InterfaceKind]
    /// Table et synthèse : toujours sur 30 jours.
    public var table: [StatsTableRow]
    public var tunnel: TunnelSummary

    /// Le dépôt ne contient rien du tout.
    public var isEmpty: Bool { firstMeasure == nil }
    /// La période demandée remonte plus loin que les mesures.
    public var isPartial: Bool { firstMeasure.map { $0 > from.addingTimeInterval(period.step) } ?? false }
}

extension StatsStore {
    /// Durée de la table « par interface ».
    public static let tableDuration: TimeInterval = 30 * 86400

    public func snapshot(period: StatsPeriod, now: Date, events: [AppEvent]) throws -> StatsSnapshot {
        let from = now.addingTimeInterval(-period.duration)
        let tableFrom = now.addingTimeInterval(-Self.tableDuration)

        // Heures pas encore agrégées (l'heure en cours, et celles d'avant le prochain entretien) :
        // calculées à la volée depuis les échantillons, pour que la page ne retarde jamais.
        let (lastInterfaceHour, lastTunnelHour) = try lastAggregatedHours()
        let liveInterface = StatsRollup.interfaceHours(
            try interfaceSamples(from: lastInterfaceHour.map { $0.addingTimeInterval(3600) } ?? .distantPast, to: now))
        let liveTunnel = StatsRollup.tunnelHours(
            try tunnelSamples(from: lastTunnelHour.map { $0.addingTimeInterval(3600) } ?? .distantPast, to: now))
        let tableHours = try interfaceHours(from: tableFrom, to: now) + liveInterface.filter { $0.hour >= StatsRollup.hourStart(tableFrom) }
        let tableTunnel = try tunnelHours(from: tableFrom, to: now) + liveTunnel.filter { $0.hour >= StatsRollup.hourStart(tableFrom) }

        let points: [StatsPoint], tunnelPoints: [TunnelPoint]
        if period.usesHourly {
            let start = StatsRollup.hourStart(from)
            points = StatsPage.points(hours: tableHours.filter { $0.hour >= start })
            tunnelPoints = StatsPage.tunnelPoints(hours: tableTunnel.filter { $0.hour >= start })
        } else {
            points = StatsPage.points(samples: try interfaceSamples(from: from, to: now), step: period.step)
            tunnelPoints = StatsPage.tunnelPoints(samples: try tunnelSamples(from: from, to: now), step: period.step)
        }

        let spans = StatsPage.spans(points, step: period.step)
        var kinds: [String: InterfaceKind] = [:]
        for point in points { kinds[point.series] = point.kind }
        let recent = events.filter { $0.date >= tableFrom && $0.date < now }
        let (first, last) = try measureBounds()
        return StatsSnapshot(
            period: period, from: from, to: now, firstMeasure: first, lastMeasure: last,
            spans: spans,
            routeSpans: StatsPage.routeSpans(tunnelPoints, step: period.step),
            marks: StatsPage.marks(events: events, from: from, to: now, spans: spans),
            curves: StatsPage.curves(points, step: period.step),
            tunnelCurves: StatsPage.tunnelCurves(tunnelPoints, step: period.step),
            kinds: kinds,
            table: StatsPage.table(hours: tableHours, events: recent),
            tunnel: StatsPage.tunnelSummary(hours: tableTunnel, events: recent))
    }
}
