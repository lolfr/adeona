// SPDX-License-Identifier: AGPL-3.0-or-later
// Adeona — score des interfaces (CDC F1, cadrage du 01/12).
//
// Le score dit si une interface JOINT BIEN LE HUB (T1) : latence et perte du chemin vers l'endpoint,
// mesurées par cette interface. Il ne dit rien du débit (T2) : un lien mobile à 40 ms sans perte
// vaut le Wi-Fi. Poids de la v1 (0,4 latence, 0,3 perte) sans sa part de débit, donc 4/7 et 3/7 ;
// seuils de la v1 (30 ms, 250 ms, 20 %).
//
// Le RTT varie beaucoup d'un écho à l'autre (20 à 94 ms sur le Wi-Fi en une seconde, mesuré le
// 01/12) : le score se calcule sur la MÉDIANE d'une fenêtre glissante de 10 minutes (T4).
// Valeurs pures : la sonde (app) fournit les tours, datés ; rien ici ne touche au réseau.

import Foundation

public struct ScoreConfig: Sendable, Equatable {
    /// Échos envoyés par tour et par interface.
    public var echoesPerRound: Int
    /// Un tour toutes les…
    public var interval: TimeInterval
    /// Fenêtre glissante des mesures.
    public var window: TimeInterval
    /// En dessous, pas de score (« — ») : trop peu pour une médiane.
    public var minRounds: Int
    /// RTT médian donnant la note de latence maximale, et celui donnant zéro.
    public var latencyGreatMs: Double
    public var latencyBadMs: Double
    /// Perte donnant une note de perte nulle.
    public var lossBadPct: Double

    public static let standard = ScoreConfig(echoesPerRound: 3, interval: 30, window: 600, minRounds: 3,
                                             latencyGreatMs: 30, latencyBadMs: 250, lossBadPct: 20)

    public init(echoesPerRound: Int, interval: TimeInterval, window: TimeInterval, minRounds: Int,
                latencyGreatMs: Double, latencyBadMs: Double, lossBadPct: Double) {
        self.echoesPerRound = echoesPerRound
        self.interval = interval
        self.window = window
        self.minRounds = minRounds
        self.latencyGreatMs = latencyGreatMs
        self.latencyBadMs = latencyBadMs
        self.lossBadPct = lossBadPct
    }
}

/// Un tour de sonde sur une interface : `sent` échos, les RTT de ceux qui sont revenus.
public struct ProbeRound: Sendable, Equatable {
    public var at: Date
    public var sent: Int
    public var rttMs: [Double]

    public init(at: Date, sent: Int, rttMs: [Double]) {
        self.at = at
        self.sent = sent
        self.rttMs = rttMs
    }
}

/// Ce que l'interface affiche pour une interface réseau.
public struct InterfaceMetrics: Sendable, Equatable {
    /// 0–100 ; `nil` tant qu'il y a moins de `minRounds` tours.
    public var score: Int?
    /// RTT médian de la fenêtre ; `nil` si aucun écho n'est revenu.
    public var rttMs: Double?
    /// Perte de la fenêtre, en pourcentage.
    public var lossPct: Double?
    /// Écart entre la médiane et le 90ᵉ centile.
    public var jitterMs: Double?
    public var rounds: Int
    /// RTT médian de chaque tour, du plus ancien au plus récent (`nil` = tour sans réponse) :
    /// la courbe « RTT sur 10 min ».
    public var history: [Double?]
    /// Le score a été relevé par le garde-fou « ICMP filtré » (voir `Scoreboard.metrics`).
    public var flooredByTunnel: Bool

    public init(score: Int?, rttMs: Double?, lossPct: Double?, jitterMs: Double?, rounds: Int, history: [Double?], flooredByTunnel: Bool = false) {
        self.score = score
        self.rttMs = rttMs
        self.lossPct = lossPct
        self.jitterMs = jitterMs
        self.rounds = rounds
        self.history = history
        self.flooredByTunnel = flooredByTunnel
    }
}

public enum InterfaceScore {
    /// Score 0–100 d'un RTT médian et d'une perte. Sans aucun écho revenu : 0.
    public static func score(medianRttMs: Double?, lossPct: Double, config: ScoreConfig = .standard) -> Int {
        guard let rtt = medianRttMs else { return 0 }
        let latency: Double
        if rtt <= config.latencyGreatMs {
            latency = 1
        } else if rtt >= config.latencyBadMs {
            latency = 0
        } else {
            latency = 1 - (rtt - config.latencyGreatMs) / (config.latencyBadMs - config.latencyGreatMs)
        }
        let loss = max(0, 1 - lossPct / config.lossBadPct)
        return Int((100 * (4.0 / 7 * latency + 3.0 / 7 * loss)).rounded())
    }

