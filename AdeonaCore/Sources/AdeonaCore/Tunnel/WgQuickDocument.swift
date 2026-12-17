// SPDX-License-Identifier: AGPL-3.0-or-later
// Adeona — configuration wg-quick éditable SANS PERTE (consigne d'interface du 30/11, §6.4).
// Le formulaire des réglages et l'éditeur de texte écrivent la même configuration. Pour que l'un ne
// détruise pas le travail de l'autre, chaque ligne est gardée telle quelle (commentaires, clés
// inconnues, espacement) : seule une ligne dont la valeur change est réécrite.

import CryptoKit
import Foundation

public struct WgQuickDocument: Sendable, Equatable {
    enum Line: Sendable, Equatable {
        /// `[Interface]`, `[Peer]`…
        case section(name: String, raw: String)
        /// `Clé = valeur  # commentaire` ; `comment` garde l'espace et le dièse.
        case entry(key: String, value: String, comment: String, raw: String)
        /// Ligne vide, commentaire, ou ligne non reconnue.
        case other(String)
    }

    private(set) var lines: [Line]

    public init(text: String) {
        lines = text.components(separatedBy: "\n").map(Self.parse)
    }

    /// Le texte, identique octet pour octet à l'original tant que rien n'a été modifié.
    public var text: String {
        lines.map { line -> String in
            switch line {
            case .section(_, let raw), .entry(_, _, _, let raw), .other(let raw): return raw
            }
        }.joined(separator: "\n")
    }

    static func parse(_ raw: String) -> Line {
        let trimmed = raw.trimmingCharacters(in: .whitespaces)
        if trimmed.hasPrefix("["), let close = trimmed.firstIndex(of: "]") {
            return .section(name: String(trimmed[trimmed.index(after: trimmed.startIndex)..<close]), raw: raw)
        }
        guard !trimmed.hasPrefix("#"), let equals = raw.firstIndex(of: "=") else { return .other(raw) }
        let key = raw[..<equals].trimmingCharacters(in: .whitespaces)
        guard !key.isEmpty else { return .other(raw) }
        let rest = raw[raw.index(after: equals)...]
        // Un dièse ouvre un commentaire : aucune valeur wg-quick n'en contient (clés base64, adresses).
        if let hash = rest.firstIndex(of: "#") {
            let value = rest[..<hash]
            let padding = value.reversed().prefix(while: { $0 == " " || $0 == "\t" }).count
            let commentStart = rest.index(hash, offsetBy: -padding)
            return .entry(key: key, value: value.trimmingCharacters(in: .whitespaces), comment: String(rest[commentStart...]), raw: raw)
        }
        return .entry(key: key, value: rest.trimmingCharacters(in: .whitespaces), comment: "", raw: raw)
    }

    /// Lignes de la `occurrence`-ième section de ce nom (0 = la première) : indices dans `lines`,
    /// en-tête compris. `nil` si elle n'existe pas.
    private func range(of section: String, occurrence: Int = 0) -> Range<Int>? {
        var seen = -1
        var start: Int?
        for (index, line) in lines.enumerated() {
            guard case .section(let name, _) = line else { continue }
            if let start { return start..<index }
            if name.caseInsensitiveCompare(section) == .orderedSame {
                seen += 1
                if seen == occurrence { start = index }
            }
        }
        return start.map { $0..<lines.count }
    }

    /// Valeur d'une clé (insensible à la casse) dans la première section de ce nom.
    public func value(_ key: String, in section: String) -> String? {
        guard let range = range(of: section) else { return nil }
        for line in lines[range] {
            if case .entry(let found, let value, _, _) = line, found.caseInsensitiveCompare(key) == .orderedSame { return value }
        }
        return nil
    }

    /// Écrit une clé dans la première section de ce nom. Valeur vide ou `nil` : la ligne est retirée.
    /// Une clé absente est ajoutée à la fin des entrées de la section ; une section absente est créée.
    public mutating func set(_ key: String, _ value: String?, in section: String) {
        let value = value?.trimmingCharacters(in: .whitespaces) ?? ""
        if range(of: section) == nil {
            guard !value.isEmpty else { return }
            if case .other(let last)? = lines.last, last.isEmpty { lines.removeLast() }
            if !lines.isEmpty { lines.append(.other("")) }
            lines.append(.section(name: section, raw: "[\(section)]"))
        }
        guard let range = range(of: section) else { return }
        var lastEntry = range.lowerBound
        for index in range {
            guard case .entry(let found, _, let comment, _) = lines[index] else { continue }
            lastEntry = index
            guard found.caseInsensitiveCompare(key) == .orderedSame else { continue }
            if value.isEmpty {
                lines.remove(at: index)
            } else {
                lines[index] = .entry(key: found, value: value, comment: comment, raw: "\(found) = \(value)\(comment)")
            }
            return
        }
        guard !value.isEmpty else { return }
        lines.insert(.entry(key: key, value: value, comment: "", raw: "\(key) = \(value)"), at: lastEntry + 1)
    }
}

