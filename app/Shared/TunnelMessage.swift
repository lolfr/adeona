// SPDX-License-Identifier: AGPL-3.0-or-later
// Adeona — spike zéro (§13). Messages app ↔ extension (§6.3), JSON versionné.

import Foundation
import AdeonaCore

/// Bundle identifiers shared by the app and the extension (CDC §6.1). Nothing is written here: each
/// process reads its own bundle (`ADEONA_BUNDLE_ID`, Config/Developer.xcconfig), the extension
/// being `<app>.tunnel`.
enum AdeonaIDs {
    static let app: String = {
        let mine = Bundle.main.bundleIdentifier ?? "org.example.adeona"
        return mine.hasSuffix(tunnelSuffix) ? String(mine.dropLast(tunnelSuffix.count)) : mine
    }()
    static let tunnel = app + tunnelSuffix
    private static let tunnelSuffix = ".tunnel"
    /// Key of the wg-quick configuration inside `NETunnelProviderProtocol.providerConfiguration`.
    static let wgQuickConfigKey = "WgQuickConfig"
    /// Key of the optional initial interface index in `startVPNTunnel(options:)`.
    static let initialInterfaceIndexOption = "ifIndex"
    /// os_log subsystem of the extension; used by `scripts/measure.sh` to capture its timeline.
    static let tunnelLogSubsystem = tunnel
    /// Key of the site profile (`SiteProfile.encoded`) inside `providerConfiguration`. The
    /// sandboxed extension cannot read `profile.conf`: the app hands it over, here at start and with
    /// the `profile` command while running. Absent = empty profile.
    static let siteProfileKey = "SiteProfile"
}

enum TunnelCommandKind: String, Codable {
    /// Pin the tunnel's UDP sockets to `ifIndex`.
    case pin
    /// Remove the pin (sockets follow the default route again).
    case unpin
    /// Report the runtime state.
    case status
    /// Recreate the UDP sockets on a new local port, keeping the pin (continuous monitor, CDC §7.2).
    case rebind
    /// Announce (`enabled: true`) or withdraw (`false`) the split prefixes in the tunnel's network
    /// settings, at runtime, without touching wireguard-go (CDC §7.4, spike « route à chaud »).
    /// Bench command: it also switches the mode to `alwaysHub` / `neverHub`, so that the automatic
    /// detection does not undo it.
    case splitRoutes
    /// Set the routing mode (`mode`), CDC §7.4 three-state switch.
    case routeMode
    /// Banc, essai de faisabilité de la surveillance app fermée (cadrage du 06/12, X1) : ce que
    /// l'extension sait faire DE L'INTÉRIEUR — lister les interfaces et leur nom, envoyer un écho
    /// par le tunnel, un écho lié à chaque interface. Ne change rien à l'état du tunnel.
    case probe
    /// Battement de l'app, toutes les 10 s (relais app fermée, cadrage du 06/12) : « je surveille ».
    /// Porte les réglages dont l'extension aura besoin si l'app se tait (`relay`) ; la réponse rend
    /// ce que l'extension a fait pendant le dernier silence (`relayEvents`).
    case heartbeat
    /// Mode Voyage (`enabled`) : tout le trafic par le hub, à la main (cadrage du 10/12). L'app ne
    /// l'envoie qu'après le test du portail ; l'extension ignore une demande déjà satisfaite (changer
    /// les AllowedIPs fait passer le tunnel par « reconnexion », qui renvoie la demande).
    case voyage
    /// Le profil de site a changé (`profile`, `SiteProfile.encoded`) : l'extension le prend à chaud —
    /// reconnaissance de la maison, route de couverture, réseau et résolveur du hub.
    case profile
}

/// CDC §7.4 : « Automatique » (maison reconnue → split retiré), « Toujours par le hub », « Jamais par le hub ».
enum RouteMode: String, Codable, CaseIterable {
    case automatic
    case alwaysHub
    case neverHub
}

/// Command sent with `NETunnelProviderSession.sendProviderMessage`.
struct TunnelCommand: Codable {
    var v: Int = 1
    var cmd: TunnelCommandKind
    var ifIndex: UInt32?
    /// `splitRoutes` et `voyage`.
    var enabled: Bool?
    /// `routeMode` only.
    var mode: RouteMode?
    /// `probe` only : adresse du hub DANS le tunnel, et hôte public du hub.
    var tunnelHost: String?
    var publicHost: String?
    /// `heartbeat` only.
    var relay: RelaySettings?
    /// `profile` only : `SiteProfile.encoded`.
    var profile: String?
    /// `voyage` : la sortie voulue. Absente : le relais.
    var exit: VoyageExit?

    static func pin(_ ifIndex: UInt32) -> TunnelCommand { TunnelCommand(cmd: .pin, ifIndex: ifIndex) }
    static let unpin = TunnelCommand(cmd: .unpin)
    static let status = TunnelCommand(cmd: .status)
    static let rebind = TunnelCommand(cmd: .rebind)
    static func splitRoutes(_ enabled: Bool) -> TunnelCommand { TunnelCommand(cmd: .splitRoutes, enabled: enabled) }
    static func routeMode(_ mode: RouteMode) -> TunnelCommand { TunnelCommand(cmd: .routeMode, mode: mode) }
    static func probe(tunnelHost: String, publicHost: String) -> TunnelCommand {
        TunnelCommand(cmd: .probe, tunnelHost: tunnelHost, publicHost: publicHost)
    }
    static func heartbeat(_ settings: RelaySettings) -> TunnelCommand { TunnelCommand(cmd: .heartbeat, relay: settings) }
    static func voyage(_ enabled: Bool, exit: VoyageExit = .relay) -> TunnelCommand {
        TunnelCommand(cmd: .voyage, enabled: enabled, exit: enabled ? exit : nil)
    }
    static func profile(_ profile: SiteProfile) -> TunnelCommand { TunnelCommand(cmd: .profile, profile: profile.encoded) }
}

