// SPDX-License-Identifier: AGPL-3.0-or-later
// Adeona — historique des sites (F8 lot 5, lot 3 : l'affichage). Cadrage
// du 09/12, S6 et croquis C1 à C4.
//
// Le service d'historique des sondes publie en messages
// RETENUS, par cible et par période, un résumé et une série :
//     <préfixe>/history/<site>/<cible>/<1h|24h|7d|30d>
// Un message VIDE efface le résumé (cible retirée). L'app ne fait que lire : son compte n'a aucun
// droit d'écriture (S3).
//
// Une case de la série sans aucun tour (`rounds == 0`) est un TROU, jamais un zéro.

import Foundation

/// Seuils de l'affichage de l'historique (C2, C3). Valeurs de départ, à revoir après un mois.
public enum ProbeHistoryThresholds {
    /// ◉ à partir de cette part de réponses.
    public static let shareGood = 0.99
    /// ◎ à partir de celle-ci, ✕ en dessous.
    public static let shareFair = 0.90
    /// Un résumé plus vieux est signalé (« résumé du HH:MM ») : le service se tait.
    public static let staleAfter: TimeInterval = 15 * 60
}

extension StatsPeriod {
    /// Nom de la période dans les sujets du service.
    public var probeHistoryKey: String {
        switch self {
        case .hour: return "1h"
        case .day: return "24h"
        case .week: return "7d"
        case .month: return "30d"
        }
    }

    public init?(probeHistoryKey: String) {
        guard let period = StatsPeriod.allCases.first(where: { $0.probeHistoryKey == probeHistoryKey }) else { return nil }
        self = period
    }
}

/// Le résumé d'une cible sur une période.
public struct ProbeHistory: Sendable, Equatable, Identifiable {
    public struct Bucket: Sendable, Equatable {
        public var start: Date
        public var rounds: Int
        public var answered: Int
        public var rttP50Ms: Double?

        /// Part de réponses ; `nil` pour une case sans aucun tour (un trou).
        public var answeredShare: Double? { rounds > 0 ? Double(answered) / Double(rounds) : nil }
    }

    public var site: String
    public var target: String
    public var period: StatsPeriod
    /// Heure de publication par le service (`ts`).
    public var publishedAt: Date
    public var from: Date
    public var to: Date
    public var bucketSeconds: Int
    public var rounds: Int
    public var answered: Int
    public var rttP50Ms: Double?
    public var rttP95Ms: Double?
    /// Vrai sur 1 h (calculé sur les tours) ; faux au-delà (approché à partir des heures, C4).
    public var exact: Bool
    public var buckets: [Bucket]

    public var id: String { site + "/" + target }

    public var answeredShare: Double? { rounds > 0 ? Double(answered) / Double(rounds) : nil }

    /// Morceaux continus de la courbe du RTT (C1) : une case sans RTT (trou, ou rien n'a répondu)
    /// coupe la courbe au lieu de la relier par-dessus.
    public var rttSegments: [[Bucket]] {
        var segments: [[Bucket]] = []
        var current: [Bucket] = []
        for bucket in buckets {
            if bucket.rttP50Ms != nil {
                current.append(bucket)
            } else if !current.isEmpty {
                segments.append(current)
                current = []
            }
        }
        if !current.isEmpty { segments.append(current) }
        return segments
    }

    /// `(site, cible, période)` d'un sujet d'historique ; `nil` pour tout autre sujet.
    public static func key(topic: String, prefix: String = ProbeTargets.defaultTopics)
        -> (site: String, target: String, period: StatsPeriod)? {
        let topicPrefix = prefix + "/history/"
        guard topic.hasPrefix(topicPrefix) else { return nil }
        let parts = topic.dropFirst(topicPrefix.count).split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard parts.count >= 3, !parts[0].isEmpty, let period = StatsPeriod(probeHistoryKey: parts[parts.count - 1]) else { return nil }
        let target = parts[1..<(parts.count - 1)].joined(separator: "/")
        guard !target.isEmpty else { return nil }
        return (parts[0], target, period)
    }

