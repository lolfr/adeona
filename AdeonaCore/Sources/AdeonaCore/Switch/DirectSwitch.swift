// SPDX-License-Identifier: AGPL-3.0-or-later
// Adeona — bascule gardée du TRAFIC DIRECT (CDC §7, §7.1 ; cadrage
// du 01/12, lot 2).
//
// Le trafic direct (tout ce qui ne passe pas par le tunnel) suit l'interface principale de macOS,
// c'est-à-dire le premier service utilisable de l'ordre des services. Le déplacer change l'adresse
// source des NOUVELLES connexions ; celles déjà ouvertes restent sur l'ancien lien tant qu'il est
// branché (mesuré le 30/11 — ce n'est pas la « coupure » qu'annonçait le CDC). Ce geste ne part
// jamais seul (décision du 30/11), et il est gardé comme la bascule du tunnel.
//
//   1. pré-vol       résolution + TCP vers des cibles publiques, PAR l'interface visée ;
//   2. tunnel        d'abord, si demandé (bascule gardée existante, sans coupure) ;
//   3. ordre         le service visé passe en tête, les autres gardent leur ordre relatif ;
//   4. vérification  sous 20 s : l'interface principale est la cible ET une cible publique répond
//                    par la route ordinaire ;
//   5. retour        sinon : ordre précédent, et tunnel sur son interface d'avant s'il avait bougé.
//
// Mesuré au spike du 30/11 : l'interface principale suit en 0,1 à 0,2 s ; le tunnel n'est pas
// touché ; l'écriture de l'ordre peut prendre plusieurs secondes (elle n'est pas comptée dans le
// budget de vérification).

import Foundation

/// Cible publique du pré-vol et de la vérification : une résolution DNS et une connexion TCP,
/// rien n'est téléchargé.
public struct PublicTarget: Sendable, Equatable {
    public var host: String
    public var port: UInt16

    public init(host: String, port: UInt16) {
        self.host = host
        self.port = port
    }
}

public enum DirectOutcome: String, Sendable, Equatable {
    /// L'interface principale est la cible et Internet répond : la bascule tient.
    case committed = "commit"
    /// Pré-vol refusé : rien n'a bougé.
    case refused
    /// Le tunnel devait basculer d'abord et ne l'a pas fait : rien d'autre n'a bougé.
    case tunnelRefused = "tunnel_refused"
    /// macOS a refusé d'écrire l'ordre (autorisation refusée…) : l'ordre n'a pas changé.
    case orderFailed = "order_failed"
    /// Vérification ratée : ordre précédent rétabli (et tunnel, s'il avait bougé).
    case rolledBack = "rolled_back"
    /// Vérification ratée ET retour arrière impossible : le Mac est resté sur l'ordre d'essai.
    /// L'ordre précédent reste noté, pour être restauré au prochain lancement.
    case stuck
}

public enum DirectPhase: Sendable, Equatable {
    case preflight, tunnel, order, verify, rollback
}

public struct DirectConfig: Sendable, Equatable {
    public var targets: [PublicTarget]
    /// Délai d'une connexion de sonde.
    public var probeTimeout: Duration
    /// Budget de la vérification, compté APRÈS l'écriture de l'ordre.
    public var verifyBudget: Duration
    public var verifyPoll: Duration

    /// Valeurs tranchées le 01/12 (T3) : deux cibles, une réponse suffit.
    public static let standard = DirectConfig(
        targets: [PublicTarget(host: "one.one.one.one", port: 443), PublicTarget(host: "www.apple.com", port: 443)],
        probeTimeout: .seconds(4),
        verifyBudget: .seconds(20),
        verifyPoll: .milliseconds(500)
    )

    public init(targets: [PublicTarget], probeTimeout: Duration, verifyBudget: Duration, verifyPoll: Duration) {
        self.targets = targets
        self.probeTimeout = probeTimeout
        self.verifyBudget = verifyBudget
        self.verifyPoll = verifyPoll
    }
}

/// Ce qu'on demande : mettre un service en tête, pour que son interface devienne la principale.
public struct DirectRequest: Sendable, Equatable {
    /// Identifiant du service réseau de macOS à mettre en tête.
    public var serviceID: String
    /// Son interface BSD (`en3`).
    public var interfaceName: String
    /// Basculer aussi le tunnel, d'abord : index de l'interface visée et de l'interface d'avant.
    public var tunnel: TunnelMove?

