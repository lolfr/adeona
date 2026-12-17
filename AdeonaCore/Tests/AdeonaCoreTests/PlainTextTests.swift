// SPDX-License-Identifier: AGPL-3.0-or-later
// Vocabulaire grand public (refonte d'interface du 12/12) : qualité, phrases d'état, chaîne de la panne.

import Foundation
import Testing
@testable import AdeonaCore

private let wifi = InterfaceInfo(name: "en0", index: 14, displayName: "Wi-Fi", isUp: true, hasIPv4: true, kind: .wifi)
private let ethernet = InterfaceInfo(name: "en7", index: 21, displayName: "Ethernet", isUp: true, hasIPv4: true, kind: .ethernet)
private let iphone = InterfaceInfo(name: "en9", index: 30, displayName: "iPhone USB", isUp: false, hasIPv4: false, kind: .iphone)

private func state(tunnel: TunnelPhase = .up, carrier: UInt32 = 14, health: MonitorHealth? = .healthy,
                   rtt: Double? = 18) -> UIState {
    UIState.derive(UIInputs(interfaces: [wifi, ethernet, iphone], tunnel: tunnel, carrierIndex: carrier,
                            health: health, directName: "en0", rttMs: rtt))
}

@Test func qualityFollowsTheGlyphThresholds() {
    #expect(Quality.of(score: 95, usable: true) == .excellent)
    #expect(Quality.of(score: 90, usable: true) == .excellent)
    #expect(Quality.of(score: 89, usable: true) == .good)
    #expect(Quality.of(score: 50, usable: true) == .fair)
    #expect(Quality.of(score: 10, usable: true) == .poor)
    #expect(Quality.of(score: 0, usable: true) == .silent)
    #expect(Quality.of(score: nil, usable: true) == .measuring)
    #expect(Quality.of(score: 95, usable: false) == .unavailable)
}

@Test func theMeterSaysWhatTheWordSays() {
    #expect(Quality.excellent.bars == 4)
    #expect(Quality.poor.bars == 1)
    #expect(Quality.silent.bars == 0)
    #expect(Quality.fair.tone == .warning)
    #expect(Quality.silent.tone == .bad)
}

@Test func allGoodNamesTheConnectionAndTheConsequence() {
    let text = PlainText.summary(state(), mode: .follow)
    #expect(text == "Le Mac passe par « Wi-Fi » et le tunnel répond en 18 ms. En cas de panne, Adeona change seule de connexion sans couper vos sessions.")
    #expect(PlainText.title(.allGood) == "Tout fonctionne")
}

@Test func degradedSaysWhatHappensNextDependingOnTheMode() {
    let degraded = state(health: .degraded)
    #expect(PlainText.summary(degraded, mode: .follow, mutedSeconds: 24)
            == "Le relais ne répond plus par « Wi-Fi » depuis 24 s. Adeona cherche une autre connexion.")
    #expect(PlainText.summary(degraded, mode: .manual).hasSuffix("passez en mode Automatique."))
}

@Test func tunnelOffSaysTrafficGoesDirect() {
    #expect(PlainText.summary(state(tunnel: .off), mode: .follow)
            == "Le trafic passe en direct par « Wi-Fi ». Rien ne passe par le relais.")
}

@Test func modesAreRenamedAndListedAutomaticFirst() {
    #expect(PlainText.modes == [.follow, .manual, .locked])
    #expect(PlainText.modes.map(PlainText.modeLabel) == ["Automatique", "Manuel", "Fixe"])
    #expect(PlainText.modeHelp(.follow, order: FallbackOrder(kinds: [.ethernet, .wifi]))
            == "En cas de panne, Adeona passe seule à la connexion de secours suivante : Ethernet, Wi-Fi. "
               + "Quand la connexion habituelle revient, il y retourne seul au bout d'une à deux minutes, ou tout de suite si vous la choisissez.")
}