// MARK: - Préfixes

/// Préfixe IPv4 ou IPv6 d'`AllowedIPs`, pour le classer (hub ou split) et le valider.
public struct IPPrefix: Sendable, Equatable {
    public var address: String
    public var length: Int
    public var isIPv6: Bool

    /// `192.168.0.10/32`, `192.168.0.10` (→ /32), `fd00::1/64`. `nil` si illisible.
    public init?(_ text: String) {
        let parts = text.trimmingCharacters(in: .whitespaces).split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 1 || parts.count == 2, !parts[0].isEmpty else { return nil }
        let address = String(parts[0])
        var v4 = in_addr(), v6 = in6_addr()
        if inet_pton(AF_INET, address, &v4) == 1 {
            isIPv6 = false
        } else if inet_pton(AF_INET6, address, &v6) == 1 {
            isIPv6 = true
        } else {
            return nil
        }
        let max = isIPv6 ? 128 : 32
        if parts.count == 2 {
            guard let length = Int(parts[1]), (0...max).contains(length) else { return nil }
            self.length = length
        } else {
            length = max
        }
        self.address = address
    }

    public var text: String { "\(address)/\(length)" }

    /// Entièrement contenu dans `outer` (même famille). IPv4 seulement : le réseau du hub est en IPv4.
    public func isInside(_ outer: IPPrefix) -> Bool {
        guard !isIPv6, !outer.isIPv6, length >= outer.length, let mine = Self.ipv4(address), let theirs = Self.ipv4(outer.address) else { return false }
        let mask: UInt32 = outer.length == 0 ? 0 : ~UInt32(0) << (32 - UInt32(outer.length))
        return mine & mask == theirs & mask
    }

    private static func ipv4(_ dotted: String) -> UInt32? {
        var addr = in_addr()
        guard inet_pton(AF_INET, dotted, &addr) == 1 else { return nil }
        return UInt32(bigEndian: addr.s_addr)
    }
}

// MARK: - Formulaire

/// Les champs du formulaire « Tunnel WireGuard », lus dans un document et réécrits dedans.
public struct TunnelForm: Sendable, Equatable {
    public var privateKey: String
    public var address: String
    public var mtu: String
    public var hubPublicKey: String
    public var endpoint: String
    public var keepalive: String
    /// Préfixes d'`AllowedIPs` dans le réseau du hub : gardés tels quels, et écrits EN PREMIER
    /// (la bascule gardée lit l'adresse du hub dans le premier préfixe).
    public var hubPrefixes: [String]
    /// Tout préfixe hors du réseau du hub : ce que le §7.4 peut retirer à chaud.
    public var splitPrefixes: [String]

    public static var fullTunnelRefusal: String { tr("Un préfixe en /0 est refusé : le tunnel n'est pas une sortie Internet.") }

    /// `hubNetwork` : `[Hub] Network` du profil de site ; `nil` = inconnu, tout préfixe est du split.
    public init(document: WgQuickDocument, hubNetwork: String?) {
        privateKey = document.value("PrivateKey", in: "Interface") ?? ""
        address = document.value("Address", in: "Interface") ?? ""
        mtu = document.value("MTU", in: "Interface") ?? ""
        hubPublicKey = document.value("PublicKey", in: "Peer") ?? ""
        endpoint = document.value("Endpoint", in: "Peer") ?? ""
        keepalive = document.value("PersistentKeepalive", in: "Peer") ?? ""
        let hub = hubNetwork.flatMap(IPPrefix.init)
        let all = Self.list(document.value("AllowedIPs", in: "Peer"))
        hubPrefixes = all.filter { Self.isHub($0, hub) }
        splitPrefixes = all.filter { !Self.isHub($0, hub) }
    }

    static func list(_ value: String?) -> [String] {
        (value ?? "").split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    }

    private static func isHub(_ text: String, _ hub: IPPrefix?) -> Bool {
        guard let hub, let prefix = IPPrefix(text) else { return false }
        return prefix.isInside(hub)
    }

