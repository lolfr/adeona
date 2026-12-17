// SPDX-License-Identifier: AGPL-3.0-or-later
// Tests du confirmateur « Trafic direct » (consigne d'interface du 30/11, §5.7 ; cadrage du 01/12, lot 3).

import Foundation
import Testing
@testable import AdeonaCore

private let wifi = InterfaceInfo(name: "en0", index: 5, displayName: "Wi-Fi", isUp: true, hasIPv4: true)
private let ethernet = InterfaceInfo(name: "en2", index: 22, displayName: "Ethernet (dock)", isUp: true, hasIPv4: true, kind: .ethernet)
private let phone = InterfaceInfo(name: "en3", index: 16, displayName: "iPhone USB", isUp: true, hasIPv4: true)

private func report(_ outcome: DirectOutcome, verifyMs: Double? = nil, tunnelMoved: Bool = false, reason: String = "") -> DirectReport {
    DirectReport(request: DirectRequest(serviceID: "svc", interfaceName: "en2"), outcome: outcome, previousPrimary: "en0",
                 tunnelMoved: tunnelMoved, tunnelRestored: nil, preflightMs: 90, orderMs: 30, verifyMs: verifyMs, totalMs: 700, reason: reason)
}

// MARK: - Case « Tunnel »

@Test func tunnelBoxIsCheckedByDefaultExceptWhenLocked() {
    #expect(DirectText.tunnelCheckedByDefault(mode: .manual))
    #expect(DirectText.tunnelCheckedByDefault(mode: .follow))
    #expect(!DirectText.tunnelCheckedByDefault(mode: .locked))
}

@Test func tunnelChoiceLines() {
    let checked = DirectText.tunnelChoice(tunnel: .up, carrier: wifi, target: ethernet, checked: true)
    #expect(checked == .init(text: "Tunnel · Wi-Fi → Ethernet (dock) · sans coupure", enabled: true, willMove: true))
    let unchecked = DirectText.tunnelChoice(tunnel: .up, carrier: wifi, target: ethernet, checked: false)
    #expect(unchecked == .init(text: "Tunnel · reste sur Wi-Fi", enabled: true, willMove: false))
    let off = DirectText.tunnelChoice(tunnel: .off, carrier: nil, target: ethernet, checked: true)
    #expect(off == .init(text: "Tunnel · coupé, non concerné", enabled: false, willMove: false))
    let already = DirectText.tunnelChoice(tunnel: .up, carrier: ethernet, target: ethernet, checked: true)
    #expect(already == .init(text: "Tunnel · déjà sur Ethernet (dock)", enabled: false, willMove: false))
    #expect(DirectText.tunnelChoice(tunnel: .up, carrier: nil, target: ethernet, checked: false).text == "Tunnel · reste sur route par défaut")
}

@Test func directLineAndMenuTitle() {
    #expect(DirectText.directLine(from: wifi, to: ethernet) == "Trafic direct · Wi-Fi → Ethernet (dock) · nouvelles connexions")
    // Mesuré le 30/11 : les sessions ouvertes ne sont PAS coupées tant que l'ancien lien est branché.
    let warning = DirectText.baseWarning(from: wifi, to: phone)
    #expect(warning.contains("Les nouvelles connexions passeront par iPhone USB."))
    #expect(warning.contains("restent sur Wi-Fi tant qu'il est branché"))
    #expect(!warning.contains("coupées"))
    #expect(DirectText.baseWarning(from: nil, to: phone).contains("restent sur l'ancien lien"))
    #expect(DirectText.menuTitle(directName: "Wi-Fi") == "TRAFIC DIRECT · Wi-Fi")
    #expect(DirectText.menuTitle(directName: nil) == "TRAFIC DIRECT · aucune interface")
}

// MARK: - Avertissements

@Test func extraWarningsForMobileAndLeavingHome() {
    #expect(DirectText.extraWarnings(target: ethernet, leavesHome: false).isEmpty)
    let mobile = DirectText.extraWarnings(target: phone, leavesHome: false)
    #expect(mobile.count == 1)
    #expect(mobile[0].contains("forfait"))
    let router = InterfaceInfo(name: "en2", index: 22, displayName: "Dock", isUp: true, hasIPv4: true, kind: .mobileRouter)
    #expect(DirectText.extraWarnings(target: router, leavesHome: false).first?.contains("routeur mobile") == true)
    let both = DirectText.extraWarnings(target: phone, leavesHome: true)
    #expect(both.count == 2)
    #expect(both[1].contains("Pi-hole"))
}

