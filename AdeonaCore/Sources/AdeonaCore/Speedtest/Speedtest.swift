// SPDX-License-Identifier: AGPL-3.0-or-later
// Adeona — test de débit (F6), lot 1 : Internet public par Cloudflare (cadrage
// du 12/12, recommandations D-T1 à D-T7).
//
// Ce fichier porte ce qui se teste sans réseau : le plan d'un test (durée, flux, plafond), le
// calcul du débit à partir des octets comptés, le résultat et son texte. L'exécution (connexions
// liées à une interface) vit dans l'app, `SpeedtestRunner`.
//
// Honnêteté (§10.1) : un débit n'existe que mesuré. Un sens qui n'a pas pu être mesuré reste
// `nil`, jamais zéro ; une interface sans test n'a pas de ligne.

import Foundation

/// Nature du test : vers Internet public (Cloudflare), vers les caches de Netflix (lot 1b), ou par le
/// chemin du tunnel jusqu'au hub (lot 2).
public enum SpeedtestNature: String, Sendable, Codable, CaseIterable {
    case publicInternet = "public"
    case netflix = "netflix"
    case tunnelPath = "tunnel"

    public var label: String {
        switch self {
        case .publicInternet: return "Cloudflare"
        case .netflix: return "Netflix"
        case .tunnelPath: return tr("Tunnel")
        }
    }

    /// Ce que la nature mesure, pour la page. `hubCeilingMbps` : `[Hub] SpeedtestCeiling` du profil.
    public func meaning(hubCeilingMbps: Int? = nil) -> String {
        switch self {
        case .publicInternet: return tr("Internet public, en direct par l'interface")
        case .netflix: return tr("caches de Netflix, en direct par l'interface (descente seule)")
        case .tunnelPath:
            return hubCeilingMbps.map { tr("jusqu'au hub par le tunnel (plafond du hub : \($0) Mbit/s)") } ?? tr("jusqu'au hub par le tunnel")
        }
    }
}

/// Le serveur de référence « Internet public » : sans compte, descente et montée par HTTPS.
public enum CloudflareSpeed {
    public static let host = "speed.cloudflare.com"
    public static let port: UInt16 = 443
    public static func downPath(bytes: Int) -> String { "/__down?bytes=\(bytes)" }
    public static let upPath = "/__up"
}

/// Ce qu'un test a le droit de consommer.
public struct SpeedtestPlan: Sendable, Equatable {
    /// Durée de chaque sens.
    public var duration: TimeInterval
    /// Début de chaque sens ignoré dans le calcul : la montée en charge de TCP.
    public var warmup: TimeInterval
    /// Connexions en parallèle, pour remplir le lien.
    public var flows: Int
    /// Plafond d'octets par sens : le test s'arrête dès qu'il est atteint.
    public var capBytes: Int
    /// Taille d'une requête ; une connexion finie est relancée tant qu'il reste du temps et du plafond.
    public var requestBytes: Int

    public init(duration: TimeInterval, warmup: TimeInterval, flows: Int, capBytes: Int, requestBytes: Int) {
        self.duration = duration
        self.warmup = warmup
        self.flows = flows
        self.capBytes = capBytes
        self.requestBytes = requestBytes
    }

    /// Lien ordinaire : 8 s par sens, 4 flux, 400 Mo au plus par sens (≈ 400 Mbit/s soutenus).
    public static let standard = SpeedtestPlan(duration: 8, warmup: 1, flows: 4, capBytes: 400_000_000, requestBytes: 50_000_000)
    /// Lien au forfait (iPhone, routeur mobile) : confirmation demandée, 200 Mo au plus par sens.
    /// D'abord 25 Mo (12/12) : en 5G à 89 Mbit/s, le plafond tombait en 2 s et la descente ne se
    /// mesurait que sur une seconde. Relevé le jour même (forfait de 250 Go par mois, test manuel) :
    /// 400 Mo au plus par test, soit 0,16 % du forfait, et 8 s pleines jusqu'à ~200 Mbit/s.
    public static let metered = SpeedtestPlan(duration: 8, warmup: 1, flows: 4, capBytes: 200_000_000, requestBytes: 25_000_000)

    /// Un lien au forfait pour l'app : l'iPhone (USB ou son Wi-Fi) et le routeur mobile.
    public static func isMetered(_ kind: InterfaceKind) -> Bool { kind == .iphone || kind == .mobileRouter }

    public static func `for`(_ kind: InterfaceKind) -> SpeedtestPlan { isMetered(kind) ? .metered : .standard }
}

/// Octets comptés au fil d'un sens, et le débit qu'on en tire.
public struct SpeedtestMeter: Sendable, Equatable {
    /// (secondes depuis le début du sens, octets cumulés), dans l'ordre.
    public private(set) var points: [(TimeInterval, Int)] = []

    public init() {}

    public mutating func note(at elapsed: TimeInterval, total: Int) {
        if let last = points.last, elapsed < last.0 || total < last.1 { return }
        points.append((elapsed, total))
    }

