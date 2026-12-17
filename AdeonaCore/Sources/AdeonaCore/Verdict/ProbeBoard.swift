// SPDX-License-Identifier: AGPL-3.0-or-later
// Adeona — ce que disent les sondes (F8 lot 3). Les sondes du hub et de la maison
// publient leurs mesures en messages RETENUS sur `<préfixe>/<site>/measure/<cible>` (CDC §8.3).
// Ce tableau garde la dernière mesure de chaque cible et en tire
// l'étage 2 du verdict (`ProbeSight`).
//
// Un message retenu est servi par le broker même si la sonde est morte depuis des heures : c'est
// l'heure ÉCRITE DANS LE MESSAGE (`ts`, horloge de la sonde) qui date la mesure, jamais l'heure de
// réception. Plus vieux que `VerdictThresholds.probeFreshness` : la sonde est muette, la mesure
// ne compte plus.

import Foundation

/// Cibles de la sonde du VPS que le verdict lit (noms publiés par la sonde du hub).
public struct ProbeTargets: Sendable, Equatable {
    public var site = "vps"
    /// Site de la maison (`[Probes] HomeSite` du profil) ; les cibles qui la visent en dérivent.
    public var homeSite: String
    /// V→N : la maison par son tunnel vers le hub (écho vers son adresse dans le tunnel).
    public var homeTunnel: String { homeSite + "-tunnel" }
    /// V→N' : la maison par un autre chemin (tailnet).
    public var homeOther: String { homeSite + "-tailscale" }

    public static let defaultHomeSite = "home"
    public static let standard = ProbeTargets()
    public init(homeSite: String = ProbeTargets.defaultHomeSite) { self.homeSite = homeSite }

    /// Préfixe des sujets quand le profil n'en donne pas (`[Probes] Topics`, exemple publié).
    public static let defaultTopics = "probes"
}

/// Une mesure publiée par une sonde, réduite à ce que le verdict en lit.
public struct ProbeMeasure: Sendable, Equatable {
    public var site: String
    public var target: String
    /// Heure de la mesure, à l'horloge de la sonde (`ts`, format `2026-12-08T09:14:28Z`).
    public var date: Date
    public var reach: Reach
    /// Meilleur RTT de l'écho, s'il y en a eu un.
    public var rttMs: Double?

    /// Lit un message `<préfixe>/<site>/measure/<cible>` (préfixe : `[Probes] Topics` du profil).
    /// `nil` : autre sujet, ou message illisible (jamais une mesure inventée).
    public init?(topic: String, payload: Data, prefix: String = ProbeTargets.defaultTopics) {
        guard topic.hasPrefix(prefix + "/") else { return nil }
        let parts = topic.dropFirst(prefix.count + 1).split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard parts.count >= 3, !parts[0].isEmpty, parts[1] == "measure" else { return nil }
        guard let object = try? JSONSerialization.jsonObject(with: payload) as? [String: Any],
              let stamp = object["ts"] as? String, let date = try? Date(stamp, strategy: .iso8601) else { return nil }
        site = parts[0]
        target = parts[2...].joined(separator: "/")
        self.date = date

        // Même lecture que `answered()` de la sonde : une cible peut être mesurée de plusieurs
        // façons, elle répond si l'une d'elles répond.
        var verdicts: [Reach] = []
        let rtts = (object["rtt_ms"] as? [Any])?.compactMap { ($0 as? NSNumber)?.doubleValue } ?? []
        if let loss = (object["loss"] as? NSNumber)?.doubleValue {
            verdicts.append(rtts.isEmpty || loss > VerdictThresholds.lossKo ? .ko : .ok)
        }
        if object.keys.contains("tcp_ms") { verdicts.append(object["tcp_ms"] is NSNumber ? .ok : .ko) }
        if object.keys.contains("http_code") { verdicts.append(object["http_code"] is NSNumber ? .ok : .ko) }
        reach = verdicts.contains(.ok) ? .ok : (verdicts.isEmpty ? .unknown : .ko)
        rttMs = rtts.min()
    }
}

public struct ProbeBoard: Sendable, Equatable {
    /// Dernière mesure par « site/cible ».
    public private(set) var measures: [String: ProbeMeasure] = [:]
    /// Résumés de l'historique par « site/cible/période » (lot 5 ; `ProbeHistory.swift`).
    public internal(set) var histories: [String: ProbeHistory] = [:]
    public var targets: ProbeTargets
    /// Préfixe des sujets des sondes (`[Probes] Topics` du profil).
    public var topics: String

    public init(targets: ProbeTargets = .standard, topics: String = ProbeTargets.defaultTopics) {
        self.targets = targets
        self.topics = topics
    }

    /// Abonnement MQTT : tout ce que publient les sondes.
    public var topicFilter: String { topics + "/#" }

    /// Un message du broker. Rend `true` s'il a été retenu comme mesure. Une mesure plus ancienne
    /// que celle déjà connue est ignorée (le broker peut rejouer un retenu après un plus récent).
    @discardableResult
    public mutating func note(topic: String, payload: Data) -> Bool {
        guard let measure = ProbeMeasure(topic: topic, payload: payload, prefix: topics) else { return false }
        let key = measure.site + "/" + measure.target
        if let known = measures[key], known.date > measure.date { return false }
        measures[key] = measure
        return true
    }

    /// Tout oublier (canal perdu depuis longtemps : repartir de ce que le broker renverra).
    public mutating func reset() {
        measures = [:]
        histories = [:]
    }

    /// Mesure d'une cible si elle est fraîche, sinon `unknown`.
    public func reach(site: String, target: String, now: Date) -> Reach {
        guard let measure = measures[site + "/" + target],
              now.timeIntervalSince(measure.date) <= VerdictThresholds.probeFreshness else { return .unknown }
        return measure.reach
    }

    /// Âge de la mesure la plus récente d'un site ; `nil` si rien n'a jamais été lu de lui.
    public func age(site: String, now: Date) -> TimeInterval? {
        measures.values.filter { $0.site == site }.map { now.timeIntervalSince($0.date) }.min()
    }

    /// Étage 2 du verdict.
    public func sight(now: Date) -> ProbeSight {
        ProbeSight(vpsAge: age(site: targets.site, now: now),
                   vpsToHomeTunnel: reach(site: targets.site, target: targets.homeTunnel, now: now),
                   vpsToHomeOther: reach(site: targets.site, target: targets.homeOther, now: now))
    }
}
