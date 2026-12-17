// SPDX-License-Identifier: AGPL-3.0-or-later
// Adeona — mode Voyage, volet T : « tout par le tunnel », allumé à la main.
// Cadrage du 10/12 (T1 à T8, essai E1).
//
// Exception assumée à D3 (CDC §3, §12.3) : le Mac sort sur Internet par le hub, seulement quand
// l'utilisateur l'allume. Ce fichier ne contient que des décisions pures : les routes à annoncer, le test
// du portail, et les textes. L'extension applique, l'app décide quand.

import Foundation

public enum Voyage {
    /// Ajoutés aux AllowedIPs du pair du hub pendant le mode (routage cryptographique de
    /// wireguard-go). L'IPv6 part au hub, qui ne la relaie pas (IPv4 seule en forward) : rien ne
    /// sort, mesuré en E1.
    public static let allowedIPs = ["0.0.0.0/0", "::/0"]

    /// Ce qui reste HORS du tunnel (T8) : réseau local et tailnet, plus les plages qui n'ont rien à
    /// faire sur Internet. Les routes annoncées sont le COMPLÉMENT de cette liste : on n'utilise pas
    /// les « routes exclues » de macOS, dont la priorité face à une route incluse plus précise (le
    /// hub `10.8.0.1/32` dans `10.0.0.0/8`) n'est pas garantie.
    public static let localIPv4 = [
        "0.0.0.0/8", "10.0.0.0/8", "100.64.0.0/10", "127.0.0.0/8", "169.254.0.0/16",
        "172.16.0.0/12", "192.168.0.0/16", "224.0.0.0/4", "240.0.0.0/4",
    ]
    /// `fc00::/7` couvre les adresses locales, dont celles du tailnet (`fd7a:115c:a1e0::/48`).
    public static let localIPv6 = ["fc00::/7", "fe80::/10", "ff00::/8"]

    /// L'Internet IPv6 (adresses globales). Les routes IPv6 du mode s'y limitent : le 11/12, avec le
    /// complément de `localIPv6`, le préfixe NAT64 `64:ff9b::/96` partait aussi dans le tunnel. Sur
    /// un iPhone sur un réseau mobile IPv6 seul, macOS traduit l'IPv4 vers ce préfixe (CLAT) : les paquets du
    /// tunnel lui-même vers le hub y repassaient, boucle, plus rien ne passait.
    /// `[À VÉRIFIER]` Un opérateur dont le préfixe NAT64 est DANS `2000::/3` ferait la même boucle.
    public static let internetIPv6 = "2000::/3"

    // Résolveur du mode, joint PAR LE TUNNEL (T4) : `[Hub] DNS` du profil de site, une adresse du
    // hub dans le tunnel (toujours annoncée, donc joignable même hors mode Voyage). Sans lui, le
    // mode ne s'allume pas : il n'y aurait pas de résolveur.

    /// Adresse IPv6 posée sur le tunnel pendant le mode, quand la configuration n'en a pas. Sans
    /// adresse IPv6, macOS ignore les routes IPv6 du tunnel et l'IPv6 sort EN DIRECT (essai du 11/12,
    /// iPhone sur réseau mobile : Cloudflare voyait l'adresse IPv6 de l'iPhone). Adresse locale (ULA) qui ne
    /// mène nulle part : l'IPv6 entre dans le tunnel, et le hub, qui ne la relaie pas, la jette.
    public static let ipv6Placeholder = "fd4e:4856:6f79:6167::a"

    /// Routes IPv4 annoncées par le tunnel pendant le mode.
    public static var routesIPv4: [String] { complement(of: localIPv4, bits: 32) }
    /// Routes IPv6 annoncées par le tunnel pendant le mode : l'Internet IPv6 seul (`internetIPv6`).
    public static var routesIPv6: [String] { [internetIPv6] }

    // MARK: - Portail (T5)

    /// Page de test d'Apple, en HTTPS : derrière un portail, la poignée TLS échoue ou la page change.
    public static let portalURL = URL(string: "https://captive.apple.com/hotspot-detect.html")!

    /// Le portail est passé : la page d'Apple est arrivée telle quelle.
    public static func portalOpen(status: Int, body: String) -> Bool {
        status == 200 && body.range(of: "<BODY>Success</BODY>", options: .caseInsensitive) != nil
    }

    // MARK: - Complément de préfixes

