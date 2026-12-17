// SPDX-License-Identifier: AGPL-3.0-or-later
// Adeona — bascule gardée dans le spike (CDC §7.1, cadrage du 30/11) :
// pré-vol (route + 3 ICMP) → épinglage → vérification (trafic par le tunnel sous 2 s)
// → commit, retour arrière ou état dégradé. La logique vit dans AdeonaCore (SwitchGuard) ;
// ce fichier ne fait que la relier au TunnelController et au journal du spike.

import Foundation
import AdeonaCore

/// Épinglage par l'extension, vu par SwitchGuard.
@MainActor
final class TunnelPinAdapter: TunnelPinning {
    private let tunnel: TunnelController

    init(tunnel: TunnelController) {
        self.tunnel = tunnel
    }

    func pin(interfaceIndex: UInt32) async -> String? {
        let command: TunnelCommand = interfaceIndex == 0 ? .unpin : .pin(interfaceIndex)
        do {
            let result = try await tunnel.send(command)
            return result.reply.ok ? nil : (result.reply.error ?? "refus sans message")
        } catch {
            return error.localizedDescription
        }
    }
}

@MainActor
enum GuardedSwitch {
    /// Bascule gardée du tunnel vers `target`. Rend `nil` si la configuration ne donne ni
    /// endpoint ni adresse tunnel du hub (rien n'est alors tenté).
    /// Bascule gardée vers `target`. La surveillance continue, si elle tourne, est mise en pause
    /// pendant la bascule (elle compterait sinon les pertes de la bascule elle-même).
    static func run(to target: NetInterface, tunnel: TunnelController, journal: Journal,
                    surveillance: TunnelSurveillance? = nil) async -> SwitchReport? {
        guard let (guardian, facts) = makeGuard(tunnel: tunnel, journal: journal) else { return nil }
        let previous = await tunnel.refreshStatus()?.boundIfIndex ?? 0
        journal.log("bascule gardée : \(target.name) (ifIndex \(target.index)) depuis ifIndex \(previous) · endpoint \(facts.endpoint) · vérification par \(facts.tunnelHost)")
        tunnel.beginSwitch(target: target.index)
        let switchOnce = {
            await guardian.switchTo(target: target.index, from: previous, endpoint: facts.endpoint,
                                    onPhase: { tunnel.setSwitchPhase($0) })
        }
        let report: SwitchReport
        if let surveillance {
            report = await surveillance.whilePaused(switchOnce)
        } else {
            report = await switchOnce()
        }
        if !report.preflightRttMs.isEmpty {
            journal.log("pré-vol : RTT " + report.preflightRttMs.map { String(format: "%.0f", $0) }.joined(separator: " / ") + " ms")
        }
        await tunnel.refreshStatus()
        tunnel.endSwitch(report)   // après le statut : la porteuse affichée est déjà la bonne
        return report
    }

    /// Le garde tel que le spike l'emploie (sondes Darwin, vérification par compteur d'interface),
    /// avec les faits de la config ; `nil` si la config ne donne ni endpoint ni adresse tunnel.
    static func makeGuard(tunnel: TunnelController, journal: Journal) -> (SwitchGuard, WgQuickFacts)? {
        guard let facts = WgQuickFacts(config: tunnel.wgQuickConfig) else {
            journal.log("bascule : configuration sans Endpoint ou AllowedIPs lisibles, rien n'est tenté")
            return nil
        }
        let echo = DarwinEchoProbe()
        let guardian = SwitchGuard(
            route: DarwinRouteProbe(),
            echo: echo,
            tunnel: TunnelPinAdapter(tunnel: tunnel),
            // La vérification exige aussi des octets sortis par l'interface visée (cas du 30/11 :
            // épinglage accepté sans effet, trafic revenu par l'ancienne interface).
            verifier: TunnelEchoVerifier(echo: echo, tunnelHost: facts.tunnelHost, traffic: DarwinInterfaceCounters()),
            log: { journal.log($0) }
        )
        return (guardian, facts)
    }
}