    /// Réécrit dans le document les SEULS champs dont la valeur a changé : tout le reste (commentaires,
    /// clés inconnues, autres pairs) reste intact.
    public func apply(to document: inout WgQuickDocument) {
        func write(_ key: String, _ value: String, in section: String) {
            let wanted = value.trimmingCharacters(in: .whitespaces)
            if (document.value(key, in: section) ?? "") != wanted { document.set(key, wanted, in: section) }
        }
        write("PrivateKey", privateKey, in: "Interface")
        write("Address", address, in: "Interface")
        write("MTU", mtu, in: "Interface")
        write("PublicKey", hubPublicKey, in: "Peer")
        write("Endpoint", endpoint, in: "Peer")
        write("PersistentKeepalive", keepalive, in: "Peer")
        let wanted = hubPrefixes + splitPrefixes
        if Self.list(document.value("AllowedIPs", in: "Peer")) != wanted {
            document.set("AllowedIPs", wanted.joined(separator: ", "), in: "Peer")
        }
    }

    /// Erreur d'un préfixe du split saisi, ou `nil` s'il est acceptable.
    public static func splitPrefixProblem(_ text: String, hubNetwork: String?, existing: [String] = []) -> String? {
        guard let prefix = IPPrefix(text) else {
            return tr("Préfixe illisible : une adresse et un masque, par exemple 192.0.2.10/32.")
        }
        if prefix.length == 0 { return fullTunnelRefusal }
        if let hubNetwork, let hub = IPPrefix(hubNetwork), prefix.isInside(hub) {
            return tr("Ce préfixe est dans le réseau du hub (\(hubNetwork)) : ce n'est pas un préfixe du split.")
        }
        if existing.compactMap(IPPrefix.init).contains(prefix) { return tr("Ce préfixe est déjà dans la liste.") }
        return nil
    }

    /// Ce qui empêche d'enregistrer, en clair. Vide = le formulaire est enregistrable.
    public func problems(hubNetwork: String?) -> [String] {
        var found: [String] = []
        if WgKeys.publicKey(fromPrivate: privateKey) == nil { found.append(tr("Clé privée du Mac absente ou invalide.")) }
        if !WgKeys.isKey(hubPublicKey) { found.append(tr("Clé publique du hub absente ou invalide (44 caractères base64).")) }
        if Endpoint(parsing: endpoint) == nil { found.append(tr("Endpoint illisible : hôte:port, ou [IPv6]:port.")) }
        if Self.list(address).isEmpty || Self.list(address).contains(where: { IPPrefix($0) == nil }) {
            found.append(tr("Adresse du tunnel illisible, par exemple 10.0.0.2/32."))
        }
        // Sans réseau du hub dans le profil, rien ne permet de dire lequel est celui du hub.
        if let hubNetwork, hubPrefixes.isEmpty {
            found.append(tr("Aucun préfixe du hub (\(hubNetwork)) : le tunnel ne joindrait pas le hub."))
        }
        if !mtu.isEmpty, !(Int(mtu).map { (576...9000).contains($0) } ?? false) { found.append(tr("MTU hors bornes (576 à 9000).")) }
        if !keepalive.isEmpty, !(Int(keepalive).map { (0...65535).contains($0) } ?? false) { found.append(tr("Keepalive illisible (secondes).")) }
        for prefix in hubPrefixes + splitPrefixes where IPPrefix(prefix)?.length == 0 { found.append(Self.fullTunnelRefusal); break }
        return found
    }
}

// MARK: - Clés

/// Clés WireGuard (Curve25519, base64), sans jamais les journaliser.
public enum WgKeys {
    /// 32 octets en base64 ?
    public static func isKey(_ base64: String) -> Bool {
        Data(base64Encoded: base64.trimmingCharacters(in: .whitespaces))?.count == 32
    }

    /// Clé publique dérivée d'une clé privée ; `nil` si la clé privée est invalide.
    public static func publicKey(fromPrivate base64: String) -> String? {
        guard let raw = Data(base64Encoded: base64.trimmingCharacters(in: .whitespaces)), raw.count == 32,
              let key = try? Curve25519.KeyAgreement.PrivateKey(rawRepresentation: raw) else { return nil }
        return key.publicKey.rawRepresentation.base64EncodedString()
    }

    public static func generatePrivateKey() -> String {
        Curve25519.KeyAgreement.PrivateKey().rawRepresentation.base64EncodedString()
    }
}
