// SPDX-License-Identifier: AGPL-3.0-or-later
// Adeona — localisation de panne (F8, CDC §9). Cadrage
// du 08/12, V1 à V7.
//
// Le verdict est une FONCTION PURE des dernières mesures : où est la panne, en un mot et une
// phrase. Il informe ; il ne déclenche aucune bascule (§9.2). Deux étages :
//   1. les mesures du Mac seul, toujours disponibles ;
//   2. les mesures des sondes (hub, maison), quand elles sont lisibles et fraîches — elles arrivent
//      par le tunnel, donc manquent précisément quand le hub ou le tunnel tombe.
// Deux sites (la station de backup est hors du jeu, D6 suspendue) : la table du cadrage §4
// remplace celle du CDC §9.1.

import Foundation

/// Une cible, vue d'un point de mesure.
public enum Reach: String, Sendable, Equatable {
    case ok, ko
    /// Pas mesurée (tunnel arrêté, sonde muette, mesure pas encore faite). Jamais comptée « ko ».
    case unknown

    /// Seuil du cadrage V4 : « ko » au-delà de 50 % de perte. La règle du RTT (5 × la médiane sur
    /// 30 jours, CDC §9.1) attend que l'historique existe.
    public static func from(sent: Int, received: Int) -> Reach {
        guard sent > 0 else { return .unknown }
        let loss = 1 - Double(received) / Double(sent)
        return loss > VerdictThresholds.lossKo ? .ko : .ok
    }
}

/// Seuils nommés (CDC §9.1 : « des constantes nommées, pas des valeurs dispersées »).
public enum VerdictThresholds {
    /// Part de perte au-delà de laquelle une cible est « ko ».
    public static let lossKo = 0.5
    /// Âge au-delà duquel la dernière publication d'une sonde n'est plus une mesure (CDC §9 : la
    /// matrice des 2 dernières minutes). Un message retenu plus vieux = sonde muette.
    public static let probeFreshness: TimeInterval = 120
}

/// Étage 1 : ce que le Mac mesure lui-même.
public struct MacSight: Sendable, Equatable {
    /// P — une cible publique, par l'interface qui porte le tunnel.
    public var publicTarget: Reach
    /// H — le hub, par cette même interface (hors tunnel).
    public var hubDirect: Reach
    /// T — le hub, par le tunnel.
    public var hubTunnel: Reach
    /// M — un service de la maison, par le tunnel.
    public var home: Reach

    public init(publicTarget: Reach, hubDirect: Reach, hubTunnel: Reach, home: Reach) {
        self.publicTarget = publicTarget
        self.hubDirect = hubDirect
        self.hubTunnel = hubTunnel
        self.home = home
    }
}

/// Étage 2 : ce que la sonde du VPS voit de la maison.
public struct ProbeSight: Sendable, Equatable {
    /// Âge de la dernière publication de la sonde du VPS ; `nil` = jamais lue (pas de canal).
    public var vpsAge: TimeInterval?
    /// V→N — le hub vers la maison, par le tunnel de la maison.
    public var vpsToHomeTunnel: Reach
    /// V→N' — le hub vers la maison, par un autre chemin (tailnet).
    public var vpsToHomeOther: Reach

    public init(vpsAge: TimeInterval?, vpsToHomeTunnel: Reach, vpsToHomeOther: Reach) {
        self.vpsAge = vpsAge
        self.vpsToHomeTunnel = vpsToHomeTunnel
        self.vpsToHomeOther = vpsToHomeOther
    }

    /// Aucune sonde lue : l'app n'a pas (encore) de canal vers le broker.
    public static let unread = ProbeSight(vpsAge: nil, vpsToHomeTunnel: .unknown, vpsToHomeOther: .unknown)

    var isFresh: Bool { vpsAge.map { $0 <= VerdictThresholds.probeFreshness } ?? false }
}

public struct Verdict: Sendable, Equatable {
    public enum Place: String, Sendable, Codable, CaseIterable {
        /// Tout ce qui est mesuré répond. Ne s'affiche pas (cadrage V7).
        case none
        case mac, hub, tunnel, homeTunnel, home, target, undetermined

