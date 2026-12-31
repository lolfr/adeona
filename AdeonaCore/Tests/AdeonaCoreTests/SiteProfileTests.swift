// SPDX-License-Identifier: AGPL-3.0-or-later
// Profil de site (cadrage de publication du 14/12, §6) : lecture du fichier au format wg-quick.

import Foundation
import Testing
@testable import AdeonaCore

struct SiteProfileTests {
    @Test func theExampleReadsWithoutAnyProblem() {
        let read = SiteProfileFile.parse(SiteProfileFile.example)
        #expect(read.problems.isEmpty)
        #expect(read.profile.home == SiteProfile.Home(subnet: "192.0.2.0/24", route: "192.0.2.0/23",
                                                      broker: .init(host: "192.0.2.10", port: 8883),
                                                      brokerName: "broker.example.org"))
        #expect(read.profile.hub == SiteProfile.Hub(network: "198.51.100.0/24", dns: ["198.51.100.1"],
                                                    speedtest: .init(host: "198.51.100.1", port: 5201),
                                                    speedtestCeilingMbps: 500,
                                                    homeExitAddress: "198.51.100.11", homeExitDNS: ["192.0.2.10"]))
        #expect(read.profile.probes?.topics == "probes")
        #expect(read.profile.probes?.identity == "adeona-mac")
    }

    @Test func noFileMeansAnEmptyProfile() {
        let read = SiteProfileFile.parse("")
        #expect(read.profile.isEmpty && read.problems.isEmpty)
    }

    @Test func sectionsAndKeysIgnoreCaseLikeWgQuick() {
        let read = SiteProfileFile.parse("""
        [hub]
        NETWORK = 198.51.100.0/24   # commentaire en fin de ligne
        dns = 198.51.100.1, 198.51.100.2
        """)
        #expect(read.problems.isEmpty)
        #expect(read.profile.hub?.dns == ["198.51.100.1", "198.51.100.2"])
        #expect(read.profile.hub?.speedtest == nil)
    }

    @Test func aBadValueIsReportedWithItsLineAndDropsOnlyItsSection() {
        let read = SiteProfileFile.parse("""
        [Home]
        Subnet = 192.0.2.0
        Broker = 192.0.2.10:8883
        BrokerName = broker.example.org

        [Hub]
        Network = 198.51.100.0/24
        """)
        #expect(read.profile.home == nil)
        #expect(read.profile.hub?.network == "198.51.100.0/24")
        #expect(read.problems.first == SiteProfileProblem(line: 2, message:
            "Subnet : préfixe IPv4 illisible « 192.0.2.0 » (exemple : 192.0.2.0/24)"))
        #expect(read.problems.last?.description == "ligne 1 : [Home] ignorée : la maison ne sera pas reconnue")
    }

    @Test func aMissingKeyNamesTheSection() {
        let read = SiteProfileFile.parse("""
        [Probes]
        Broker = 192.0.2.10:8884
        Topics = probes
        """)
        #expect(read.profile.probes == nil)
        #expect(read.problems.map(\.description).contains("ligne 1 : [Probes] : « Identity » manquant"))
    }

    @Test func unknownSectionsKeysAndStrayLinesAreReported() {
        let read = SiteProfileFile.parse("""
        Network = 198.51.100.0/24
        [Maison]
        [Hub]
        Network = 198.51.100.0/24
        Netwrok = 198.51.100.0/24
        Network = 203.0.113.0/24
        juste du texte
        """)
        #expect(read.profile.hub?.network == "198.51.100.0/24")
        #expect(read.problems.map(\.line) == [1, 2, 5, 6, 7])
        #expect(read.problems[1].message.hasPrefix("section inconnue [Maison]"))
        #expect(read.problems[2].message == "clé inconnue « Netwrok » dans [Hub]")
    }

    @Test func endpointsNeedAHostAndAPort() {
        for bad in ["192.0.2.10", "192.0.2.10:", ":8883", "192.0.2.10:99999", "a b:1"] {
            let read = SiteProfileFile.parse("[Hub]\nNetwork = 198.51.100.0/24\nSpeedtest = \(bad)")
            #expect(read.profile.hub == nil, "\(bad)")
        }
        let named = SiteProfileFile.parse("[Hub]\nNetwork = 198.51.100.0/24\nSpeedtest = speed.example.org:5201")
        #expect(named.profile.hub?.speedtest?.host == "speed.example.org")
    }

    @Test func probeTopicsAreAPrefixWithoutWildcards() {
        let base = "[Probes]\nBroker = 192.0.2.10:8884\nIdentity = mac\n"
        #expect(SiteProfileFile.parse(base + "Topics = probes/").profile.probes?.topics == "probes")
        #expect(SiteProfileFile.parse(base + "Topics = probes/#").profile.probes == nil)
        #expect(SiteProfileFile.parse(base + "Topics = probes").profile.probes?.serverName == "192.0.2.10")
    }

    @Test func theHomeSiteOfTheProbesIsHomeUnlessNamed() {
        let base = "[Probes]\nBroker = 192.0.2.10:8884\nIdentity = mac\nTopics = probes\n"
        #expect(SiteProfileFile.parse(base).profile.probes?.homeSite == "home")
        #expect(SiteProfileFile.parse(base + "HomeSite = chalet").profile.probes?.homeSite == "chalet")
        #expect(SiteProfileFile.parse(base + "HomeSite = a/b").profile.probes == nil, "pas de séparateur de sujet")
        #expect(SiteProfileFile.parse(SiteProfileFile.example).profile.probes?.homeSite == "home")
    }

    /// Un profil enregistré avant la clé HomeSite (configuration du tunnel) se relit sans elle.
    @Test func aProfileSavedWithoutTheHomeSiteStillReads() throws {
        let old = #"{"probes":{"broker":{"host":"192.0.2.10","port":8884},"serverName":"192.0.2.10","identity":"mac","topics":"probes"}}"#
        let profile = try #require(SiteProfile(encoded: old))
        #expect(profile.probes?.homeSite == "home")
        #expect(profile.probes?.topics == "probes")
    }

    @Test func dnsServersAreIPv4Addresses() {
        #expect(SiteProfileFile.parse("[Hub]\nNetwork = 198.51.100.0/24\nDNS = dns.example.org").profile.hub == nil)
        #expect(SiteProfileFile.isIPv4Address("198.51.100.1"))
        #expect(!SiteProfileFile.isIPv4Address("198.51.100.01"))
        #expect(!SiteProfileFile.isIPv4Address("198.51.100"))
    }

    /// Transport vers l'extension : le profil arrive identique.
    @Test func theProfileCrossesToTheExtensionUnchanged() {
        let profile = SiteProfileFile.parse(SiteProfileFile.example).profile
        #expect(SiteProfile(encoded: profile.encoded) == profile)
        #expect(SiteProfile(encoded: SiteProfile.empty.encoded)?.isEmpty == true)
        #expect(SiteProfile(encoded: "pas du json") == nil)
    }
}

