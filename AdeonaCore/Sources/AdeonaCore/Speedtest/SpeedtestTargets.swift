// SPDX-License-Identifier: AGPL-3.0-or-later
// Adeona — test de débit (F6), lots 1b et 2 (cadrage du 12/12,
// §7 et lot 2). Les serveurs vers lesquels on mesure, et la découverte de ceux de Netflix.
//
// - Cloudflare (Internet public, lot 1) : `speed.cloudflare.com`, descente et montée.
// - Hub (chemin tunnel, lot 2) : le serveur du hub (`[Hub] Speedtest` du profil de site), même forme
//   que Cloudflare, en HTTP simple (le tunnel chiffre déjà). Joint PAR LE TUNNEL : la connexion n'est
//   pas liée à une interface. Plafond éventuel : `[Hub] SpeedtestCeiling`.
// - Netflix (lot 1b) : les caches Open Connect que fast.com propose au client. Pas d'API
//   documentée : la page porte un script, le script porte un jeton, le jeton ouvre l'API qui rend
//   les serveurs (vérifié le 12/12). Rien n'est écrit en dur hors l'adresse de la page : le jeton
//   est relu à chaque test, et si Netflix change sa page, le test le dit sans rien casser d'autre.
//   Descente seule : fast.com ne sert pas à mesurer la montée.

import Foundation

/// Un serveur de mesure : où se connecter et quelles requêtes faire.
public struct SpeedtestTarget: Sendable, Equatable {
    public enum Style: Sendable, Equatable {
        /// `GET /__down?bytes=N`, `POST /__up` (Cloudflare et le hub).
        case cloudflareLike
        /// `GET <chemin>/range/0-(N-1)?<requête>` (caches Netflix).
        case netflixRange(path: String, query: String)
    }

    public var host: String
    public var port: UInt16
    public var tls: Bool
    public var style: Style
    /// Ville du serveur, quand la découverte la donne (Netflix).
    public var location: String?

    public init(host: String, port: UInt16, tls: Bool, style: Style, location: String? = nil) {
        self.host = host
        self.port = port
        self.tls = tls
        self.style = style
        self.location = location
    }

    public static let cloudflare = SpeedtestTarget(host: CloudflareSpeed.host, port: CloudflareSpeed.port, tls: true, style: .cloudflareLike)
    /// Le serveur du hub, par le tunnel (lot 2) : `[Hub] Speedtest` du profil de site.
    public static func hub(_ endpoint: SiteProfile.Endpoint) -> SpeedtestTarget {
        SpeedtestTarget(host: endpoint.host, port: endpoint.port, tls: false, style: .cloudflareLike)
    }

    public var supportsUpload: Bool {
        if case .cloudflareLike = style { return true }
        return false
    }

    public func downPath(bytes: Int) -> String {
        switch style {
        case .cloudflareLike: return "/__down?bytes=\(bytes)"
        case let .netflixRange(path, query): return "\(path)/range/0-\(max(0, bytes - 1))" + (query.isEmpty ? "" : "?" + query)
        }
    }

    public var upPath: String? { supportsUpload ? "/__up" : nil }
}

/// Découverte des caches Netflix, à la manière de fast.com. Chaque étape est une fonction pure : le
/// transport (lié à l'interface mesurée, pour que Netflix choisisse les caches de CE réseau) est
/// dans l'app.
public enum FastDiscovery {
    public static let pageHost = "fast.com"
    public static let apiHost = "api.fast.com"
    /// Nombre de serveurs demandés (fast.com en demande 5).
    public static let urlCount = 5

    /// Le chemin du script de la page (`/app-xxxx.js`).
    public static func scriptPath(inPage html: String) -> String? {
        firstMatch(#"<script src="(/app-[A-Za-z0-9]+\.js)""#, in: html)
    }

    /// Le jeton de l'API, dans le script.
    public static func token(inScript js: String) -> String? {
        firstMatch(#"token:"([A-Za-z0-9]+)""#, in: js)
    }

    public static func apiPath(token: String) -> String {
        "/netflix/speedtest/v2?https=true&token=\(token)&urlCount=\(urlCount)"
    }

    /// Les serveurs rendus par l'API, dans son ordre (le plus proche d'abord).
    public static func targets(inResponse data: Data) -> [SpeedtestTarget] {
        struct Response: Decodable {
            struct Target: Decodable {
                struct Location: Decodable { var city: String? }
                var url: String
                var location: Location?
            }
            var targets: [Target]
        }
        guard let response = try? JSONDecoder().decode(Response.self, from: data) else { return [] }
        return response.targets.compactMap { target in
            guard let url = URLComponents(string: target.url), url.scheme == "https", let host = url.host, !host.isEmpty else { return nil }
            let city = target.location?.city.map { $0.capitalized }
            return SpeedtestTarget(host: host, port: UInt16(url.port ?? 443), tls: true,
                                   style: .netflixRange(path: url.percentEncodedPath, query: url.percentEncodedQuery ?? ""),
                                   location: city)
        }
    }

    private static func firstMatch(_ pattern: String, in text: String) -> String? {
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              let range = Range(match.range(at: 1), in: text) else { return nil }
        return String(text[range])
    }
}
