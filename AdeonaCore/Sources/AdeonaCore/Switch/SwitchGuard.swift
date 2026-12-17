// SPDX-License-Identifier: AGPL-3.0-or-later
// Adeona — bascule tunnel gardée (CDC §7.1, cadrage du 30/11) :
// pré-vol (route + 3 ICMP) → épinglage → vérification (trafic par le tunnel sous 2 s)
// → commit, ou retour arrière sur l'interface précédente, ou état dégradé.
//
// L'extension n'a aucune logique de décision (§6.3) : tout se décide ici, côté app.

import Foundation

public enum SwitchOutcome: String, Sendable, Equatable {
    /// Pré-vol réussi, épinglage fait, trafic revenu : la bascule tient.
    case committed = "commit"
    /// Pré-vol refusé : rien n'a été épinglé, le tunnel n'a pas bougé.
    case refused
    /// L'extension a refusé l'épinglage : rien n'a bougé.
    case pinFailed = "pin_failed"
    /// Vérification ratée sur la cible, retour sur l'interface précédente vérifié.
    case rolledBack = "rolled_back"
    /// Vérification ratée sur la cible ET sur l'interface précédente.
    case degraded
}

/// Étape en cours d'une bascule gardée, signalée à l'entrée de chaque étape (interface : le menu
/// nomme les étapes au lieu d'un indicateur d'attente). `rollback` n'arrive qu'après une
/// vérification ratée.
public enum SwitchPhase: Sendable, Equatable {
    case preflight, pin, verify, rollback
}

public struct SwitchConfig: Sendable, Equatable {
    public var preflightEchoCount: Int
    public var preflightEchoTimeout: Duration
    public var verifyBudget: Duration

    /// Valeurs tranchées le 30/11 (T2 : budget 2 s).
    public static let standard = SwitchConfig(
        preflightEchoCount: 3,
        preflightEchoTimeout: .seconds(1),
        verifyBudget: .seconds(2)
    )

    public init(preflightEchoCount: Int, preflightEchoTimeout: Duration, verifyBudget: Duration) {
        self.preflightEchoCount = preflightEchoCount
        self.preflightEchoTimeout = preflightEchoTimeout
        self.verifyBudget = verifyBudget
    }
}

public struct SwitchReport: Sendable, Equatable {
    public var target: UInt32
    /// Interface d'avant la bascule (0 = non épinglé), cible du retour arrière.
    public var previous: UInt32
    public var outcome: SwitchOutcome
    public var preflightMs: Double
    public var preflightRttMs: [Double]
    /// Heure murale de l'envoi de la commande d'épinglage (nil si le pré-vol a refusé) :
    /// c'est l'instant de la bascule pour les analyses (ping, tcpdump, vue du VPS).
    public var pinStartedAt: Date?
    public var pinMs: Double?
    public var verifyMs: Double?
    public var rollbackMs: Double?
    public var totalMs: Double
    /// Raison lisible (journal, CSV).
    public var reason: String
}

@MainActor
public final class SwitchGuard {
    private let route: RouteProbing
    private let echo: EchoProbing
    private let tunnel: TunnelPinning
    private let verifier: TunnelVerifying
    private let config: SwitchConfig
    private let log: (String) -> Void

    public init(
        route: RouteProbing,
        echo: EchoProbing,
        tunnel: TunnelPinning,
        verifier: TunnelVerifying,
        config: SwitchConfig = .standard,
        log: @escaping (String) -> Void = { _ in }
    ) {
        self.route = route
        self.echo = echo
        self.tunnel = tunnel
        self.verifier = verifier
        self.config = config
        self.log = log
    }