@Test func withoutAHomeNothingIsSaidAboutLeavingIt() {
    // Pas de `[Home]` : on ne sait pas où est la maison, donc on ne prévient de rien.
    #expect(!DirectText.leavesHome(currentIPv4: ["192.0.2.20"], targetIPv4: ["198.51.100.7"], homeSubnet: nil))
    #expect(DirectText.leavesHome(currentIPv4: ["192.0.2.20"], targetIPv4: ["198.51.100.7"], homeSubnet: "192.0.2.0/24"))
    // Sans réseau du hub, aucun préfixe n'est « du hub », et ce n'est pas un défaut d'enregistrement.
    let document = WgQuickDocument(text: "[Peer]\nAllowedIPs = 10.0.0.1/32, 192.0.2.10/32\n")
    let form = TunnelForm(document: document, hubNetwork: nil)
    #expect(form.hubPrefixes.isEmpty && form.splitPrefixes == ["10.0.0.1/32", "192.0.2.10/32"])
    #expect(!form.problems(hubNetwork: nil).contains { $0.hasPrefix("Aucun préfixe du hub") })
    #expect(TunnelForm(document: document, hubNetwork: "10.0.0.0/24").hubPrefixes == ["10.0.0.1/32"])
}

// MARK: - Page Profil des Réglages (lot 1c)