@Test func leavingHomeIsAboutTheHomeSubnet() {
    let home = "192.168.0.0/24"
    #expect(DirectText.leavesHome(currentIPv4: ["192.168.0.20"], targetIPv4: ["192.0.0.2"], homeSubnet: home))
    #expect(!DirectText.leavesHome(currentIPv4: ["192.168.0.20"], targetIPv4: ["192.168.0.77"], homeSubnet: home),
            "Wi-Fi vers Ethernet de la maison : on reste chez soi")
    #expect(!DirectText.leavesHome(currentIPv4: ["192.0.0.2"], targetIPv4: ["192.168.10.5"], homeSubnet: home),
            "on n'y était pas")
    #expect(!DirectText.leavesHome(currentIPv4: [], targetIPv4: [], homeSubnet: home))
}

// MARK: - Étapes

@Test func stepsAreMarkedAsTheSwitchAdvances() {
    typealias Step = DirectText.Step
    #expect(DirectText.steps(phase: .preflight, targetName: "Ethernet", tunnelMoves: true) == [
        Step(mark: .running, text: "pré-vol · DNS et TCP par Ethernet"),
        Step(mark: .waiting, text: "tunnel → Ethernet · sans coupure"),
        Step(mark: .waiting, text: "ordre des services"),
        Step(mark: .waiting, text: "vérification · 2 cibles, sous 20 s"),
    ])
    #expect(DirectText.steps(phase: .order, targetName: "Ethernet", tunnelMoves: true).map(\.mark) == [.done, .done, .running, .waiting])
    // Sans le tunnel : trois étapes.
    #expect(DirectText.steps(phase: .verify, targetName: "Ethernet", tunnelMoves: false).map(\.mark) == [.done, .done, .running])
    #expect(DirectText.steps(phase: .verify, targetName: "Ethernet", tunnelMoves: false).map(\.mark.rawValue) == ["✓", "✓", "…"])
}

@Test func rollbackShowsTheFailedVerification() {
    let steps = DirectText.steps(phase: .rollback, targetName: "Ethernet", tunnelMoves: false)
    #expect(steps.map(\.mark) == [.done, .done, .failed, .running])
    #expect(steps.last?.text == "retour arrière")
}

// MARK: - Résultat et événement

@Test func sixOutcomesHaveTheirLabel() {
    #expect(DirectText.result(report(.committed), targetName: "Ethernet", originName: "Wi-Fi") == LineText("ok · trafic direct sur Ethernet", .good))
    #expect(DirectText.result(report(.rolledBack), targetName: "Ethernet", originName: "Wi-Fi") == LineText("retour arrière · Wi-Fi conservé", .bad))
    #expect(DirectText.result(report(.refused), targetName: "iPhone USB", originName: "Wi-Fi").text == "refusé au pré-vol · iPhone USB ne joint pas Internet")
    #expect(DirectText.result(report(.tunnelRefused), targetName: "Ethernet", originName: nil).text == "le tunnel n'a pas basculé · rien n'a changé")
    #expect(DirectText.result(report(.orderFailed, reason: "ordre des services non écrit : autorisation refusée"), targetName: "Ethernet", originName: nil).text
            == "ordre des services non écrit · autorisation refusée")
    #expect(DirectText.result(report(.stuck), targetName: "Ethernet", originName: nil).tone == .bad)
}

@Test func directSwitchEvents() {
    let now = Date(timeIntervalSince1970: 1_796_100_000)
    let ok = AppEvent.directSwitched(report(.committed, verifyMs: 580.2, tunnelMoved: true), targetName: "iPhone USB", originName: "Wi-Fi", at: now)
    #expect(ok.kind == .switching)
    #expect(ok.severity == .good)
    #expect(ok.text == "Trafic direct Wi-Fi → iPhone USB · vérifié en 580 ms · tunnel compris")
    let back = AppEvent.directSwitched(report(.rolledBack), targetName: "iPhone USB", originName: "Wi-Fi", at: now)
    #expect(back.severity == .bad)
    #expect(back.text == "Trafic direct vers iPhone USB annulé · retour sur Wi-Fi")
    #expect(AppEvent.directSwitched(report(.refused), targetName: "iPhone USB", originName: nil, at: now).text
            == "Trafic direct vers iPhone USB refusé au pré-vol")
}
