// SPDX-License-Identifier: AGPL-3.0-or-later
// Adeona — relais de la surveillance quand l'app se tait (cadrage du 06/12, X2 à X5).
//
// L'app surveille le tunnel tant qu'elle vit, et le dit à l'extension par un battement toutes les
// 10 s. Sans battement depuis 30 s (X3), l'extension surveille à sa place : relance sur place,
// puis repli seulement si le dernier mode connu est Suivi (X4) ; jamais de retour automatique,
// qui a besoin du score de l'app. Au premier battement, elle rend la main.
//
// Ici la règle seule, en valeur pure : qui a la main, avec quels réglages. La boucle vit dans
// l'extension (`app/Tunnel/RelayWatcher.swift`).

import Foundation

/// Ce que l'extension doit savoir pour agir comme l'app le ferait : porté par chaque battement,
/// parce que l'extension, dans son bac à sable, ne lit pas les préférences de l'app.
public struct RelaySettings: Sendable, Equatable, Codable {
    /// Valeur brute d'un `MonitorMode`.
    public var mode: String
    /// Valeurs brutes de l'ordre de repli (`FallbackOrder.rawValues`).
    public var order: [String]
    /// Réseaux déclarés mobiles, tels qu'écrits dans le réglage.
    public var mobileSubnets: String

    public init(mode: MonitorMode, order: FallbackOrder, mobile: MobileSubnets) {
        self.mode = mode.rawValue
        self.order = order.rawValues
        self.mobileSubnets = mobile.text
    }

    /// Un mode illisible (version plus récente de l'app) vaut Manuel : relance sur place seulement.
    public var monitorMode: MonitorMode { MonitorMode(rawValue: mode) ?? .manual }
    public var fallbackOrder: FallbackOrder { FallbackOrder(rawValues: order) }
    public var mobile: MobileSubnets { MobileSubnets(text: mobileSubnets) }
}

public struct RelayPolicy: Sendable, Equatable {
    /// Silence de l'app au bout duquel l'extension prend la main (X3). Long devant les 6 s de
    /// détection de l'app : une app figée un instant ne doit pas déclencher le relais.
    public static let silence: TimeInterval = 30
    /// Cadence du battement de l'app.
    public static let heartbeatEvery: Duration = .seconds(10)

    /// Derniers réglages reçus ; `nil` tant que l'app n'a jamais battu depuis la montée du tunnel.
    public private(set) var settings: RelaySettings?
    private var lastSign: TimeInterval

    /// `uptime` : une horloge qui NE COMPTE PAS la veille du Mac (`ProcessInfo.systemUptime`).
    /// Au réveil, l'extension peut tourner avant l'app : avec une horloge murale elle verrait des
    /// heures de silence et prendrait la main sur un réseau pas encore revenu.
    public init(startedAt uptime: TimeInterval) {
        lastSign = uptime
    }

    public mutating func heartbeat(_ settings: RelaySettings?, at uptime: TimeInterval) {
        lastSign = uptime
        if let settings { self.settings = settings }
    }

    public func extensionInCharge(at uptime: TimeInterval) -> Bool {
        uptime - lastSign >= Self.silence
    }

    /// Sans réglage connu, le plus prudent : Manuel (aucun repli), ordre et réseaux mobiles standard.
    public var mode: MonitorMode { settings?.monitorMode ?? .manual }
    public var order: FallbackOrder { settings?.fallbackOrder ?? .standard }
    public var mobile: MobileSubnets { settings?.mobile ?? .standard }
}

/// Ce que l'extension a fait en l'absence de l'app, gardé en mémoire jusqu'au prochain battement
/// (l'extension n'écrit pas dans le dossier de l'utilisateur). Borné : au-delà, les plus anciens
/// sont perdus, et le compte de ces pertes est rendu avec le relevé.
public struct RelayLog: Sendable, Equatable {
    public static let limit = 200
    public private(set) var events: [AppEvent] = []
    public private(set) var dropped = 0

    public init() {}

    public mutating func append(_ event: AppEvent) {
        events.append(event)
        if events.count > Self.limit {
            dropped += events.count - Self.limit
            events.removeFirst(events.count - Self.limit)
        }
    }

    /// Rend tout et repart de zéro.
    public mutating func drain() -> (events: [AppEvent], dropped: Int) {
        defer { events = []; dropped = 0 }
        return (events, dropped)
    }
}