    /// Tout l'espace d'adresses (`bits` = 32 ou 128) moins `excluded`, en préfixes les plus larges
    /// possibles. Préfixes illisibles ignorés.
    public static func complement(of excluded: [String], bits: Int) -> [String] {
        let parsed = excluded.compactMap { Prefix($0) }.filter { $0.bytes.count * 8 == bits }
        var result: [Prefix] = []
        func walk(_ prefix: Prefix) {
            if parsed.contains(where: { $0.contains(prefix) }) { return }
            if !parsed.contains(where: { $0.overlaps(prefix) }) {
                result.append(prefix)
                return
            }
            let (left, right) = prefix.children()
            walk(left)
            walk(right)
        }
        walk(Prefix(bytes: [UInt8](repeating: 0, count: bits / 8), length: 0))
        return result.map(\.description)
    }

    struct Prefix: CustomStringConvertible {
        var bytes: [UInt8]
        var length: Int

        init(bytes: [UInt8], length: Int) {
            self.bytes = bytes
            self.length = length
        }

        init?(_ text: String) {
            let parts = text.split(separator: "/")
            guard parts.count == 2, let length = Int(parts[1]) else { return nil }
            let host = String(parts[0])
            var raw: [UInt8]
            if host.contains(":") {
                var address = in6_addr()
                guard inet_pton(AF_INET6, host, &address) == 1 else { return nil }
                raw = withUnsafeBytes(of: &address) { Array($0) }
            } else {
                var address = in_addr()
                guard inet_pton(AF_INET, host, &address) == 1 else { return nil }
                raw = withUnsafeBytes(of: &address) { Array($0) }
            }
            guard length >= 0, length <= raw.count * 8 else { return nil }
            self.init(bytes: raw, length: length)
            self.bytes = masked(to: length)
        }

        func bit(_ index: Int) -> Bool { bytes[index / 8] & (0x80 >> UInt8(index % 8)) != 0 }

        func masked(to length: Int) -> [UInt8] {
            bytes.enumerated().map { index, byte in
                let kept = max(0, min(8, length - index * 8))
                return kept == 0 ? 0 : byte & UInt8(truncatingIfNeeded: 0xFF << (8 - kept))
            }
        }

        /// Les deux préfixes de rang plus fin.
        func children() -> (Prefix, Prefix) {
            var right = bytes
            right[length / 8] |= 0x80 >> UInt8(length % 8)
            return (Prefix(bytes: bytes, length: length + 1), Prefix(bytes: right, length: length + 1))
        }

        /// `other` est entièrement dans `self`.
        func contains(_ other: Prefix) -> Bool {
            other.length >= length && other.masked(to: length) == bytes
        }

        func overlaps(_ other: Prefix) -> Bool { contains(other) || other.contains(self) }

        var description: String {
            if bytes.count == 4 {
                return bytes.map(String.init).joined(separator: ".") + "/\(length)"
            }
            let groups = stride(from: 0, to: 16, by: 2).map { String(UInt16(bytes[$0]) << 8 | UInt16(bytes[$0 + 1]), radix: 16) }
            return groups.joined(separator: ":") + "/\(length)"
        }
    }
}

/// Où en est le mode, vu de l'app.
public enum VoyagePhase: Equatable, Sendable {
    case off
    /// Demandé, mais le tunnel est arrêté.
    case waitingTunnel
    case checkingPortal
    /// Demandé, refusé tant que le portail du réseau n'est pas passé (T5).
    case waitingPortal(String)
    case active
    /// Demandé, suspendu : le Mac est sur le réseau de la maison (T2).
    case suspendedAtHome
    case failed(String)
}

public enum VoyageText {
    public static let title = tr("Tout par le tunnel")

    public static func line(_ phase: VoyagePhase) -> LineText {
        switch phase {
        case .off:
            return LineText(tr("Éteint : seul le trafic vers la maison passe par le hub."))
        case .waitingTunnel:
            return LineText(tr("◎ Demandé : s'allumera quand le tunnel sera monté."), .warning)
        case .checkingPortal:
            return LineText(tr("◎ Vérification du portail de ce réseau…"), .warning)
        case .waitingPortal(let detail):
            return LineText(tr("◎ Passe d'abord le portail de ce réseau (\(detail)). Nouvel essai toutes les 15 s."), .warning)
        case .active:
            return LineText(tr("◉ Tout le trafic IPv4 sort par le hub, l'IPv6 est bloquée. Réseau local et tailnet restent en direct. Si le tunnel tombe, rien ne sort."), .good)
        case .suspendedAtHome:
            return LineText(tr("Suspendu : le Mac est sur le réseau de la maison. Il se rallumera ailleurs, après le portail."))
        case .failed(let detail):
            return LineText(tr("✕ Échec : \(detail)"), .bad)
        }
    }
}
