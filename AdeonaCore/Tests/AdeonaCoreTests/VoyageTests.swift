// SPDX-License-Identifier: AGPL-3.0-or-later
// Mode Voyage, volet T : routes annoncées (complément des plages locales), test du portail, textes.

import Foundation
import Testing
@testable import AdeonaCore

/// Vrai si `address` tombe dans l'un des préfixes.
private func covered(_ address: String, by prefixes: [String]) -> Bool {
    let bits = address.contains(":") ? 128 : 32
    guard let host = Voyage.Prefix("\(address)/\(bits)") else { return false }
    return prefixes.compactMap { Voyage.Prefix($0) }.contains { $0.contains(host) }
}

@Test func voyageRoutesCoverInternetButNotTheLocalNetworks() {
    let routes = Voyage.routesIPv4
    #expect(covered("1.1.1.1", by: routes))
    #expect(covered("203.0.113.7", by: routes))
    #expect(covered("8.8.8.8", by: routes))
    #expect(covered("223.255.255.255", by: routes))
    // T8 : réseau local et tailnet restent en direct.
    #expect(!covered("192.168.1.20", by: routes))
    #expect(!covered("10.0.0.5", by: routes))
    #expect(!covered("172.20.3.4", by: routes))
    #expect(!covered("100.100.10.45", by: routes))
    #expect(!covered("169.254.10.10", by: routes))
    #expect(!covered("224.0.0.251", by: routes))
    // Bords des plages exclues.
    #expect(covered("100.63.255.255", by: routes))
    #expect(covered("100.128.0.0", by: routes))
    #expect(covered("172.15.255.255", by: routes))
    #expect(covered("172.32.0.0", by: routes))
}

