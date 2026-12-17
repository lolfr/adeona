// SPDX-License-Identifier: AGPL-3.0-or-later
// Adeona — ce que la bascule a besoin de savoir d'une configuration wg-quick.

import Foundation

/// Endpoint UDP du hub (hôte littéral ou nom, port).
public struct Endpoint: Sendable, Hashable, CustomStringConvertible {
    public var host: String
    public var port: UInt16

    public init(host: String, port: UInt16) {
        self.host = host
        self.port = port
    }

    /// `host:port` ou `[ipv6]:port`, comme le champ `Endpoint` de wg-quick.
    public init?(parsing text: String) {
        let value = text.trimmingCharacters(in: .whitespaces)
        if value.hasPrefix("[") {
            guard let close = value.firstIndex(of: "]") else { return nil }
            let host = String(value[value.index(after: value.startIndex)..<close])
            let rest = value[value.index(after: close)...]
            guard rest.hasPrefix(":"), let port = UInt16(rest.dropFirst()), !host.isEmpty else { return nil }
            self.init(host: host, port: port)
        } else {
            guard let colon = value.lastIndex(of: ":") else { return nil }
            let host = String(value[..<colon])
            // Une IPv6 sans crochets est ambiguë : wg-quick la refuse, nous aussi.
            guard !host.isEmpty, !host.contains(":"), let port = UInt16(value[value.index(after: colon)...]) else { return nil }
            self.init(host: host, port: port)
        }
    }

    public var description: String { host.contains(":") ? "[\(host)]:\(port)" : "\(host):\(port)" }
}

/// Endpoint du pair et adresse tunnel du hub, lus dans une configuration wg-quick à un seul pair.
public struct WgQuickFacts: Sendable, Equatable {
    public var endpoint: Endpoint
    /// Première adresse d'`AllowedIPs`, sans le préfixe : l'adresse du hub dans le tunnel (§13.3 : AllowedIPs = le VPS).
    public var tunnelHost: String

    public init(endpoint: Endpoint, tunnelHost: String) {
        self.endpoint = endpoint
        self.tunnelHost = tunnelHost
    }

    public init?(config: String) {
        var endpoint: Endpoint?
        var tunnelHost: String?
        for raw in config.split(whereSeparator: \.isNewline) {
            let line = raw.split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? ""
            guard let eq = line.firstIndex(of: "=") else { continue }
            let key = line[..<eq].trimmingCharacters(in: .whitespaces).lowercased()
            let value = line[line.index(after: eq)...].trimmingCharacters(in: .whitespaces)
            switch key {
            case "endpoint" where endpoint == nil:
                endpoint = Endpoint(parsing: value)
            case "allowedips" where tunnelHost == nil:
                let first = value.split(separator: ",").first.map { $0.trimmingCharacters(in: .whitespaces) } ?? ""
                let host = first.split(separator: "/").first.map(String.init) ?? ""
                if !host.isEmpty { tunnelHost = host }
            default:
                continue
            }
        }
        guard let endpoint, let tunnelHost else { return nil }
        self.init(endpoint: endpoint, tunnelHost: tunnelHost)
    }
}