    public struct TunnelMove: Sendable, Equatable {
        public var target: UInt32
        public var previous: UInt32
        public init(target: UInt32, previous: UInt32) {
            self.target = target
            self.previous = previous
        }
    }

    public init(serviceID: String, interfaceName: String, tunnel: TunnelMove? = nil) {
        self.serviceID = serviceID
        self.interfaceName = interfaceName
        self.tunnel = tunnel
    }
}

public struct DirectReport: Sendable, Equatable {
    public var request: DirectRequest
    public var outcome: DirectOutcome
    /// Interface principale avant le geste.
    public var previousPrimary: String?
    /// Le tunnel a été basculé dans la même opération.
    public var tunnelMoved: Bool
    /// Le tunnel a été ramené sur son interface d'avant (`nil` s'il n'avait pas bougé).
    public var tunnelRestored: Bool?
    public var preflightMs: Double
    public var orderMs: Double?
    public var verifyMs: Double?
    public var totalMs: Double
    public var reason: String
}

@MainActor
public protocol ReachabilityProbing: Sendable {
    /// Résolution + connexion TCP vers `target`. `interfaceName` : par cette interface (pré-vol) ;
    /// `nil` : par la route ordinaire (vérification). Rend le délai en ms, ou `nil`.
    func reach(_ target: PublicTarget, through interfaceName: String?, timeout: Duration) async -> Double?
}

@MainActor
public protocol ServiceOrdering: Sendable {
    /// Identifiants des services, dans l'ordre de macOS.
    func currentOrder() async -> [String]
    /// Nom BSD de l'interface principale.
    func primaryInterface() async -> String?
    /// Écrit l'ordre. `nil` = fait, sinon l'erreur (autorisation refusée…).
    func apply(_ order: [String]) async -> String?
}

/// Ordre précédent noté sur disque le temps de la bascule (T4) : si l'app s'arrête avant la fin de
/// la vérification, elle le restaure à son prochain lancement au lieu de laisser le Mac sur un lien
/// qui ne marche peut-être pas.
@MainActor
public protocol PendingOrderStoring: Sendable {
    func save(_ order: [String])
    func load() -> [String]?
    func clear()
}

@MainActor
public final class DirectSwitchGuard {
    private let reach: ReachabilityProbing
    private let services: ServiceOrdering
    private let pending: PendingOrderStoring
    private let tunnel: TunnelSwitching?
    private let config: DirectConfig
    private let log: (String) -> Void

    public init(reach: ReachabilityProbing, services: ServiceOrdering, pending: PendingOrderStoring,
                tunnel: TunnelSwitching? = nil, config: DirectConfig = .standard, log: @escaping (String) -> Void = { _ in }) {
        self.reach = reach
        self.services = services
        self.pending = pending
        self.tunnel = tunnel
        self.config = config
        self.log = log
    }

    /// L'ordre donné, avec `serviceID` en tête ; les autres gardent leur ordre relatif.
    public static func order(_ order: [String], withFirst serviceID: String) -> [String] {
        guard order.contains(serviceID) else { return order }
        return [serviceID] + order.filter { $0 != serviceID }
    }