@Test func voyageRoutesAreFewAndDisjoint() {
    let routes = Voyage.routesIPv4.compactMap { Voyage.Prefix($0) }
    #expect(routes.count == Voyage.routesIPv4.count)
    // 51 préfixes IPv4 (même compte que le module ipaddress de Python, 10/12) ; IPv6 : 2000::/3 seul.
    #expect(routes.count == 51)
    #expect(Voyage.routesIPv6 == ["2000::/3"])
    for (i, a) in routes.enumerated() {
        for b in routes[(i + 1)...] { #expect(!a.overlaps(b)) }
    }
}

@Test func voyageIPv6KeepsLocalAddressesOut() {
    let routes = Voyage.routesIPv6
    #expect(covered("2606:4700:4700::1111", by: routes))
    #expect(!covered("fd7a:115c:a1e0::9f2b:c372", by: routes))
    #expect(!covered("fe80::1", by: routes))
    #expect(!covered("ff02::1", by: routes))
    // Préfixe NAT64 (CLAT d'un iPhone sur réseau mobile, 11/12) : jamais dans le tunnel, sinon boucle.
    #expect(!covered("64:ff9b::b3ed:60ca", by: routes))
    #expect(!covered("64:ff9b:1::1", by: routes))
    #expect(Voyage.routesIPv6.allSatisfy { Voyage.Prefix($0) != nil })
}

@Test func voyageResolvesThroughTheHubAndBlocksIPv6() {
    // L'adresse IPv6 du tunnel est locale (fc00::/7), donc hors des routes Internet du mode.
    #expect(!covered(Voyage.ipv6Placeholder, by: Voyage.routesIPv6))
    #expect(Voyage.Prefix("\(Voyage.ipv6Placeholder)/128") != nil)
}

@Test func complementOfNothingIsEverything() {
    #expect(Voyage.complement(of: [], bits: 32) == ["0.0.0.0/0"])
    #expect(Voyage.complement(of: ["0.0.0.0/0"], bits: 32).isEmpty)
    #expect(Voyage.complement(of: ["128.0.0.0/1"], bits: 32) == ["0.0.0.0/1"])
}

@Test func prefixesAreReadStrictly() {
    #expect(Voyage.Prefix("10.1.2.3/8")?.description == "10.0.0.0/8")
    #expect(Voyage.Prefix("10.0.0.0/33") == nil)
    #expect(Voyage.Prefix("pas une adresse/8") == nil)
    #expect(Voyage.Prefix("fc00::/7")?.description == "fc00:0:0:0:0:0:0:0/7")
}

@Test func thePortalIsOpenOnlyOnApplesPage() {
    let apple = "<HTML><HEAD><TITLE>Success</TITLE></HEAD><BODY>Success</BODY></HTML>"
    #expect(Voyage.portalOpen(status: 200, body: apple))
    #expect(!Voyage.portalOpen(status: 302, body: apple))
    #expect(!Voyage.portalOpen(status: 200, body: "<html>Bienvenue à l'hôtel, acceptez les conditions</html>"))
}

@Test func voyageLinesLeadWithTheGlyph() {
    #expect(VoyageText.line(.active).tone == .good)
    #expect(VoyageText.line(.active).text.hasPrefix("◉"))
    #expect(VoyageText.line(.waitingPortal("pas de réponse")).text.contains("portail"))
    #expect(VoyageText.line(.failed("x")).tone == .bad)
    #expect(VoyageText.line(.off).tone == .neutral)
}

/// Essai : une adresse IPv4 littérale traduite en NAT64 par macOS sortait en direct.
@Test func nat64GoesThroughTheTunnelExceptTheHub() {
    let routes = Voyage.routesIPv6(hubIPv4: ["203.0.113.7"])
    #expect(routes.first == "2000::/3")
    #expect(routes.count == 1 + 32)                          // /97 … /128 autour de l'adresse du hub
    #expect(routes.allSatisfy { Voyage.Prefix($0) != nil })
    #expect(covered("64:ff9b::101:101", by: routes))         // 1.1.1.1 traduit : par le tunnel
    #expect(covered("64:ff9b::cb00:7108", by: routes))       // 203.0.113.8, voisin du hub
    #expect(!covered("64:ff9b::cb00:7107", by: routes))      // le hub lui-même : hors tunnel
    #expect(!covered(Voyage.ipv6Placeholder, by: routes))
}

@Test func withoutAKnownHubAddressNat64StaysOut() {
    #expect(Voyage.routesIPv6(hubIPv4: []) == ["2000::/3"])
    #expect(Voyage.routesIPv6(hubIPv4: ["2001:db8::1"]) == ["2000::/3"])
}

// MARK: - Sortie Maison

@Test func homeExitFallsBackAfterThreeFailuresWithTheTunnelUp() {
    var watch = HomeExitWatch()
    #expect(watch.internetCheck(ok: false, tunnelAnswers: true) == .none)   // rien à surveiller
    watch.homeExitApplied()
    #expect(watch.internetCheck(ok: false, tunnelAnswers: true) == .none)
    #expect(watch.internetCheck(ok: true, tunnelAnswers: true) == .none)    // une réponse remet à zéro
    #expect(watch.internetCheck(ok: false, tunnelAnswers: true) == .none)
    #expect(watch.internetCheck(ok: false, tunnelAnswers: false) == .none)  // tunnel en panne : non compté
    #expect(watch.internetCheck(ok: false, tunnelAnswers: true) == .none)
    #expect(watch.internetCheck(ok: false, tunnelAnswers: true) == .fallBack)
    #expect(watch.hasFallenBack)
}

@Test func theReturnIsOfferedOnceAfterThreeAnswersInARow() {
    var watch = HomeExitWatch()
    watch.homeExitApplied()
    for _ in 0..<HomeExitWatch.failuresBeforeFallback { _ = watch.internetCheck(ok: false, tunnelAnswers: true) }
    #expect(watch.homeCheck(ok: true) == .none)
    #expect(watch.homeCheck(ok: false) == .none)   // une absence remet à zéro
    #expect(watch.homeCheck(ok: true) == .none)
    #expect(watch.homeCheck(ok: true) == .none)
    #expect(watch.homeCheck(ok: true) == .offerReturn)
    #expect(watch.homeCheck(ok: true) == .none)    // proposé une fois
    #expect(!watch.hasFallenBack)
    watch.reset()
    #expect(watch.state == .idle)
}

@Test func theExitLineSaysWhereTrafficLeaves() {
    #expect(VoyageText.exitLabel(.relay) == "Relais")
    #expect(VoyageText.exitLabel(.home) == "Maison")
    #expect(VoyageText.exitLine(wanted: .home, applied: .home, fellBack: false, homeName: "Maison").text
            == "Sortie par Maison : son adresse, pour le streaming. Changer de sortie coupe une fois les connexions ouvertes.")
    #expect(VoyageText.exitLine(wanted: .home, applied: .relay, fellBack: false, homeName: "Maison").tone == .warning)
    #expect(VoyageText.exitLine(wanted: .relay, applied: .relay, fellBack: true, homeName: "Maison").text.hasPrefix("⚠ Maison ne répond plus"))
    #expect(NoticeText.homeExitBack(homeName: "Maison").offersHomeExit)
    #expect(NoticeText.homeExitDown(homeName: "Maison").subject == .homeExit)
}
