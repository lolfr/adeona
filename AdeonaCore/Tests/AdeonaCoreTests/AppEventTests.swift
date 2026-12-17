// SPDX-License-Identifier: AGPL-3.0-or-later
// Tests des événements typés et de leur export (consigne d'interface du 30/11, étape 4).

import Foundation
import Testing
@testable import AdeonaCore

private let noon = Date(timeIntervalSince1970: 1_796_040_000)   // 2026-11-30T12:00:00Z

private func report(_ outcome: SwitchOutcome, verifyMs: Double? = nil, reason: String = "") -> SwitchReport {
    SwitchReport(target: 22, previous: 5, outcome: outcome, preflightMs: 80, preflightRttMs: [20], pinStartedAt: nil,
                 pinMs: 2, verifyMs: verifyMs, rollbackMs: nil, totalMs: 300, reason: reason)
}

private func names(_ index: UInt32) -> String? { [5: "Wi-Fi", 22: "Ethernet"][index] }

@Test func switchEventsCarryTheirSeverity() {
    let ok = AppEvent.switched(report(.committed, verifyMs: 34.4), fromName: "Wi-Fi", toName: "Ethernet", at: noon)
    #expect(ok.kind == .switching)
    #expect(ok.severity == .good)
    #expect(ok.text == "Bascule Wi-Fi → Ethernet · trafic revenu en 34 ms")
    #expect(ok.severity.glyph == "◉")

    let refused = AppEvent.switched(report(.refused, reason: "pré-vol : pas de route vers x"), fromName: "Wi-Fi", toName: "Ethernet", at: noon)
    #expect(refused.severity == .bad)
    #expect(refused.text == "Bascule vers Ethernet refusée au pré-vol · pas de route")

    #expect(AppEvent.switched(report(.rolledBack), fromName: "Wi-Fi", toName: "Ethernet", at: noon).text
            == "Bascule vers Ethernet annulée · retour sur Wi-Fi")
    #expect(AppEvent.switched(report(.pinFailed), fromName: nil, toName: nil, at: noon).text
            == "Bascule vers l'interface 22 : épinglage refusé par l'extension")
    #expect(AppEvent.switched(report(.degraded), fromName: nil, toName: "Ethernet", at: noon).severity.glyph == "✕")
}

@Test func monitorEventsBecomeOutageEvents() {
    #expect(AppEvent.monitored(.miss(consecutive: 1), interfaceName: names, at: noon) == nil, "un écho perdu isolé n'est pas un fait marquant")
    #expect(AppEvent.monitored(.excused(reason: "routes changées"), interfaceName: names, at: noon) == nil)

    let down = AppEvent.monitored(.down(misses: 3), interfaceName: names, at: noon)
    #expect(down?.kind == .outage)
    #expect(down?.severity == .bad)
    #expect(down?.text == "Panne du tunnel après 3 échos perdus")

    let rebound = AppEvent.monitored(.rebound(ok: true, verifyMs: 249.8, reason: ""), interfaceName: names, at: noon)
    #expect(rebound?.severity == .warning, "une réaction réussie reste une réaction")
    #expect(rebound?.text == "Relance sur un nouveau port · trafic revenu en 250 ms")
    #expect(AppEvent.monitored(.rebound(ok: false, verifyMs: nil, reason: "aucun trafic"), interfaceName: names, at: noon)?.severity == .bad)

    #expect(AppEvent.monitored(.switched(to: 22, outcome: .committed), interfaceName: names, at: noon)?.text == "Repli automatique sur Ethernet")
    #expect(AppEvent.monitored(.switched(to: 99, outcome: .rolledBack), interfaceName: names, at: noon)?.text == "Repli sur l'interface 99 raté (rolled_back)")
    #expect(AppEvent.monitored(.degraded(reason: "relance sans effet"), interfaceName: names, at: noon)?.severity == .bad)
    #expect(AppEvent.monitored(.recovered(by: "sonde"), interfaceName: names, at: noon)?.severity == .good)
    #expect(AppEvent.monitored(.recovered(by: "sonde"), interfaceName: names, at: noon)?.text == "Tunnel rétabli · sonde")
    // D5 du 08/12 : après un repli, le nom du lien, pas son numéro.
    #expect(AppEvent.monitored(.recovered(by: "bascule vers l'interface 22", interface: 22), interfaceName: names, at: noon)?.text
            == "Tunnel rétabli · repli sur Ethernet")
    #expect(AppEvent.monitored(.recovered(by: "bascule vers l'interface 99", interface: 99), interfaceName: names, at: noon)?.text
            == "Tunnel rétabli · repli sur l'interface 99")

    let lost = AppEvent.monitored(.carrierLost(interface: 22), interfaceName: names, at: noon)
    #expect(lost?.kind == .outage)
    #expect(lost?.severity == .bad)
    #expect(lost?.text == "Ethernet a disparu · repli sans relance")

    let back = AppEvent.monitored(.returned(to: 22, outcome: .committed), interfaceName: names, at: noon)
    #expect(back?.severity == .good)
    #expect(back?.text == "Retour automatique sur Ethernet")
    #expect(AppEvent.monitored(.returned(to: 22, outcome: .rolledBack), interfaceName: names, at: noon)?.text
            == "Retour sur Ethernet raté (rolled_back)")
}

@Test func routeAndTunnelEvents() {
    let direct = AppEvent.routeChanged(splitOn: false, reason: "mode automatique : maison reconnue par en0 · certificat OK", at: noon)
    #expect(direct.kind == .route)
    #expect(direct.severity == .warning)
    #expect(direct.text == "Routes en direct · maison reconnue par en0 · certificat OK")
    #expect(AppEvent.routeChanged(splitOn: true, reason: nil, at: noon).text == "Routes par le hub")
    #expect(AppEvent.tunnelChanged(up: true, via: "Wi-Fi", at: noon).text == "Tunnel monté · via Wi-Fi")
    #expect(AppEvent.tunnelChanged(up: false, via: nil, at: noon).severity == .warning)
}

@Test func csvExportEscapesAndStaysInUtc() {
    let events = [
        AppEvent(date: noon, kind: .route, severity: .warning, text: "Routes par le hub"),
        AppEvent(date: noon.addingTimeInterval(1.5), kind: .outage, severity: .bad, text: "Relance sans effet · aucun trafic, \"muet\""),
    ]
    #expect(AppEvent.csv(events) == """
    ts_utc,type,gravite,texte
    2026-11-30T12:00:00.000Z,route,réaction,Routes par le hub
    2026-11-30T12:00:01.500Z,panne,échec,"Relance sans effet · aucun trafic, ""muet\"""

    """)
    #expect(AppEvent.csv([]) == "ts_utc,type,gravite,texte\n")
}

@Test func eventsSurviveEncoding() throws {
    let event = AppEvent.tunnelChanged(up: true, via: "Wi-Fi", at: noon)
    let decoded = try JSONDecoder().decode(AppEvent.self, from: JSONEncoder().encode(event))
    #expect(decoded == event)
    #expect(AppEvent.Kind.allCases.map(\.label) == ["Bascule", "Panne", "Route", "Tunnel"])
}
