// SPDX-License-Identifier: AGPL-3.0-or-later
// Adeona — les mots de la page Profil des Réglages (lot 1c du cadrage de publication).
// Une ligne par section du profil : ce qu'elle allume, ou ce qui est éteint faute d'elle. Le symbole
// en tête porte le sens (la forme d'abord, la couleur ensuite).

import Foundation

public enum SiteProfileText {
    /// État du fichier lui-même.
    public static func file(exists: Bool, unreadable: String?, profile: SiteProfile, problems: Int) -> LineText {
        if let unreadable { return LineText(tr("✕ Fichier \(unreadable). Le profil lu avant reste en service."), .bad) }
        guard exists else {
            return LineText(tr("— Aucun fichier : profil vide. Connexions, bascules et débits Internet fonctionnent ; la maison, le hub et les sondes attendent leur section."))
        }
        // Des booléens, pas les sections : rangées dans un tableau d'Any, elles ne valaient jamais nil.
        let sections = [profile.home != nil, profile.hub != nil, profile.probes != nil].filter { $0 }.count
        let read = sections == 0 ? tr("aucune section valable")
            : sections == 1 ? tr("1 section sur 3") : tr("\(sections) sections sur 3")
        if problems > 0 {
            return LineText(problems == 1 ? tr("⚠ Lu, \(read), 1 défaut ci-dessous.") : tr("⚠ Lu, \(read), \(problems) défauts ci-dessous."), .warning)
        }
        return LineText(tr("✓ Lu, \(read)."), sections == 3 ? .good : .neutral)
    }

    /// `[Home]`.
    public static func home(_ profile: SiteProfile) -> LineText {
        guard let home = profile.home else {
            return LineText(tr("— Maison : absente. La maison n'est jamais reconnue : le trafic vers elle passe toujours par le hub."))
        }
        guard profile.hub != nil else {
            return LineText(tr("⚠ Maison : \(home.subnet), mais sans [Hub] elle n'est pas reconnue (rien ne dit quels préfixes garder vers le hub)."), .warning)
        }
        let text = home.route.map {
            tr("✓ Maison : \(home.subnet), prouvée par le certificat « \(home.brokerName) » sur \(home.broker.text), couverture \($0).")
        } ?? tr("✓ Maison : \(home.subnet), prouvée par le certificat « \(home.brokerName) » sur \(home.broker.text).")
        return LineText(text, .good)
    }

    /// `[Hub]`.
    public static func hub(_ profile: SiteProfile) -> LineText {
        guard let hub = profile.hub else {
            return LineText(tr("— Hub : absent. Ni maison reconnue, ni mode Voyage, ni débit par le tunnel."))
        }
        var parts = [tr("réseau \(hub.network)")]
        var missing: [String] = []
        if hub.dns.isEmpty { missing.append(tr("sans DNS, pas de mode Voyage")) } else { parts.append(tr("DNS \(hub.dns.joined(separator: ", "))")) }
        if let exit = hub.homeExitAddress {
            parts.append(hub.homeExitDNS.isEmpty ? tr("sortie Maison \(exit)")
                : tr("sortie Maison \(exit), DNS \(hub.homeExitDNS.joined(separator: ", "))"))
        }
        if let speedtest = hub.speedtest {
            parts.append(tr("débit \(speedtest.text)") + (hub.speedtestCeilingMbps.map { tr(" (plafond \($0) Mbit/s)") } ?? ""))
        } else {
            missing.append(tr("sans serveur de débit, pas de débit par le tunnel"))
        }
        let present = parts.joined(separator: " · ")
        if missing.isEmpty { return LineText(tr("✓ Hub : \(present)."), .good) }
        return LineText(tr("⚠ Hub : \(present) ; \(missing.joined(separator: " ; "))."), .warning)
    }

    /// `[Probes]`.
    public static func probes(_ profile: SiteProfile) -> LineText {
        guard let probes = profile.probes else {
            return LineText(tr("— Sondes : absentes. Le canal des sondes reste fermé ; le verdict de panne s'en passe."))
        }
        return LineText(tr("✓ Sondes : \(probes.broker.text), identité « \(probes.identity) », sujets « \(probes.topics)/… »."), .good)
    }
}