    public static func median(_ values: [Double]) -> Double? {
        percentile(values, 0.5)
    }

    /// Centile par interpolation linéaire entre les rangs.
    public static func percentile(_ values: [Double], _ fraction: Double) -> Double? {
        guard !values.isEmpty else { return nil }
        let sorted = values.sorted()
        let position = fraction * Double(sorted.count - 1)
        let lower = Int(position.rounded(.down)), upper = Int(position.rounded(.up))
        return sorted[lower] + (sorted[upper] - sorted[lower]) * (position - Double(lower))
    }

    /// Glyphe de sévérité d'une ligne d'interface (menu, Aperçu) : la forme d'abord.
    /// Seuils de la consigne (T3) ; ✕ pour un score de 0 ; avant toute mesure, ◎ si l'interface
    /// est utilisable, ○ sinon.
    public static func glyph(score: Int?, usable: Bool) -> String {
        guard usable else { return "○" }
        guard let score else { return "◎" }
        switch score {
        case 90...: return "◉"
        case 50..<90: return "◎"
        case 1..<50: return "○"
        default: return "✕"
        }
    }
}

/// Mesures de toutes les interfaces, sur la fenêtre glissante.
public struct Scoreboard: Sendable, Equatable {
    public var config: ScoreConfig
    private var rounds: [UInt32: [ProbeRound]] = [:]

    public init(config: ScoreConfig = .standard) {
        self.config = config
    }

    public mutating func record(_ round: ProbeRound, for interfaceIndex: UInt32) {
        rounds[interfaceIndex, default: []].append(round)
    }

    /// Oublie les mesures d'une interface qui vient de disparaître, même entre deux tours : revenue,
    /// elle refait ses preuves (essai du 12/12 : Wi-Fi coupé 20 s entre deux tours, retour fondé
    /// sur deux tours d'AVANT la coupure).
    public mutating func forget(_ interfaceIndex: UInt32) {
        rounds[interfaceIndex] = nil
    }

    /// Oublie ce qui est sorti de la fenêtre, et les interfaces qui n'existent plus.
    public mutating func prune(now: Date, keeping present: Set<UInt32>) {
        for index in Array(rounds.keys) {
            guard present.contains(index) else { rounds[index] = nil; continue }
            rounds[index]?.removeAll { now.timeIntervalSince($0.at) > config.window }
        }
    }

    public var interfaces: Set<UInt32> { Set(rounds.keys) }

    /// Nombre de derniers tours consécutifs sans aucune perte : la « fiabilité » que demande le
    /// retour automatique (`ReturnPolicy`). Zéro si le dernier tour a perdu un écho.
    public func trailingCleanRounds(for interfaceIndex: UInt32) -> Int {
        var count = 0
        for round in (rounds[interfaceIndex] ?? []).reversed() {
            guard round.sent > 0, round.rttMs.count == round.sent else { break }
            count += 1
        }
        return count
    }

    /// Mesures d'une interface. `tunnelRttMs` : RTT par le tunnel si cette interface le porte ET que
    /// le tunnel répond. C'est le garde-fou « ICMP filtré » (T6) : sur un réseau qui filtre le ping,
    /// le score tomberait à 0 alors que le tunnel passe ; on ne descend donc pas sous le score que
    /// donnerait ce RTT sans perte.
    public func metrics(for interfaceIndex: UInt32, tunnelRttMs: Double? = nil) -> InterfaceMetrics? {
        guard let recorded = rounds[interfaceIndex], !recorded.isEmpty else { return nil }
        let all = recorded.flatMap(\.rttMs)
        let sent = recorded.reduce(0) { $0 + $1.sent }
        let median = InterfaceScore.median(all)
        let loss = sent > 0 ? 100 * (1 - Double(all.count) / Double(sent)) : nil
        let jitter = median.flatMap { median in InterfaceScore.percentile(all, 0.9).map { $0 - median } }
        var score: Int? = recorded.count >= config.minRounds
            ? InterfaceScore.score(medianRttMs: median, lossPct: loss ?? 100, config: config) : nil
        var floored = false
        if let tunnelRttMs, let measured = score {
            let floor = InterfaceScore.score(medianRttMs: tunnelRttMs, lossPct: 0, config: config)
            if floor > measured {
                score = floor
                floored = true
            }
        }
        return InterfaceMetrics(score: score, rttMs: median, lossPct: loss, jitterMs: jitter, rounds: recorded.count,
                                history: recorded.map { InterfaceScore.median($0.rttMs) }, flooredByTunnel: floored)
    }
}