    public func switchTo(_ request: DirectRequest, onPhase: (@MainActor (DirectPhase) -> Void)? = nil) async -> DirectReport {
        let start = ContinuousClock.now
        let previousPrimary = await services.primaryInterface()
        var report = DirectReport(request: request, outcome: .refused, previousPrimary: previousPrimary, tunnelMoved: false,
                                  tunnelRestored: nil, preflightMs: 0, orderMs: nil, verifyMs: nil, totalMs: 0, reason: "")
        func finish(_ outcome: DirectOutcome, _ reason: String) -> DirectReport {
            report.outcome = outcome
            report.reason = reason
            report.totalMs = (ContinuousClock.now - start).milliseconds
            log("trafic direct → \(request.interfaceName) : \(outcome.rawValue) · \(reason) · \(String(format: "%.0f", report.totalMs)) ms")
            return report
        }

        // 1. Pré-vol : Internet répond-il PAR l'interface visée ?
        onPhase?(.preflight)
        let preflight = await anyReachable(through: request.interfaceName)
        report.preflightMs = (ContinuousClock.now - start).milliseconds
        guard preflight != nil else {
            return finish(.refused, "pré-vol : aucune cible publique ne répond par \(request.interfaceName)")
        }

        // 2. Le tunnel d'abord, s'il est demandé : sans coupure, et déjà gardé de son côté.
        if let move = request.tunnel, let tunnel {
            onPhase?(.tunnel)
            let outcome = await tunnel.switchTo(target: move.target, from: move.previous)
            guard outcome == .committed else {
                return finish(.tunnelRefused, "le tunnel n'a pas basculé (\(outcome.rawValue)) : le trafic direct n'a pas été touché")
            }
            report.tunnelMoved = true
        }

        // 3. Ordre des services. L'ordre précédent est noté AVANT de l'écrire.
        onPhase?(.order)
        let previousOrder = await services.currentOrder()
        guard previousOrder.contains(request.serviceID) else {
            await restoreTunnel(request, &report)
            return finish(.orderFailed, "service réseau introuvable dans l'ordre de macOS")
        }
        pending.save(previousOrder)
        let orderStart = ContinuousClock.now
        if let error = await services.apply(Self.order(previousOrder, withFirst: request.serviceID)) {
            pending.clear()
            report.orderMs = (ContinuousClock.now - orderStart).milliseconds
            await restoreTunnel(request, &report)
            return finish(.orderFailed, "ordre des services non écrit : \(error)")
        }
        report.orderMs = (ContinuousClock.now - orderStart).milliseconds

        // 4. Vérification : l'interface principale est la cible, et Internet répond par la route ordinaire.
        onPhase?(.verify)
        let verifyStart = ContinuousClock.now
        var why = "l'interface principale n'est pas devenue \(request.interfaceName)"
        while ContinuousClock.now - verifyStart < config.verifyBudget {
            if await services.primaryInterface() == request.interfaceName {
                if await anyReachable(through: nil) != nil {
                    pending.clear()
                    report.verifyMs = (ContinuousClock.now - verifyStart).milliseconds
                    return finish(.committed, "trafic direct sur \(request.interfaceName), vérifié en \(String(format: "%.0f", report.verifyMs ?? 0)) ms")
                }
                why = "aucune cible publique ne répond par la route ordinaire"
            }
            try? await Task.sleep(for: config.verifyPoll)
        }

        // 5. Retour arrière : ordre précédent, et tunnel s'il avait bougé.
        log("trafic direct → \(request.interfaceName) : \(why), retour à l'ordre précédent")
        onPhase?(.rollback)
        if let error = await services.apply(previousOrder) {
            await restoreTunnel(request, &report)
            return finish(.stuck, "\(why) ; retour arrière impossible (\(error)) : l'ordre précédent sera restauré au prochain lancement")
        }
        pending.clear()
        await restoreTunnel(request, &report)
        return finish(.rolledBack, "\(why) ; ordre précédent rétabli")
    }

    /// Au lancement : un ordre noté et jamais effacé signale une bascule interrompue. On le restaure.
    /// Rend l'ordre restauré, `nil` s'il n'y avait rien à faire, et jette l'erreur de macOS sinon.
    public func recoverInterrupted() async -> Result<[String]?, DirectRecoveryError> {
        guard let order = pending.load() else { return .success(nil) }
        if let error = await services.apply(order) { return .failure(DirectRecoveryError(message: error)) }
        pending.clear()
        log("trafic direct : bascule interrompue détectée, ordre précédent restauré")
        return .success(order)
    }

    // MARK: - Privé

    /// Délai de la première cible qui répond, `nil` si aucune.
    private func anyReachable(through interfaceName: String?) async -> Double? {
        for target in config.targets {
            if let ms = await reach.reach(target, through: interfaceName, timeout: config.probeTimeout) { return ms }
        }
        return nil
    }

    private func restoreTunnel(_ request: DirectRequest, _ report: inout DirectReport) async {
        guard report.tunnelMoved, let move = request.tunnel, let tunnel else { return }
        let outcome = await tunnel.switchTo(target: move.previous, from: move.target)
        report.tunnelRestored = outcome == .committed
    }
}

public struct DirectRecoveryError: Error, Sendable, Equatable {
    public var message: String
}