        /// Le mot.
        public var label: String {
            switch self {
            case .none: return tr("rien")
            case .mac: return tr("Mac")
            case .hub: return tr("hub")
            case .tunnel: return tr("tunnel")
            case .homeTunnel: return tr("tunnel de la maison")
            case .home: return tr("maison")
            case .target: return tr("cible")
            case .undetermined: return tr("indéterminé")
            }
        }
    }

    public var place: Place
    /// La phrase.
    public var sentence: String

    public init(_ place: Place, _ sentence: String) {
        self.place = place
        self.sentence = sentence
    }

    public var isTrouble: Bool { place != .none }

    /// Les règles, dans l'ordre du chemin : le réseau du Mac, le hub, le tunnel, la maison.
    /// Une mesure `unknown` ne prouve rien : elle n'accuse personne.
    public static func locate(mac: MacSight, probes: ProbeSight = .unread) -> Verdict {
        // Le hub répond par le tunnel : il est joignable, même si l'écho direct est filtré.
        let hubReachable = mac.hubDirect == .ok || mac.hubTunnel == .ok

        // 1. Rien ne sort par cette interface.
        if mac.publicTarget == .ko, mac.hubDirect == .ko, mac.hubTunnel != .ok {
            return Verdict(.mac, tr("Ce réseau ne sort pas (lien, portail d'accès)."))
        }
        // 2. Le hub ne répond ni en direct ni par le tunnel.
        if mac.hubDirect == .ko, mac.hubTunnel != .ok {
            if mac.publicTarget == .ok {
                return Verdict(.hub, tr("Le VPS ne répond pas ; Internet marche."))
            }
            return Verdict(.undetermined, tr("Le hub ne répond pas ; Internet n'est pas mesuré : le Mac ou le hub."))
        }
        // 3. Le hub répond, pas par le tunnel.
        if hubReachable, mac.hubTunnel == .ko {
            return Verdict(.tunnel, tr("Le hub répond mais pas par le tunnel (UDP filtré, clé, extension)."))
        }
        // 4. Le tunnel marche, la maison ne répond pas : aux sondes de dire où.
        if mac.hubTunnel == .ok, mac.home == .ko {
            return locateHome(probes)
        }
        // 5. Tout le chemin de la maison répond, pas Internet.
        if mac.publicTarget == .ko, hubReachable {
            return Verdict(.mac, tr("Le hub répond mais pas Internet (DNS, route directe)."))
        }
        return Verdict(.none, tr("Tout répond."))
    }

    private static func locateHome(_ probes: ProbeSight) -> Verdict {
        guard let age = probes.vpsAge else {
            return Verdict(.undetermined, tr("La maison ne répond pas : elle, ou son tunnel vers le hub. Sondes non lues."))
        }
        guard probes.isFresh else {
            return Verdict(.undetermined, tr("La maison ne répond pas ; la sonde du VPS est muette depuis \(duration(age))."))
        }
        switch (probes.vpsToHomeTunnel, probes.vpsToHomeOther) {
        case (.ok, _):
            return Verdict(.target, tr("La maison répond ; ce service-là, non."))
        case (.ko, .ok):
            return Verdict(.homeTunnel, tr("La maison est vivante ; son tunnel vers le hub est tombé."))
        case (.ko, .ko):
            return Verdict(.home, tr("La maison est injoignable de partout (connexion Internet, box ou serveur)."))
        case (.ko, .unknown):
            return Verdict(.undetermined, tr("La maison ne répond pas par son tunnel ; l'autre chemin n'est pas mesuré : elle, ou son tunnel."))
        case (.unknown, _):
            return Verdict(.undetermined, tr("La maison ne répond pas ; la sonde du VPS ne la mesure pas."))
        }
    }

    /// « 45 s », « 4 min », « 3 h ».
    static func duration(_ seconds: TimeInterval) -> String {
        let value = Int(seconds.rounded())
        if value < 120 { return tr("\(value) s") }
        if value < 7200 { return tr("\(value / 60) min") }
        return tr("\(value / 3600) h")
    }
}
