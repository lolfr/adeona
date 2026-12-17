// SPDX-License-Identifier: AGPL-3.0-or-later
// Tests des libellés et règles du menu (consigne d'interface du 30/11, §5.3 à §5.6).

import Testing
@testable import AdeonaCore

private let ethernet = InterfaceInfo(name: "en3", index: 22, displayName: "Ethernet (dock)", isUp: true, hasIPv4: true, kind: .ethernet)
private let wifi = InterfaceInfo(name: "en0", index: 5, displayName: "Wi-Fi", isUp: true, hasIPv4: true)
private let iphone = InterfaceInfo(name: "en7", index: 16, displayName: "iPhone USB", isUp: false, hasIPv4: false)
private let all = [wifi, iphone, ethernet]

private func state(tunnel: TunnelPhase = .up, carrier: UInt32 = 5, health: MonitorHealth? = .healthy,
                   phase: SwitchPhase? = nil, target: UInt32? = nil, rtt: Double? = 23.4) -> UIState {
    UIState.derive(UIInputs(interfaces: all, tunnel: tunnel, carrierIndex: carrier, health: health,
                            switchPhase: phase, switchTarget: target, directName: "en0", rttMs: rtt))
}

private func report(_ outcome: SwitchOutcome, verifyMs: Double? = nil, reason: String = "") -> SwitchReport {
    SwitchReport(target: 22, previous: 5, outcome: outcome, preflightMs: 80, preflightRttMs: [20], pinStartedAt: nil,
                 pinMs: 2, verifyMs: verifyMs, rollbackMs: nil, totalMs: 300, reason: reason)
}

// MARK: - Bloc Tunnel

@Test func tunnelSublines() {
    #expect(MenuText.tunnelSubline(state()) == LineText("via Wi-Fi · 23 ms"))
    #expect(MenuText.tunnelSubline(state(rtt: nil)) == LineText("via Wi-Fi"))
    #expect(MenuText.tunnelSubline(state(carrier: 0)) == LineText("non épinglé · route par défaut · 23 ms"))
    #expect(MenuText.tunnelSubline(state(health: .degraded), mutedSeconds: 41) == LineText("via Wi-Fi · muet depuis 41 s", .bad))
    #expect(MenuText.tunnelSubline(state(health: .degraded)) == LineText("via Wi-Fi · muet", .bad))
    #expect(MenuText.tunnelSubline(state(tunnel: .off)) == LineText("coupé · le trafic direct continue"))
    #expect(MenuText.tunnelSubline(state(tunnel: .connecting)) == LineText("connexion…"))
}

@Test func routeReasons() {
    #expect(MenuText.routeReason(tunnel: .off, routing: .automatic, splitOn: true, reason: "peu importe")
            == LineText("Tunnel coupé : rien ne passe par le hub."))
    #expect(MenuText.routeReason(tunnel: .up, routing: .automatic, splitOn: false, reason: "maison reconnue par en0 · certificat OK")
            == LineText("En direct · maison reconnue par en0 · certificat OK", .good))
    #expect(MenuText.routeReason(tunnel: .up, routing: .automatic, splitOn: true, reason: "mode automatique : réseau de la maison absent")
            == LineText("Par le hub · réseau de la maison absent"), "préfixe technique retiré")
    #expect(MenuText.routeReason(tunnel: .up, routing: .automatic, splitOn: true, reason: "démarrage : passage par le hub")
            == LineText("Par le hub · passage par le hub"))
    #expect(MenuText.routeReason(tunnel: .up, routing: .automatic, splitOn: true, reason: nil) == LineText("Par le hub"))
    #expect(MenuText.routeReason(tunnel: .up, routing: .automatic, splitOn: nil, reason: nil) == LineText("État des routes inconnu"))
    #expect(MenuText.routeReason(tunnel: .up, routing: .always, splitOn: true, reason: "x") == LineText("Par le hub · forcé, même à la maison"))
    #expect(MenuText.routeReason(tunnel: .up, routing: .never, splitOn: false, reason: "x") == LineText("En direct · forcé"))
    #expect(HubRouting.allCases.map(\.label) == ["Automatique", "Toujours", "Jamais"])
}

// MARK: - Interfaces

@Test func whichRowsAreClickable() {
    let up = state()
    func row(_ name: String, in s: UIState) -> UIState.Row { s.rows.first { $0.info.name == name }! }
    #expect(MenuText.canSwitch(to: row("en3", in: up), in: up), "utilisable, pas porteuse")
    #expect(!MenuText.canSwitch(to: row("en0", in: up), in: up), "porte déjà le tunnel")
    #expect(!MenuText.canSwitch(to: row("en7", in: up), in: up), "inactive")
    let off = state(tunnel: .off)
    #expect(!MenuText.canSwitch(to: row("en3", in: off), in: off), "tunnel coupé")
    let busy = state(phase: .verify, target: 22)
    #expect(!MenuText.canSwitch(to: row("en3", in: busy), in: busy), "bascule en cours")
}

