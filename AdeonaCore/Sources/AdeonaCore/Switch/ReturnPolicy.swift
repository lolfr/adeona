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
// - un portail captif explique le retour raté qui l'a précédé de peu : ce retour-là est effacé
//   de l'anti-rebond ; les vraies coupures restent comptées ; jamais de retour vers un portail à
//   passer, ni dans les 10 s qui suivent son passage (le temps des 3 mesures du retour express) ;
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
    /// Tours sans perte exigés en ce moment : doublés par chaque ennui retenu, plafonnés.
    public var requiredRounds: Int {
        troubles.reduce(config.baseRounds) { rounds, _ in min(rounds * 2, config.maxRounds) }
    }
    /// Suspendu par un choix manuel.
    public private(set) var isSuspended = false

    /// Un portail constaté dans ce délai après un retour raté vers la même interface l'explique.
    static let portalExplains: TimeInterval = 30
    /// Portail passé : délai avant un retour, celui des 3 mesures du retour express. Les mesures
    /// faites derrière le portail ne prouvent rien (le ping pouvait déjà sortir).
    static let portalSettle: TimeInterval = Double(ExpressReturn.rounds - 1) * ExpressReturn.spacing

    /// Ce qui a durci l'exigence : un retour raté (`failedReturnTo`), ou une panne peu après un
    /// retour (`nil`).
    private struct Trouble: Sendable, Equatable {
        var at: Date
        var failedReturnTo: UInt32?
        /// Pas d'autre retour avant cette heure (retour raté).
        var notBefore: Date?
    }

    private var troubles: [Trouble] = []
    private var lastReturnAt: Date?
    private var lastOutageAt: Date?
    private var portalPassedAt: [UInt32: Date] = [:]
    private var notBefore: Date? { troubles.last { $0.failedReturnTo != nil }?.notBefore }

    public init(config: ReturnConfig = .standard) {
        self.config = config
    }

    /// Interface vers laquelle revenir maintenant, ou `nil`.
    /// `cleanRounds` : nombre de derniers tours de mesure consécutifs sans perte d'une interface.
    /// `blocked` : interfaces dont le portail captif n'est pas passé, jamais choisies.
    public mutating func target(order: FallbackOrder, interfaces: [InterfaceInfo], carrier: UInt32,
                                blocked: Set<UInt32> = [], cleanRounds: (UInt32) -> Int, now: Date) -> UInt32? {
        relax(now: now)
        guard !isSuspended, let current = interfaces.first(where: { $0.index == carrier }) else { return nil }
        if let notBefore, now < notBefore { return nil }
        let currentRank = order.rank(current.kind)
        return order.sorted(interfaces).first { candidate in
            candidate.isUsable && order.rank(candidate.kind) < currentRank && !blocked.contains(candidate.index)
                && settled(candidate.index, now: now) && cleanRounds(candidate.index) >= requiredRounds
        }?.index
    }

    /// Retour attendu, pour l'annoncer (notifications, cadrage du 12/12, T3) : l'interface mieux
    /// classée qui est là, et le délai estimé avant que `target` la choisisse — les tours propres
    /// qui manquent, ou l'attente imposée après un retour raté. `nil` : suspendu, ou rien de mieux
    /// classé n'est utilisable. Estimation seulement : une perte remet le compte à zéro.
    /// `nextRoundIn` : délai avant le prochain tour de mesure, s'il est connu. Sans lui, chaque
    /// tour manquant compte pour un tour plein — essai du 12/12 : 40 s annoncées (« 1 min »), le
    /// tour suivant tombait 9 s plus tard et le retour est venu en 20 s.
    /// `expressRounds` : tours que le retour express mesure en rafale (5 s d'écart) avant le
    /// rythme normal. Essai : la notification annonçait « 3 min » (6 tours à 30 s) quand
    /// le retour est venu en 1 min 30, 3 des 6 tours ayant été faits en rafale.
    public mutating func expectedReturn(order: FallbackOrder, interfaces: [InterfaceInfo], carrier: UInt32,
                                        cleanRounds: (UInt32) -> Int, nextRoundIn: TimeInterval? = nil,
                                        expressRounds: Int = 0,
                                        now: Date) -> (target: UInt32, seconds: TimeInterval)? {
        relax(now: now)
        guard !isSuspended, let current = interfaces.first(where: { $0.index == carrier }) else { return nil }
        let currentRank = order.rank(current.kind)
        guard let candidate = order.sorted(interfaces).first(where: { $0.isUsable && order.rank($0.kind) < currentRank }) else {
            return nil
        }
        let missing = max(0, requiredRounds - cleanRounds(candidate.index))
        var seconds: TimeInterval
        let fast = min(missing, max(0, expressRounds))
        if fast > 0 {
            // Rafale : un tour toutes les 5 s, le premier tout de suite (≈ 1 s d'échos chacun),
            // puis un tour plein par tour qui manque encore.
            seconds = Double(fast - 1) * ExpressReturn.spacing + 1 + Double(missing - fast) * config.roundSeconds
        } else {
            seconds = missing == 0 ? 0 : (nextRoundIn ?? config.roundSeconds) + Double(missing - 1) * config.roundSeconds
        }
        if let notBefore { seconds = max(seconds, notBefore.timeIntervalSince(now)) }
        if let passed = portalPassedAt[candidate.index] {
            seconds = max(seconds, passed.addingTimeInterval(Self.portalSettle).timeIntervalSince(now))
        }
        return (candidate.index, max(0, seconds))
    }

    /// Une panne du tunnel vient d'être constatée (échos perdus ou interface porteuse disparue).
    public mutating func noteOutage(now: Date) {
        isSuspended = false
        if let lastReturnAt, now.timeIntervalSince(lastReturnAt) <= config.reboundSeconds {
            troubles.append(Trouble(at: now))
        }
        lastOutageAt = now
    }

    /// Un retour vient d'être tenté vers `target`.
    public mutating func noteReturn(to target: UInt32 = 0, committed: Bool, now: Date) {
        if committed {
            lastReturnAt = now
            for index in troubles.indices { troubles[index].notBefore = nil }
            return
        }
        troubles.append(Trouble(at: now, failedReturnTo: target))
        troubles[troubles.count - 1].notBefore = now.addingTimeInterval(Double(requiredRounds) * config.roundSeconds)
    }

    /// Portail constaté sur `interface`. Le retour raté qui vient d'avoir lieu vers elle venait de
    /// là : il ne compte plus, ni pour l'exigence ni pour l'attente. Rend vrai s'il y en avait un.
    @discardableResult
    public mutating func notePortalFound(_ interface: UInt32, now: Date) -> Bool {
        portalPassedAt[interface] = nil
        let before = troubles.count
        troubles.removeAll { $0.failedReturnTo == interface && now.timeIntervalSince($0.at) <= Self.portalExplains }
        return troubles.count != before
    }

    /// Portail passé sur `interface`.
    public mutating func notePortalPassed(_ interface: UInt32, now: Date) {
        portalPassedAt[interface] = now
    }

    /// L'utilisateur a choisi lui-même l'interface du tunnel.
    public mutating func noteManualChoice() {
        isSuspended = true
    }

    /// Le mode de bascule a changé : la suspension tombe.
    public mutating func noteModeChange() {
        isSuspended = false
    }

    private func settled(_ interface: UInt32, now: Date) -> Bool {
        guard let passed = portalPassedAt[interface] else { return true }
        return now.timeIntervalSince(passed) >= Self.portalSettle
    }

    private mutating func relax(now: Date) {
        guard !troubles.isEmpty else { return }
        let last = max(lastOutageAt ?? .distantPast, troubles.last?.at ?? .distantPast)
        if now.timeIntervalSince(last) < config.calmSeconds { return }
        troubles = []
    }
}
