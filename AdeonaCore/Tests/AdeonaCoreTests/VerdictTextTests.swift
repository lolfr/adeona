// SPDX-License-Identifier: AGPL-3.0-or-later
// Affichage du verdict (F8 lot 4) : la ligne, la matrice des sites.

import Foundation
import Testing
@testable import AdeonaCore

private let noon = ISO8601DateFormatter().date(from: "2026-12-08T12:00:00Z")!

@Test func nothingWrongShowsNothing() {
    #expect(VerdictText.line(Verdict(.none, "Tout répond.")) == nil)
}

@Test func aLocatedOutageNamesThePlaceFirst() {
    let line = VerdictText.line(Verdict(.hub, "Le VPS ne répond pas ; Internet marche."))
    #expect(line?.text == "✕ Panne · HUB · Le VPS ne répond pas ; Internet marche.")
    #expect(line?.tone == .bad)
}

@Test func anUndeterminedOutageIsNotShownAsLocated() {
    let line = VerdictText.line(Verdict(.undetermined, "La maison ne répond pas : elle, ou son tunnel vers le hub. Sondes non lues."))
    #expect(line?.text.hasPrefix("◎ Panne non localisée · ") == true)
    #expect(line?.tone == .warning)
}

@Test func aRefusedReturnSaysWhyTheBetterLinkIsLeftAlone() {
    #expect(VerdictText.refusedReturn(targetName: "Wi-Fi", carrierName: "USB iPhone").text
            == "◎ Wi-Fi ne sort pas encore · le tunnel reste sur USB iPhone")
    #expect(VerdictText.refusedReturn(targetName: "Wi-Fi", carrierName: nil).text
            == "◎ Wi-Fi ne sort pas encore · le tunnel reste sur le lien actuel")
}

@Test func theMatrixListsLastValuesAndSilencesStaleOnes() {
    var board = ProbeBoard()
    board.note(topic: "probes/vps/measure/home-tunnel",
               payload: Data(#"{"ts":"2026-12-08T11:59:50Z","rtt_ms":[18.5],"loss":0.0}"#.utf8))
    board.note(topic: "probes/vps/measure/mac",
               payload: Data(#"{"ts":"2026-12-08T11:59:50Z","rtt_ms":[],"loss":1.0}"#.utf8))
    board.note(topic: "probes/home/measure/vps-tunnel",
               payload: Data(#"{"ts":"2026-12-08T09:00:00Z","rtt_ms":[18],"loss":0.0}"#.utf8))
    let rows = board.rows(now: noon)
    #expect(rows.map(\.id) == ["home/vps-tunnel", "vps/home-tunnel", "vps/mac"], "par site, puis par cible")
    // Sonde de la maison muette depuis 3 h : sa mesure ne dit plus rien, jamais « répond ».
    #expect(rows[0].reach == .unknown)
    #expect(!rows[0].isFresh)
    #expect(rows[0].rttMs == nil)
    #expect(rows[1].reach == .ok)
    #expect(rows[1].rttMs == 18.5)
    #expect(rows[1].age == 10)
    #expect(rows[2].reach == .ko)
}

@Test func targetsAreExplainedInPlainWords() {
    #expect(ProbeTargets.meaning(site: "vps", target: "home-tunnel") == "le tunnel de la maison vers le hub")
    #expect(ProbeTargets.meaning(site: "home", target: "public-dns") == "Internet, vu de ce site")
    #expect(ProbeTargets.meaning(site: "vps", target: "inconnue") == nil)
    #expect(ProbeTargets.siteLabel("vps") == "Hub (VPS)")
    #expect(ProbeTargets.siteLabel("home") == "Maison")
    #expect(ProbeTargets.siteLabel("home", homeName: "Chalet") == "Chalet")
    // Le site de la maison vient du profil ; les cibles qui la visent en dérivent.
    let chalet = ProbeTargets(homeSite: "chalet")
    #expect(chalet.homeTunnel == "chalet-tunnel" && chalet.homeOther == "chalet-tailscale")
    #expect(ProbeTargets.meaning(site: "vps", target: "chalet-tunnel", homeSite: "chalet") == "le tunnel de la maison vers le hub")
    #expect(ProbeTargets.meaning(site: "vps", target: "home-tunnel", homeSite: "chalet") == nil)
    #expect(ProbeTargets.meaning(site: "chalet", target: "vps-tunnel", homeSite: "chalet") == "le hub, par le tunnel")
    #expect(ProbeTargets.siteLabel("chalet", homeName: "Chalet", homeSite: "chalet") == "Chalet")
    #expect(VerdictText.reach(.unknown) == "— non mesuré")
    #expect(VerdictText.age(240) == "il y a 4 min")
}