    /// Bascule le tunnel sur `target` (index d'interface, non nul) depuis `previous` (0 = non épinglé).
    /// `onPhase` est appelé à l'entrée de chaque étape ; il ne change rien au déroulement.
    public func switchTo(target: UInt32, from previous: UInt32, endpoint: Endpoint,
                         onPhase: (@MainActor (SwitchPhase) -> Void)? = nil) async -> SwitchReport {
        let start = ContinuousClock.now
        onPhase?(.preflight)
        var report = SwitchReport(
            target: target, previous: previous, outcome: .refused,
            preflightMs: 0, preflightRttMs: [], pinStartedAt: nil, pinMs: nil, verifyMs: nil, rollbackMs: nil,
            totalMs: 0, reason: ""
        )
        func finish(_ outcome: SwitchOutcome, _ reason: String) -> SwitchReport {
            report.outcome = outcome
            report.reason = reason
            report.totalMs = (ContinuousClock.now - start).milliseconds
            log("bascule → \(target) : \(outcome.rawValue) · \(reason) · \(String(format: "%.0f", report.totalMs)) ms")
            return report
        }

        // 1. Pré-vol : route, puis échos ICMP vers l'endpoint par l'interface visée.
        switch await route.check(endpoint: endpoint, interfaceIndex: target) {
        case .ok:
            break
        case .unreachable(let code):
            report.preflightMs = (ContinuousClock.now - start).milliseconds
            return finish(.refused, "pré-vol : pas de route vers \(endpoint) par l'interface \(target) (\(Self.errnoName(code)))")
        case .failed(let message):
            report.preflightMs = (ContinuousClock.now - start).milliseconds
            return finish(.refused, "pré-vol : contrôle de route impossible (\(message))")
        }

        let host = endpoint.host
        let rtts: [Double] = await withTaskGroup(of: Double?.self) { group in
            for _ in 0..<config.preflightEchoCount {
                group.addTask { await self.preflightEcho(to: host, interfaceIndex: target) }
            }
            var collected: [Double] = []
            for await rtt in group { if let rtt { collected.append(rtt) } }
            return collected.sorted()
        }
        report.preflightRttMs = rtts
        report.preflightMs = (ContinuousClock.now - start).milliseconds
        if rtts.isEmpty {
            return finish(.refused, "pré-vol : \(config.preflightEchoCount) échos sans réponse vers \(host) par l'interface \(target)")
        }

        // 2. Épinglage.
        onPhase?(.pin)
        report.pinStartedAt = Date()
        let pinStart = ContinuousClock.now
        if let error = await tunnel.pin(interfaceIndex: target) {
            report.pinMs = (ContinuousClock.now - pinStart).milliseconds
            return finish(.pinFailed, "épinglage refusé par l'extension : \(error)")
        }
        report.pinMs = (ContinuousClock.now - pinStart).milliseconds

        // 3. Vérification : du trafic revient par le tunnel, sorti par l'interface visée.
        onPhase?(.verify)
        let verdict = await verifier.verify(budget: config.verifyBudget, through: target)
        if case .ok(let ms) = verdict {
            report.verifyMs = ms
            return finish(.committed, "trafic revenu par le tunnel en \(String(format: "%.0f", ms)) ms, sorti par l'interface \(target)")
        }

        // 4. Retour arrière sur l'interface précédente, vérifié lui aussi.
        let failure = Self.describe(verdict, target: target, budget: config.verifyBudget)
        log("bascule → \(target) : \(failure), retour sur \(previous)")
        onPhase?(.rollback)
        let rollbackStart = ContinuousClock.now
        let rollbackError = await tunnel.pin(interfaceIndex: previous)
        let back: VerifyResult? = rollbackError == nil
            ? await verifier.verify(budget: config.verifyBudget, through: previous)
            : nil
        report.rollbackMs = (ContinuousClock.now - rollbackStart).milliseconds
        if case .ok(let ms) = back {
            return finish(.rolledBack, "\(failure) ; retour sur \(previous) vérifié en \(String(format: "%.0f", ms)) ms")
        }
        let why: String
        if let rollbackError {
            why = "ré-épinglage refusé : \(rollbackError)"
        } else {
            why = Self.describe(back ?? .noReply, target: previous, budget: config.verifyBudget) + " après le retour"
        }
        return finish(.degraded, "\(failure), puis \(why)")
    }

    static func describe(_ verdict: VerifyResult, target: UInt32, budget: Duration) -> String {
        switch verdict {
        case .ok(let ms): return "trafic revenu en \(String(format: "%.0f", ms)) ms"
        case .noReply: return "aucun trafic par le tunnel en \(seconds(budget))"
        case .wrongInterface: return "trafic revenu mais rien de sorti par l'interface \(target) (tunnel resté ailleurs)"
        }
    }

    private func preflightEcho(to host: String, interfaceIndex: UInt32) async -> Double? {
        await echo.echo(to: host, interfaceIndex: interfaceIndex, timeout: config.preflightEchoTimeout)
    }

    static func seconds(_ d: Duration) -> String {
        String(format: "%.1f s", d.milliseconds / 1000)
    }

    static func errnoName(_ code: Int32) -> String {
        switch code {
        case ENXIO: return "ENXIO, interface absente"
        case ENETUNREACH: return "ENETUNREACH"
        case EHOSTUNREACH: return "EHOSTUNREACH"
        case EADDRNOTAVAIL: return "EADDRNOTAVAIL"
        default: return "errno \(code)"
        }
    }
}