/// Résultat de la commande `probe` : ce que l'extension voit et peut sonder depuis son bac à sable.
struct ExtensionProbeReport: Codable, Equatable {
    struct Interface: Codable, Equatable {
        var name: String
        var index: UInt32
        /// Nom lisible donné par SystemConfiguration ; absent si l'extension ne l'obtient pas.
        var displayName: String?
        var ipv4: [String]
        var isUp: Bool
        /// Écho lié à cette interface vers l'hôte public du hub ; absent si elle n'a pas d'IPv4.
        var echoMs: Double?
        var echoFailure: String?
    }
    var interfaces: [Interface]
    /// Nombre de noms rendus par SCNetworkInterfaceCopyAll (0 = refusé ou vide).
    var namedBySystemConfiguration: Int
    /// Interface principale du système (magasin dynamique), si lisible.
    var primaryInterface: String?
    /// Écho NON lié vers l'adresse du hub dans le tunnel.
    var tunnelEchoMs: Double?
    var tunnelEchoFailure: String?
    /// Le même écho, lié à l'interface utun du tunnel.
    var utunEchoMs: Double?
    var utunEchoFailure: String?
}

/// Snapshot of the running tunnel, built from the WireGuard UAPI runtime configuration.
struct TunnelStatus: Codable, Equatable {
    var utunName: String?
    var boundIfIndex: UInt32
    var backendVersion: String
    var peerPublicKey: String?
    var endpoint: String?
    var lastHandshakeEpoch: TimeInterval?
    var rxBytes: UInt64
    var txBytes: UInt64
    /// Numéro de version (`CFBundleVersion`) de l'extension qui répond. Absent d'une extension
    /// antérieure à la version 10 : c'est déjà un écart (D4 du 08/12).
    var extensionBuild: String?
    /// Version courte (`CFBundleShortVersionString`) de l'extension qui répond. Depuis la version 27,
    /// pour la ligne de version de l'onglet Général.
    var extensionVersion: String?

    var lastHandshakeAge: TimeInterval? {
        guard let lastHandshakeEpoch, lastHandshakeEpoch > 0 else { return nil }
        return Date().timeIntervalSince1970 - lastHandshakeEpoch
    }
}

/// Reply to a `TunnelCommand`.
struct TunnelReply: Codable {
    var v: Int = 1
    var ok: Bool
    var cmd: TunnelCommandKind
    var error: String?
    var ifIndex: UInt32?
    /// Time spent inside the extension between receiving the command and the backend's answer.
    var providerElapsedMs: Double?
    var status: TunnelStatus?
    /// Whether the split prefixes are currently announced (`splitRoutes` and `status` replies).
    var splitRoutes: Bool?
    /// IPv4/IPv6 routes announced after a `splitRoutes` command, for the journal.
    var routes: [String]?
    /// Routing mode and the reason of the current split state (`status`, `routeMode`, `splitRoutes`).
    var mode: RouteMode?
    var reason: String?
    /// `status` : temps écoulé depuis le dernier changement des routes du tunnel (retrait ou annonce
    /// du split), absent s'il n'y en a pas eu. La surveillance s'en sert pour ne pas compter un écho
    /// perdu juste après (CDC §7.4, §7.5).
    var routeChangeAgeMs: Double?
    /// `probe` only.
    var probe: ExtensionProbeReport?
    /// `heartbeat` : l'extension avait la main quand ce battement est arrivé.
    var relayInCharge: Bool?
    /// `heartbeat` : ce que l'extension a fait depuis le battement précédent, à l'heure réelle.
    var relayEvents: [AppEvent]?
    /// `heartbeat` : événements perdus (mémoire de l'extension pleine).
    var relayDropped: Int?
    /// `status` et `voyage` : le mode Voyage est appliqué (tout par le hub).
    var voyage: Bool?
    /// `status` et `voyage` : le réseau de la maison est prouvé (le mode Voyage y est suspendu, T2).
    var homeRecognized: Bool?
    /// `status` et `voyage` : la sortie en service quand le mode est appliqué (absente d'une
    /// extension antérieure à la version 26 : le relais).
    var voyageExit: VoyageExit?
    /// `status` et `voyage` : allumage demandé, retenu jusqu'à la première décision « maison ou
    /// pas » du montage (depuis la version 30).
    var voyagePending: Bool?
    /// Durée de cette attente, une fois finie ; `voyageWaitTimedOut` : finie par le délai maximum.
    var voyageWaitMs: Double?
    var voyageWaitTimedOut: Bool?
}

extension JSONEncoder {
    static let tunnel: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return encoder
    }()
}

extension JSONDecoder {
    static let tunnel = JSONDecoder()
}