    /// Lit un résumé. `nil` : autre sujet, message vide ou illisible (jamais un résumé inventé).
    public init?(topic: String, payload: Data, prefix: String = ProbeTargets.defaultTopics) {
        guard let key = Self.key(topic: topic, prefix: prefix),
              let object = try? JSONSerialization.jsonObject(with: payload) as? [String: Any],
              let published = Self.date(object["ts"]), let from = Self.date(object["from"]), let to = Self.date(object["to"]),
              let rounds = (object["rounds"] as? NSNumber)?.intValue, let answered = (object["answered"] as? NSNumber)?.intValue,
              let series = object["series"] as? [[Any]] else { return nil }
        site = key.site
        target = key.target
        period = key.period
        publishedAt = published
        self.from = from
        self.to = to
        bucketSeconds = (object["bucket_s"] as? NSNumber)?.intValue ?? 0
        self.rounds = rounds
        self.answered = answered
        rttP50Ms = (object["rtt_p50_ms"] as? NSNumber)?.doubleValue
        rttP95Ms = (object["rtt_p95_ms"] as? NSNumber)?.doubleValue
        exact = (object["exact"] as? Bool) ?? false
        buckets = series.compactMap { item in
            guard item.count >= 4, let start = Self.date(item[0]),
                  let rounds = (item[1] as? NSNumber)?.intValue, let answered = (item[2] as? NSNumber)?.intValue else { return nil }
            return Bucket(start: start, rounds: rounds, answered: answered, rttP50Ms: (item[3] as? NSNumber)?.doubleValue)
        }
    }

    private static func date(_ value: Any?) -> Date? {
        guard let stamp = value as? String else { return nil }
        return try? Date(stamp, strategy: .iso8601)
    }
}

extension ProbeBoard {
    /// Un message d'historique. Rend `true` s'il a changé quelque chose (ajout, mise à jour ou
    /// effacement). Un résumé plus ancien que celui déjà connu est ignoré.
    @discardableResult
    public mutating func noteHistory(topic: String, payload: Data) -> Bool {
        guard let key = ProbeHistory.key(topic: topic, prefix: topics) else { return false }
        let slot = key.site + "/" + key.target + "/" + key.period.probeHistoryKey
        if payload.isEmpty {
            return histories.removeValue(forKey: slot) != nil
        }
        guard let history = ProbeHistory(topic: topic, payload: payload, prefix: topics) else { return false }
        if let known = histories[slot], known.publishedAt > history.publishedAt { return false }
        histories[slot] = history
        return true
    }

    /// Les résumés d'une période, par site puis par cible.
    public func histories(for period: StatsPeriod) -> [ProbeHistory] {
        histories.values.filter { $0.period == period }.sorted { ($0.site, $0.target) < ($1.site, $1.target) }
    }
}

extension VerdictText {
    /// « ◉ 99,8 % », « ◎ 95,0 % », « ✕ 41,0 % » — le glyphe d'abord (C2).
    public static func share(_ share: Double) -> LineText {
        let value = 100 * share
        let text = value >= 99.95 ? "100 %" : PlainText.decimal(value, digits: 1) + " %"
        if share >= ProbeHistoryThresholds.shareGood { return LineText("◉ " + text, .good) }
        if share >= ProbeHistoryThresholds.shareFair { return LineText("◎ " + text, .warning) }
        return LineText("✕ " + text, .bad)
    }

    /// « résumé du 09:12 » quand le résumé a plus de 15 minutes (C3) ; `nil` s'il est frais.
    public static func historyStamp(_ history: ProbeHistory, now: Date, timeZone: TimeZone = .current) -> String? {
        guard now.timeIntervalSince(history.publishedAt) > ProbeHistoryThresholds.staleAfter else { return nil }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let parts = calendar.dateComponents([.hour, .minute], from: history.publishedAt)
        let hour = String(format: "%02d", parts.hour ?? 0), minute = String(format: "%02d", parts.minute ?? 0)
        return tr("résumé du \(hour):\(minute)")
    }
}