    public var total: Int { points.last?.1 ?? 0 }

    /// Débit en Mbit/s, la montée en charge (`warmup`) écartée. `nil` si la mesure est trop courte
    /// pour dire quelque chose : moins d'une demi-seconde après la montée, ou aucun octet.
    public func mbps(warmup: TimeInterval) -> Double? {
        guard let end = points.last, end.1 > 0 else { return nil }
        // Octets au moment où la montée se termine : le dernier point avant, ou zéro.
        let start = points.last(where: { $0.0 <= warmup }) ?? (0, 0)
        // Un sens fini avant la fin de la montée (plafond vite atteint) : on garde tout le sens.
        let from = end.0 - start.0 >= 0.5 ? start : (0, 0)
        let seconds = end.0 - from.0
        let bytes = end.1 - from.1
        guard seconds >= 0.5, bytes > 0 else { return nil }
        return Double(bytes) * 8 / seconds / 1_000_000
    }

    public static func == (a: SpeedtestMeter, b: SpeedtestMeter) -> Bool {
        a.points.map(\.0) == b.points.map(\.0) && a.points.map(\.1) == b.points.map(\.1)
    }
}

/// Un test fini, tel qu'il est gardé dans le dépôt.
public struct SpeedtestResult: Sendable, Equatable, Identifiable {
    public var at: Date
    /// Nom affiché du service réseau, comme pour les échantillons des statistiques.
    public var service: String
    public var kind: InterfaceKind
    public var nature: SpeedtestNature
    public var downMbps: Double?
    public var upMbps: Double?
    public var downBytes: Int
    public var upBytes: Int
    /// RTT de connexion TCP vers le serveur, à vide puis pendant la descente.
    public var idleRttMs: Double?
    public var loadedRttMs: Double?
    /// Raison d'un sens non mesuré, pour le journal et la ligne du test.
    public var failure: String?

    public var id: String { "\(Int(at.timeIntervalSince1970))-\(service)-\(nature.rawValue)" }

    public init(at: Date, service: String, kind: InterfaceKind, nature: SpeedtestNature, downMbps: Double?, upMbps: Double?,
                downBytes: Int, upBytes: Int, idleRttMs: Double?, loadedRttMs: Double?, failure: String?) {
        self.at = at
        self.service = service
        self.kind = kind
        self.nature = nature
        self.downMbps = downMbps
        self.upMbps = upMbps
        self.downBytes = downBytes
        self.upBytes = upBytes
        self.idleRttMs = idleRttMs
        self.loadedRttMs = loadedRttMs
        self.failure = failure
    }
}

/// Les mots du test, sur la page et dans le journal. Les flèches disent le sens, pas la couleur.
public enum SpeedtestText {
    public static func rate(_ mbps: Double?) -> String {
        guard let mbps else { return "—" }
        if mbps >= 100 { return "\(Int(mbps.rounded())) Mbit/s" }
        if mbps >= 10 { return "\(Int(mbps.rounded())) Mbit/s" }
        return PlainText.decimal(mbps, digits: 1) + " Mbit/s"
    }

    public static func megabytes(_ bytes: Int) -> String {
        let mb = Double(bytes) / 1_000_000
        return mb >= 10 ? tr("\(Int(mb.rounded())) Mo") : tr("\(PlainText.decimal(mb, digits: 1)) Mo")
    }

    /// « ↓ 312 Mbit/s · ↑ 41 Mbit/s · RTT 12 → 85 ms en charge ». Netflix ne mesure que la descente :
    /// pas de « ↑ — » qui laisserait croire à un échec.
    public static func summary(_ r: SpeedtestResult, hubCeilingMbps: Int? = nil) -> String {
        var parts = ["↓ " + rate(r.downMbps)]
        if r.nature != .netflix || r.upMbps != nil { parts.append("↑ " + rate(r.upMbps)) }
        if r.nature == .tunnelPath, let down = r.downMbps, let ceiling = hubCeilingMbps, down >= Double(ceiling) * 0.9 {
            parts[0] += tr(" (plafond du hub)")
        }
        switch (r.idleRttMs, r.loadedRttMs) {
        case let (idle?, loaded?): parts.append(tr("RTT \(Int(idle.rounded())) → \(Int(loaded.rounded())) ms en charge"))
        case let (idle?, nil): parts.append(tr("RTT \(Int(idle.rounded())) ms"))
        default: break
        }
        return parts.joined(separator: " · ")
    }

    /// « 37 Mo consommés » : ce que le test a pris sur le lien.
    public static func consumed(_ r: SpeedtestResult) -> String {
        tr("\(megabytes(r.downBytes + r.upBytes)) consommés")
    }

    /// Phrase de la confirmation avant un test sur un lien au forfait.
    public static func meteredWarning(service: String, plan: SpeedtestPlan) -> String {
        tr("\(service) est un lien au forfait. Le test consommera jusqu'à \(megabytes(plan.capBytes * 2)) (\(megabytes(plan.capBytes)) par sens).")
    }
}
