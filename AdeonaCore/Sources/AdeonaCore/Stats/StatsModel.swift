// SPDX-License-Identifier: AGPL-3.0-or-later
// Adeona — statistiques, lot 1 : ce qui s'enregistre (CDC F4 et §10, cadrage
// du 06/12, T1 à T7).
//
// Valeurs pures : un échantillon par interface et un pour le tunnel à chaque tour de 30 s, leur
// agrégat par heure, et la rétention. Le dépôt SQLite est dans `StatsStore`.
//
// Une interface se suit dans le temps par le NOM AFFICHÉ de son service réseau (T2) : l'index
// change au rebranchement, le nom BSD parfois aussi. La famille est enregistrée à chaque tour : le
// même dock est « Ethernet » sur un réseau filaire et « Routeur mobile » sur un routeur 5G.

import Foundation

/// Une interface, à un tour de mesure.
public struct InterfaceSample: Sendable, Equatable {
    public var at: Date
    /// Nom affiché du service réseau (« Wi-Fi », « iPhone USB ») : l'identité de la série.
    public var service: String
    /// Nom BSD à cet instant (`en0`), pour information.
    public var bsdName: String
    public var kind: InterfaceKind
    /// Active avec une adresse IPv4 : elle pouvait porter le tunnel.
    public var usable: Bool
    /// Elle portait le tunnel.
    public var carrier: Bool
    /// Échos envoyés vers le hub par cette interface, et revenus. Zéro si elle n'a pas été sondée.
    public var sent: Int
    public var received: Int
    public var rttMinMs: Double?
    public var rttMedianMs: Double?
    public var rttMaxMs: Double?
    /// Score affiché à cet instant (fenêtre de 10 min) ; `nil` s'il n'y en avait pas encore.
    public var score: Int?

    public init(at: Date, service: String, bsdName: String, kind: InterfaceKind, usable: Bool, carrier: Bool,
                sent: Int, received: Int, rttMinMs: Double?, rttMedianMs: Double?, rttMaxMs: Double?, score: Int?) {
        self.at = at
        self.service = service
        self.bsdName = bsdName
        self.kind = kind
        self.usable = usable
        self.carrier = carrier
        self.sent = sent
        self.received = received
        self.rttMinMs = rttMinMs
        self.rttMedianMs = rttMedianMs
        self.rttMaxMs = rttMaxMs
        self.score = score
    }

    /// Depuis un tour de la sonde du score. `round` : `nil` si l'interface n'a pas été sondée
    /// (inutilisable, ou tunnel non configuré).
    public init(info: InterfaceInfo, round: ProbeRound?, carrier: Bool, score: Int?, at: Date) {
        let rtts = round?.rttMs ?? []
        self.init(at: at, service: info.displayName, bsdName: info.name, kind: info.kind, usable: info.isUsable,
                  carrier: carrier, sent: round?.sent ?? 0, received: rtts.count,
                  rttMinMs: rtts.min(), rttMedianMs: InterfaceScore.median(rtts), rttMaxMs: rtts.max(), score: score)
    }
}

/// Par où part le trafic vers la maison.
public enum StatsRoute: String, Sendable, Equatable {
    case direct, hub
}

/// Le tunnel, sur un tour de 30 s : les échos de la surveillance résumés (T3).
public struct TunnelSample: Sendable, Equatable {
    public var at: Date
    /// Service réseau qui portait le tunnel à la fin du tour, s'il est connu.
    public var carrierService: String?
    public var sent: Int
    public var received: Int
    public var rttMedianMs: Double?
    public var rttMaxMs: Double?
    /// `nil` quand l'extension ne l'a pas dit.
    public var route: StatsRoute?

    public init(at: Date, carrierService: String?, sent: Int, received: Int, rttMedianMs: Double?, rttMaxMs: Double?, route: StatsRoute?) {
        self.at = at
        self.carrierService = carrierService
        self.sent = sent
        self.received = received
        self.rttMedianMs = rttMedianMs
        self.rttMaxMs = rttMaxMs
        self.route = route
    }
}