@Test func profilePageSaysWhatEachSectionTurnsOn() throws {
    let full = SiteProfileFile.parse(SiteProfileFile.example).profile
    #expect(SiteProfileText.file(exists: true, unreadable: nil, profile: full, problems: 0) == LineText("✓ Lu, 3 sections sur 3.", .good))
    #expect(SiteProfileText.home(full).tone == .good && SiteProfileText.home(full).text.hasPrefix("✓ Maison : "))
    #expect(SiteProfileText.hub(full).tone == .good)
    #expect(SiteProfileText.probes(full).tone == .good)

    // Rien : chaque ligne dit ce qui est éteint, sans alarme.
    let none = SiteProfile.empty
    #expect(SiteProfileText.file(exists: false, unreadable: nil, profile: none, problems: 0).text.hasPrefix("— Aucun fichier"))
    #expect(SiteProfileText.home(none).tone == .neutral && SiteProfileText.hub(none).text.contains("ni mode Voyage"))
    #expect(SiteProfileText.probes(none).text.contains("reste fermé"))

    // Maison sans hub : non reconnue, et c'est dit.
    var homeOnly = full
    homeOnly.hub = nil
    #expect(SiteProfileText.home(homeOnly).tone == .warning && SiteProfileText.home(homeOnly).text.contains("sans [Hub]"))
    // Les sections présentes sont comptées (elles valaient toujours 3 avant le 16/12).
    #expect(SiteProfileText.file(exists: true, unreadable: nil, profile: homeOnly, problems: 0) == LineText("✓ Lu, 2 sections sur 3.", .neutral))
    var probesOnly = SiteProfile.empty
    probesOnly.probes = full.probes
    #expect(SiteProfileText.file(exists: true, unreadable: nil, profile: probesOnly, problems: 0).text == "✓ Lu, 1 section sur 3.")
    #expect(SiteProfileText.file(exists: true, unreadable: nil, profile: .empty, problems: 0).text == "✓ Lu, aucune section valable.")

    // Hub incomplet : ce qui manque est nommé.
    var bareHub = full
    bareHub.hub = SiteProfile.Hub(network: "198.51.100.0/24")
    let line = SiteProfileText.hub(bareHub)
    #expect(line.tone == .warning && line.text.contains("pas de mode Voyage") && line.text.contains("pas de débit par le tunnel"))

    // Défauts et fichier illisible.
    #expect(SiteProfileText.file(exists: true, unreadable: nil, profile: full, problems: 2).text == "⚠ Lu, 3 sections sur 3, 2 défauts ci-dessous.")
    #expect(SiteProfileText.file(exists: true, unreadable: "illisible", profile: full, problems: 0).tone == .bad)
}

// MARK: - Sortie Maison du mode Voyage

@Test func homeExitIsOptionalAndReadWithOrWithoutItsPrefix() {
    let read = SiteProfileFile.parse("""
    [Hub]
    Network = 198.51.100.0/24
    DNS = 198.51.100.1
    HomeExitAddress = 198.51.100.11/32
    HomeExitDNS = 192.0.2.10, 192.0.2.11
    """)
    #expect(read.problems.isEmpty)
    let hub = read.profile.hub
    #expect(hub?.homeExitAddress == "198.51.100.11")
    #expect(hub?.homeExitDNS == ["192.0.2.10", "192.0.2.11"])
    #expect(hub?.hasHomeExit == true)
    #expect(hub?.voyageDNS(for: .home) == ["192.0.2.10", "192.0.2.11"])
    #expect(hub?.voyageDNS(for: .relay) == ["198.51.100.1"])

    let plain = SiteProfileFile.parse("[Hub]\nNetwork = 198.51.100.0/24\nDNS = 198.51.100.1\n").profile.hub
    #expect(plain?.homeExitAddress == nil && plain?.hasHomeExit == false)
    #expect(plain?.voyageDNS(for: .home) == ["198.51.100.1"])
}

@Test func homeExitWithoutItsOwnResolverUsesTheVoyageOne() {
    let hub = SiteProfileFile.parse("[Hub]\nNetwork = 198.51.100.0/24\nDNS = 198.51.100.1\nHomeExitAddress = 198.51.100.11\n").profile.hub
    #expect(hub?.hasHomeExit == true)
    #expect(hub?.voyageDNS(for: .home) == ["198.51.100.1"])
}

@Test func aBadHomeExitIsReportedAndDropsTheHub() {
    let read = SiteProfileFile.parse("[Hub]\nNetwork = 198.51.100.0/24\nHomeExitAddress = 198.51.100.0/24\n")
    #expect(read.profile.hub == nil)
    #expect(read.problems.first?.message == "HomeExitAddress : une adresse IPv4 attendue, pas « 198.51.100.0/24 »")
    let lone = SiteProfileFile.parse("[Hub]\nNetwork = 198.51.100.0/24\nHomeExitDNS = 192.0.2.10\n")
    #expect(lone.profile.hub?.hasHomeExit == false)
    #expect(lone.problems.map(\.message) == ["HomeExitDNS sans HomeExitAddress : ignoré, pas de sortie Maison"])
}

@Test func aProfileSavedBeforeTheHomeExitStillDecodes() throws {
    // Profil remis à l'extension par une app plus ancienne : sans les clés de la sortie Maison.
    let old = #"{"hub":{"dns":["198.51.100.1"],"network":"198.51.100.0/24"}}"#
    let profile = try #require(SiteProfile(encoded: old))
    #expect(profile.hub?.homeExitAddress == nil)
    #expect(profile.hub?.homeExitDNS == [])
    let roundTrip = SiteProfile(hub: .init(network: "198.51.100.0/24", dns: ["198.51.100.1"],
                                           homeExitAddress: "198.51.100.11", homeExitDNS: ["192.0.2.10"]))
    #expect(SiteProfile(encoded: roundTrip.encoded) == roundTrip)
}