@Test func switchPhasesAreNamed() {
    #expect(MenuText.switchProgress(.preflight, previousName: "Wi-Fi") == LineText("pré-vol …", .warning))
    #expect(MenuText.switchProgress(.pin, previousName: "Wi-Fi") == LineText("pré-vol ✓ · bascule …", .warning))
    #expect(MenuText.switchProgress(.verify, previousName: "Wi-Fi") == LineText("pré-vol ✓ · bascule ✓ · vérification …", .warning))
    #expect(MenuText.switchProgress(.rollback, previousName: "Wi-Fi") == LineText("vérification ✕ · retour sur Wi-Fi …", .bad))
    #expect(MenuText.switchProgress(.rollback, previousName: nil).text == "vérification ✕ · retour sur la précédente …")
}

@Test func fiveOutcomesHaveTheirLabel() {
    #expect(MenuText.switchResult(report(.committed, verifyMs: 33.6), previousName: "Wi-Fi") == LineText("ok · trafic revenu en 34 ms", .good))
    #expect(MenuText.switchResult(report(.refused, reason: "pré-vol : pas de route vers 198.51.100.1:51820 par l'interface 22 (ENXIO, interface absente)"), previousName: "Wi-Fi")
            == LineText("refusée au pré-vol · pas de route", .bad))
    #expect(MenuText.switchResult(report(.refused, reason: "pré-vol : 3 échos sans réponse vers 198.51.100.1 par l'interface 22"), previousName: nil).text
            == "refusée au pré-vol · aucune réponse")
    #expect(MenuText.switchResult(report(.pinFailed), previousName: "Wi-Fi") == LineText("épinglage refusé par l'extension", .bad))
    #expect(MenuText.switchResult(report(.rolledBack), previousName: "Wi-Fi") == LineText("retour arrière · Wi-Fi conservée", .bad))
    #expect(MenuText.switchResult(report(.degraded), previousName: "Wi-Fi") == LineText("bascule ratée · tunnel dégradé", .bad))
}

// MARK: - Mode et ligne d'état

@Test func modeLabelsAndHelp() {
    #expect(MonitorMode.allCases.map(MenuText.modeLabel) == ["Manuel", "Suivi", "Verrouillé"])
    #expect(MenuText.modeHelp(.manual) == "Tu choisis. Panne : relance sur place.")
    #expect(MenuText.modeHelp(.follow) == "En panne, bascule seule : Ethernet, Wi-Fi, iPhone, Routeur mobile.")
    #expect(MenuText.modeHelp(.follow, order: FallbackOrder(rawValues: ["iphone", "wifi"])) == "En panne, bascule seule : iPhone, Wi-Fi.")
    #expect(MenuText.modeHelp(.locked) == "Interface imposée, aucune bascule auto.")
}

@Test func lastSwitchLine() {
    #expect(MenuText.lastSwitch(report(.committed, verifyMs: 34), at: "14:02", fromName: "Ethernet (dock)", toName: "Wi-Fi")
            == "Dernier changement 14:02 · Ethernet (dock) → Wi-Fi · 34 ms")
    #expect(MenuText.lastSwitch(report(.rolledBack), at: "09:10", fromName: "Wi-Fi", toName: nil)
            == "Dernier changement 09:10 · Wi-Fi → ? · retour arrière")
}

// MARK: - Démarrage du tunnel

@Test func startupInterfacePrefersLastCarrier() {
    let usablePhone = InterfaceInfo(name: "en7", index: 16, displayName: "iPhone USB", isUp: true, hasIPv4: true)
    let set = [wifi, usablePhone, ethernet]
    #expect(MenuText.startupInterface(lastCarrierName: "en7", interfaces: set, order: .standard)?.name == "en7")
    #expect(MenuText.startupInterface(lastCarrierName: "en7", interfaces: all, order: .standard)?.name == "en3",
            "dernière porteuse inactive : première utilisable de l'ordre de repli")
    #expect(MenuText.startupInterface(lastCarrierName: nil, interfaces: all, order: FallbackOrder(rawValues: ["wifi", "ethernet"]))?.name == "en0")
    #expect(MenuText.startupInterface(lastCarrierName: "en9", interfaces: [iphone], order: .standard) == nil, "aucune utilisable : non épinglé")
}
