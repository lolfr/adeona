// SPDX-License-Identifier: AGPL-3.0-or-later
// Adeona — retour automatique du tunnel vers l'interface préférée (mode Suivi).
// Cadrage du 02/12, lot 2a.
//
// Né de l'essai de terrain du 02/12 : Wi-Fi coupé, repli sur l'iPhone ; Wi-Fi rallumé, le tunnel
// restait sur le forfait jusqu'à un clic. Règle : quand une interface MIEUX CLASSÉE dans l'ordre
// de repli que celle qui porte le tunnel est redevenue fiable, le tunnel y retourne.
//
// - « fiable » : ses derniers tours de mesure du score sont tous sans perte (3 tours = 90 s) ;
// - anti-rebond : une panne dans les 5 minutes qui suivent un retour double l'exigence
//   (3, 6, 12 tours, plafond 18 = 9 min ; les mesures ne couvrent que 10 minutes) ; elle revient
//   à 3 après 30 minutes sans panne ;
// - un retour raté compte comme une panne, et aucun autre n'est tenté avant le délai exigé ;
// - un choix manuel suspend le retour jusqu'à la prochaine panne ou au changement de mode.
//
// Valeur pure : l'appelant fournit les interfaces, les mesures et l'heure.
//
// Limite connue : sur un réseau qui filtre le ping, l'interface n'est jamais « fiable » et le
// tunnel n'y retourne pas seul. Le clic reste possible.

import Foundation

public struct ReturnConfig: Sendable, Equatable {
    /// Tours sans perte exigés en régime normal.
    public var baseRounds: Int
    /// Plafond de l'exigence après des rebonds.
    public var maxRounds: Int
    /// Durée d'un tour de mesure (celle du score).
    public var roundSeconds: TimeInterval
    /// Une panne dans ce délai après un retour double l'exigence.
    public var reboundSeconds: TimeInterval
    /// Sans panne pendant ce délai, l'exigence revient à `baseRounds`.
    public var calmSeconds: TimeInterval

    public static let standard = ReturnConfig(baseRounds: 3, maxRounds: 18, roundSeconds: 30,
                                              reboundSeconds: 300, calmSeconds: 1800)

    public init(baseRounds: Int, maxRounds: Int, roundSeconds: TimeInterval, reboundSeconds: TimeInterval, calmSeconds: TimeInterval) {
        self.baseRounds = baseRounds
        self.maxRounds = maxRounds
        self.roundSeconds = roundSeconds
        self.reboundSeconds = reboundSeconds
        self.calmSeconds = calmSeconds
    }
}

public struct ReturnPolicy: Sendable, Equatable {
    public var config: ReturnConfig
    /// Tours sans perte exigés en ce moment.
    public private(set) var requiredRounds: Int
    /// Suspendu par un choix manuel.
    public private(set) var isSuspended = false

    private var lastReturnAt: Date?
    private var lastTroubleAt: Date?
    private var notBefore: Date?

    public init(config: ReturnConfig = .standard) {
        self.config = config
        self.requiredRounds = config.baseRounds
    }

    /// Interface vers laquelle revenir maintenant, ou `nil`.
    /// `cleanRounds` : nombre de derniers tours de mesure consécutifs sans perte d'une interface.
    public mutating func target(order: FallbackOrder, interfaces: [InterfaceInfo], carrier: UInt32,
                                cleanRounds: (UInt32) -> Int, now: Date) -> UInt32? {
        relax(now: now)
        guard !isSuspended, let current = interfaces.first(where: { $0.index == carrier }) else { return nil }
        if let notBefore, now < notBefore { return nil }
        let currentRank = order.rank(current.kind)
        return order.sorted(interfaces).first { candidate in
            candidate.isUsable && order.rank(candidate.kind) < currentRank && cleanRounds(candidate.index) >= requiredRounds
        }?.index
    }

    /// Retour attendu, pour l'annoncer (notifications, cadrage du 12/12, T3) : l'interface mieux
    /// classée qui est là, et le délai estimé avant que `target` la choisisse — les tours propres
    /// qui manquent, ou l'attente imposée après un retour raté. `nil` : suspendu, ou rien de mieux
    /// classé n'est utilisable. Estimation seulement : une perte remet le compte à zéro.
    /// `nextRoundIn` : délai avant le prochain tour de mesure, s'il est connu. Sans lui, chaque
    /// tour manquant compte pour un tour plein — essai du 12/12 : 40 s annoncées (« 1 min »), le
    /// tour suivant tombait 9 s plus tard et le retour est venu en 20 s.
    public mutating func expectedReturn(order: FallbackOrder, interfaces: [InterfaceInfo], carrier: UInt32,
                                        cleanRounds: (UInt32) -> Int, nextRoundIn: TimeInterval? = nil,
                                        now: Date) -> (target: UInt32, seconds: TimeInterval)? {
        relax(now: now)
        guard !isSuspended, let current = interfaces.first(where: { $0.index == carrier }) else { return nil }
        let currentRank = order.rank(current.kind)
        guard let candidate = order.sorted(interfaces).first(where: { $0.isUsable && order.rank($0.kind) < currentRank }) else {
            return nil
        }
        let missing = max(0, requiredRounds - cleanRounds(candidate.index))
        var seconds = missing == 0 ? 0 : (nextRoundIn ?? config.roundSeconds) + Double(missing - 1) * config.roundSeconds
        if let notBefore { seconds = max(seconds, notBefore.timeIntervalSince(now)) }
        return (candidate.index, max(0, seconds))
    }

    /// Une panne du tunnel vient d'être constatée (échos perdus ou interface porteuse disparue).
    public mutating func noteOutage(now: Date) {
        isSuspended = false
        if let lastReturnAt, now.timeIntervalSince(lastReturnAt) <= config.reboundSeconds { harden() }
        lastTroubleAt = now
    }

    /// Un retour vient d'être tenté.
    public mutating func noteReturn(committed: Bool, now: Date) {
        if committed {
            lastReturnAt = now
            notBefore = nil
            return
        }
        harden()
        lastTroubleAt = now
        notBefore = now.addingTimeInterval(Double(requiredRounds) * config.roundSeconds)
    }

    /// L'utilisateur a choisi lui-même l'interface du tunnel.
    public mutating func noteManualChoice() {
        isSuspended = true
    }

    /// Le mode de bascule a changé : la suspension tombe.
    public mutating func noteModeChange() {
        isSuspended = false
    }

    private mutating func harden() {
        requiredRounds = min(requiredRounds * 2, config.maxRounds)
    }

    private mutating func relax(now: Date) {
        guard requiredRounds > config.baseRounds else { return }
        if let lastTroubleAt, now.timeIntervalSince(lastTroubleAt) < config.calmSeconds { return }
        requiredRounds = config.baseRounds
    }
}
