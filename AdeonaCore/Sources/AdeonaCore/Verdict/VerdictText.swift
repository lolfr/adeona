// SPDX-License-Identifier: AGPL-3.0-or-later
// Adeona — localisation de panne (F8), lot 4 : ce qui s'affiche. Cadrage
// du 08/12, V7 : une ligne dans l'Aperçu et le
// menu, visible seulement quand quelque chose ne va pas ; « rien » ne s'affiche pas.
// Le glyphe d'abord (✕ ◎ ◉), la couleur en second (consigne du 30/11, §7).

import Foundation

public enum VerdictText {
    /// La ligne du verdict, ou `nil` quand tout répond. « Indéterminé » est une réaction (◎), pas
    /// un échec localisé (✕).
    public static func line(_ verdict: Verdict) -> LineText? {
        guard verdict.isTrouble else { return nil }
        if verdict.place == .undetermined {
            return LineText(tr("◎ Panne non localisée · \(verdict.sentence)"), .warning)
        }
        return LineText(tr("✕ Panne · \(verdict.place.label.uppercased()) · \(verdict.sentence)"), .bad)
    }

    /// Un retour automatique vers une interface mieux classée vient d'être refusé (défaut D7 du
    /// 08/12 : derrière le portail du Starbucks, le Wi-Fi était boudé sans que l'écran dise pourquoi).
    public static func refusedReturn(targetName: String, carrierName: String?) -> LineText {
        LineText(tr("◎ \(targetName) ne sort pas encore · le tunnel reste sur \(carrierName ?? tr("le lien actuel"))"), .warning)
    }

    /// L'interface mieux classée attend son portail captif, le tunnel tient ailleurs :
    /// dire ce qu'il y a à faire.
    public static func portalReturn(targetName: String, carrierName: String?) -> LineText {
        LineText(tr("◎ \(targetName) : valide l'accès sur la page du portail · le tunnel reste sur \(carrierName ?? tr("le lien actuel"))"), .warning)
    }

    /// Une mesure de la matrice des sites.
    public static func reach(_ reach: Reach) -> String {
        switch reach {
        case .ok: return tr("◉ répond")
        case .ko: return tr("✕ ne répond pas")
        case .unknown: return tr("— non mesuré")
        }
    }

    /// « il y a 12 s », « il y a 4 min ».
    public static func age(_ seconds: TimeInterval) -> String {
        tr("il y a \(Verdict.duration(max(0, seconds)))")
    }
}

/// Une ligne de la matrice des sites : la dernière mesure d'une cible par une sonde.
public struct ProbeRow: Sendable, Equatable, Identifiable {
    public var site: String
    public var target: String
    /// `unknown` quand la mesure est trop vieille : une sonde muette ne dit plus rien.
    public var reach: Reach
    public var rttMs: Double?
    public var age: TimeInterval
    public var isFresh: Bool

    public var id: String { site + "/" + target }
}

extension ProbeTargets {
    /// Ce que dit une cible, en clair (table du cadrage §2). `nil` : cible inconnue de l'app,
    /// montrée sous son nom brut.
    /// `homeSite` : le site de la maison (`[Probes] HomeSite`), dont dérivent les cibles qui la visent.
    public static func meaning(site: String, target: String, homeSite: String = defaultHomeSite) -> String? {
        if target == "public-dns" || target == "public-https" { return tr("Internet, vu de ce site") }
        if site == "vps" {
            switch target {
            case homeSite + "-tunnel": return tr("le tunnel de la maison vers le hub")
            case homeSite + "-broker-tunnel": return tr("un service de la maison, vu du hub")
            case homeSite + "-tailscale": return tr("la maison par un autre chemin")
            case "mac": return tr("ce Mac, vu du hub")
            default: return nil
            }
        }
        guard site == homeSite else { return nil }
        switch target {
        case "vps-tunnel": return tr("le hub, par le tunnel")
        case "vps-tailscale": return tr("le hub, par le tailnet")
        case "vps-internet": return tr("le hub, par Internet")
        default: return nil
        }
    }

    /// `homeName` : le nom affiché de la maison (réglage) ; `homeSite` : son identifiant dans les
    /// sujets des sondes (`[Probes] HomeSite`), une donnée et non un texte affiché.
    public static func siteLabel(_ site: String, homeName: String = PlainText.defaultHomeName, homeSite: String = defaultHomeSite) -> String {
        if site == "vps" { return tr("Hub (VPS)") }
        return site == homeSite ? homeName : site
    }
}

extension ProbeBoard {
    /// La matrice des sites : dernières valeurs, par site puis par cible.
    public func rows(now: Date) -> [ProbeRow] {
        measures.values.map { measure in
            let age = now.timeIntervalSince(measure.date)
            let fresh = age <= VerdictThresholds.probeFreshness
            return ProbeRow(site: measure.site, target: measure.target, reach: fresh ? measure.reach : .unknown,
                            rttMs: fresh ? measure.rttMs : nil, age: age, isFresh: fresh)
        }
        .sorted { ($0.site, $0.target) < ($1.site, $1.target) }
    }
}