/// Accumule les échos de la surveillance (un toutes les 2 s) entre deux tours.
public struct TunnelWindow: Sendable, Equatable {
    private var echoes: [Double?] = []

    public init() {}

    /// Un écho : son RTT, ou `nil` s'il est perdu.
    public mutating func note(_ rttMs: Double?) {
        echoes.append(rttMs)
    }

    /// Le résumé du tour, puis la fenêtre repart de zéro. `nil` si aucun écho n'a été envoyé
    /// (tunnel coupé, surveillance en pause) : pas de ligne, donc un trou, jamais un zéro.
    public mutating func flush(at: Date, carrierService: String?, route: StatsRoute?) -> TunnelSample? {
        defer { echoes.removeAll() }
        guard !echoes.isEmpty else { return nil }
        let rtts = echoes.compactMap { $0 }
        return TunnelSample(at: at, carrierService: carrierService, sent: echoes.count, received: rtts.count,
                            rttMedianMs: InterfaceScore.median(rtts), rttMaxMs: rtts.max(), route: route)
    }
}

/// Une interface sur une heure pleine. Les centiles sont ceux des RTT MÉDIANS des tours de l'heure
/// (les échos un à un ne sont pas conservés).
public struct InterfaceHour: Sendable, Equatable {
    /// Début de l'heure, UTC.
    public var hour: Date
    public var service: String
    public var kind: InterfaceKind
    public var rounds: Int
    public var usableRounds: Int
    public var carrierRounds: Int
    public var sent: Int
    public var received: Int
    public var rttP50Ms: Double?
    public var rttP95Ms: Double?
    public var rttMaxMs: Double?
    public var scoreMedian: Int?

    public init(hour: Date, service: String, kind: InterfaceKind, rounds: Int, usableRounds: Int, carrierRounds: Int,
                sent: Int, received: Int, rttP50Ms: Double?, rttP95Ms: Double?, rttMaxMs: Double?, scoreMedian: Int?) {
        self.hour = hour
        self.service = service
        self.kind = kind
        self.rounds = rounds
        self.usableRounds = usableRounds
        self.carrierRounds = carrierRounds
        self.sent = sent
        self.received = received
        self.rttP50Ms = rttP50Ms
        self.rttP95Ms = rttP95Ms
        self.rttMaxMs = rttMaxMs
        self.scoreMedian = scoreMedian
    }

    /// Perte de l'heure, en pourcentage ; `nil` si rien n'a été envoyé.
    public var lossPct: Double? {
        sent > 0 ? 100 * (1 - Double(received) / Double(sent)) : nil
    }
}

/// Le tunnel sur une heure pleine.
public struct TunnelHour: Sendable, Equatable {
    public var hour: Date
    public var rounds: Int
    public var sent: Int
    public var received: Int
    public var rttP50Ms: Double?
    public var rttP95Ms: Double?
    public var rttMaxMs: Double?
    /// Tours où la maison était jointe par le hub, et en direct.
    public var hubRounds: Int
    public var directRounds: Int

    public init(hour: Date, rounds: Int, sent: Int, received: Int, rttP50Ms: Double?, rttP95Ms: Double?, rttMaxMs: Double?,
                hubRounds: Int, directRounds: Int) {
        self.hour = hour
        self.rounds = rounds
        self.sent = sent
        self.received = received
        self.rttP50Ms = rttP50Ms
        self.rttP95Ms = rttP95Ms
        self.rttMaxMs = rttMaxMs
        self.hubRounds = hubRounds
        self.directRounds = directRounds
    }

    public var lossPct: Double? {
        sent > 0 ? 100 * (1 - Double(received) / Double(sent)) : nil
    }
}