@Test func anAutomaticFallbackSaysHowAndWhenItComesBack() {
    let metered = PlainText.backupNotice(carrierName: "USB iPhone", metered: true)
    #expect(metered.text == "◎ Connexion de secours : « USB iPhone », au forfait · retour automatique une à deux minutes "
            + "après celui de la connexion habituelle, ou tout de suite en la choisissant")
    #expect(metered.tone == .warning)
    let free = PlainText.backupNotice(carrierName: nil, metered: false)
    #expect(free.text.hasPrefix("◎ Connexion de secours en service · retour automatique "))
    #expect(!free.text.contains("forfait"))
}

@Test func homeAccessIsDescribedWithoutTheWordHub() {
    #expect(PlainText.routeTitle(tunnel: .up, routing: .automatic, splitOn: false) == "Direct")
    #expect(PlainText.routeTitle(tunnel: .up, routing: .automatic, splitOn: true) == "Par le relais")
    #expect(PlainText.routeTitle(tunnel: .off, routing: .automatic, splitOn: true) == "Sans relais")
    #expect(!PlainText.routeSentence(tunnel: .up, routing: .always, splitOn: nil).contains("hub"))
}

@Test func measuresAreCommented() {
    #expect(PlainText.responseComment(12) == "Idéal pour la visio et le jeu")
    #expect(PlainText.responseComment(nil) == "Aucune réponse")
    #expect(PlainText.lossText(2.5) == "2,5 % de pertes")
    #expect(PlainText.shortMeasures(InterfaceMetrics(score: 92, rttMs: 12.4, lossPct: 0, jitterMs: 1, rounds: 20, history: []))
            == "Réactivité 12 ms · aucune perte")
}

@Test func rolesNumberTheFallbacksInOrder() {
    let current = state()
    let byIndex = Dictionary(uniqueKeysWithValues: current.rows.map { ($0.info.index, $0) })
    #expect(PlainText.role(byIndex[14]!, in: current, order: .standard) == "Utilisée")
    #expect(PlainText.role(byIndex[21]!, in: current, order: .standard) == "Secours n° 1")
    #expect(PlainText.role(byIndex[30]!, in: current, order: .standard) == "Non branchée")
}

@Test func theOutageChainPointsAtTheBrokenHop() {
    let sight = MacSight(publicTarget: .ko, hubDirect: .ko, hubTunnel: .ok, home: .ok)
    let hops = PlainText.hops(sight, verdict: Verdict.locate(mac: sight))
    #expect(hops.map(\.name) == ["Ce réseau", "Internet", "Relais", "Tunnel", "Maison"])
    #expect(hops.map(\.status) == [.ok, .failing, .ok, .ok, .ok])
}

@Test func aNetworkThatLetsNothingOutIsTheFirstHop() {
    let sight = MacSight(publicTarget: .ko, hubDirect: .ko, hubTunnel: .unknown, home: .unknown)
    let verdict = Verdict.locate(mac: sight)
    #expect(verdict.place == .mac)
    #expect(PlainText.hops(sight, verdict: verdict).first?.status == .failing)
    #expect(PlainText.hops(sight, verdict: verdict).last?.name == "Maison")
    #expect(PlainText.hops(sight, verdict: verdict, homeName: "Chalet").last?.name == "Chalet")
    #expect(PlainText.diagnosis(verdict)?.hasPrefix("Le problème vient du réseau") == true)
}

@Test func noTroubleNoDiagnosis() {
    #expect(PlainText.diagnosis(Verdict(.none, "Tout répond.")) == nil)
}

@Test func journalKindsArePlainWords() {
    #expect(AppEvent.Kind.allCases.map(PlainText.eventKind) == ["Changement", "Problème", "Accès maison", "Tunnel"])
}

@Test func switchStepsAvoidBenchJargon() {
    #expect(PlainText.switchStep(.preflight, previousName: nil).text == "Vérification de la nouvelle connexion…")
    #expect(PlainText.switchStep(.rollback, previousName: "Wi-Fi").text == "Échec : retour sur Wi-Fi…")
    #expect(PlainText.switchStep(.rollback, previousName: "Wi-Fi").tone == .bad)
}