public enum StatsRollup {
    /// Début de l'heure UTC qui contient `date`.
    public static func hourStart(_ date: Date) -> Date {
        Date(timeIntervalSince1970: (date.timeIntervalSince1970 / 3600).rounded(.down) * 3600)
    }

    /// Agrégats par heure, service et famille, dans l'ordre (heure, service, famille).
    public static func interfaceHours(_ samples: [InterfaceSample]) -> [InterfaceHour] {
        struct Key: Hashable {
            var hour: Date
            var service: String
            var kind: InterfaceKind
        }
        let groups = Dictionary(grouping: samples) { Key(hour: hourStart($0.at), service: $0.service, kind: $0.kind) }
        return groups.map { key, rows in
            let medians = rows.compactMap(\.rttMedianMs)
            let scores = rows.compactMap(\.score).map(Double.init)
            return InterfaceHour(
                hour: key.hour, service: key.service, kind: key.kind,
                rounds: rows.count,
                usableRounds: rows.filter(\.usable).count,
                carrierRounds: rows.filter(\.carrier).count,
                sent: rows.reduce(0) { $0 + $1.sent },
                received: rows.reduce(0) { $0 + $1.received },
                rttP50Ms: InterfaceScore.percentile(medians, 0.5),
                rttP95Ms: InterfaceScore.percentile(medians, 0.95),
                rttMaxMs: rows.compactMap(\.rttMaxMs).max(),
                scoreMedian: InterfaceScore.median(scores).map { Int($0.rounded()) })
        }
        .sorted { ($0.hour, $0.service, $0.kind.rawValue) < ($1.hour, $1.service, $1.kind.rawValue) }
    }

    /// Agrégats du tunnel par heure, dans l'ordre.
    public static func tunnelHours(_ samples: [TunnelSample]) -> [TunnelHour] {
        Dictionary(grouping: samples) { hourStart($0.at) }.map { hour, rows in
            let medians = rows.compactMap(\.rttMedianMs)
            return TunnelHour(
                hour: hour, rounds: rows.count,
                sent: rows.reduce(0) { $0 + $1.sent },
                received: rows.reduce(0) { $0 + $1.received },
                rttP50Ms: InterfaceScore.percentile(medians, 0.5),
                rttP95Ms: InterfaceScore.percentile(medians, 0.95),
                rttMaxMs: rows.compactMap(\.rttMaxMs).max(),
                hubRounds: rows.filter { $0.route == .hub }.count,
                directRounds: rows.filter { $0.route == .direct }.count)
        }
        .sorted { $0.hour < $1.hour }
    }
}

/// Durées de conservation (CDC §10, T4).
public struct StatsRetention: Sendable, Equatable {
    /// Échantillons de 30 s.
    public var raw: TimeInterval
    /// Agrégats horaires.
    public var hourly: TimeInterval
    /// Événements (bascules, pannes, routes).
    public var events: TimeInterval

    public static let standard = StatsRetention(raw: 48 * 3600, hourly: 90 * 86400, events: 365 * 86400)

    public init(raw: TimeInterval, hourly: TimeInterval, events: TimeInterval) {
        self.raw = raw
        self.hourly = hourly
        self.events = events
    }
}

extension AppEvent {
    /// Retire d'un fichier d'événements (une ligne JSON par événement) ceux qui ont dépassé la
    /// rétention. Une ligne ILLISIBLE est gardée telle quelle : elle peut venir d'une version plus
    /// récente, et l'effacer détruirait un historique qu'on ne sait plus refaire.
    /// Rend `nil` si rien n'est à retirer (le fichier n'a pas à être réécrit).
    public static func pruned(lines: [String], olderThan limit: Date) -> [String]? {
        let decoder = JSONDecoder()
        let kept = lines.filter { line in
            guard let event = try? decoder.decode(AppEvent.self, from: Data(line.utf8)) else { return true }
            return event.date >= limit
        }
        return kept.count == lines.count ? nil : kept
    }
}
