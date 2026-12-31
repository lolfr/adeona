// SPDX-License-Identifier: AGPL-3.0-or-later
// Adeona — ordre de repli des interfaces (consigne d'interface du 30/11, §3 et §6.4).
// Le même ordre sert au repli de la surveillance (mode Suivi), au menu et à l'icône : il est
// décrit ici une seule fois, en valeur pure, et se règle dans les préférences.

import Foundation

/// Réseaux déclarés « mobiles » : une interface filaire qui y a une adresse est un routeur 4G/5G
/// branché en Ethernet, donc un forfait (cadrage du 06/12 sur les liens mobiles).
/// macOS ne signale pas ce lien comme coûteux ; on le reconnaît au sous-réseau, pas à la prise :
/// le même dock branché sur un Ethernet ordinaire reste « Ethernet ».
public struct MobileSubnets: Sendable, Equatable {
    public var prefixes: [IPPrefix]

    /// Le seul routeur connu au 06/12.
    public static let standardText = "192.168.10.0/24"
    public static let standard = MobileSubnets(text: standardText)
    public static let none = MobileSubnets(prefixes: [])

    public init(prefixes: [IPPrefix]) {
        self.prefixes = prefixes
    }

    /// Depuis le réglage : sous-réseaux IPv4 séparés par des virgules, des espaces ou des retours
    /// à la ligne. Une valeur illisible, IPv6 ou sans masque utile (`/0`) est ignorée.
    public init(text: String) {
        let separators = CharacterSet(charactersIn: ",;").union(.whitespacesAndNewlines)
        prefixes = text.components(separatedBy: separators)
            .filter { !$0.isEmpty }
            .compactMap { IPPrefix($0) }
            .filter { !$0.isIPv6 && $0.length > 0 }
    }

    /// Texte normalisé, pour l'affichage.
    public var text: String { prefixes.map { "\($0.address)/\($0.length)" }.joined(separator: ", ") }

    public func contains(_ ipv4: String) -> Bool {
        guard let address = IPPrefix(ipv4), !address.isIPv6 else { return false }
        return prefixes.contains { address.isInside($0) }
    }
}

/// Famille d'une interface, pour l'ordre de repli. En attendant le score de F1, c'est le seul
/// critère : Ethernet, Wi-Fi, iPhone, routeur mobile (cadrages du 30/11, T3, et du 06/12).
public enum InterfaceKind: String, Sendable, CaseIterable, Codable {
    case ethernet, wifi, iphone, mobileRouter, other

    /// Classe une interface d'après son nom affiché par macOS et son nom BSD.
    /// `other` : ce qui n'est pas un lien d'accès (Bluetooth PAN, pont Thunderbolt…) — toujours
    /// en dernier, alors que l'ancien classement par nom le plaçait avec l'Ethernet.
    /// Une interface qui serait « Ethernet » devient « routeur mobile » si l'une de ses adresses
    /// IPv4 est dans un réseau déclaré mobile.
    /// `wifiIsExpensive` : macOS marque le réseau Wi-Fi courant comme « coûteux ». C'est le partage
    /// de connexion d'un iPhone rejoint en Wi-Fi, donc un forfait : classé « iPhone » (défaut D3 du
    /// 08/12 — en route, macOS l'avait rejoint seul et l'app le tenait pour un Wi-Fi ordinaire,
    /// premier de l'ordre de repli. Mesuré le 08/12 sur ce partage : coûteux = vrai).
    public static func classify(displayName: String, bsdName: String, ipv4: [String] = [],
                                mobile: MobileSubnets = .none, wifiIsExpensive: Bool = false) -> InterfaceKind {
        let name = displayName.lowercased()
        if name.contains("iphone") || name.contains("ipad") { return .iphone }
        if isWifi(displayName: displayName) { return wifiIsExpensive ? .iphone : .wifi }
        if name.contains("bluetooth") || name.contains("bridge") || name.contains("pont") { return .other }
        guard bsdName.hasPrefix("en") else { return .other }
        return ipv4.contains(where: { mobile.contains($0) }) ? .mobileRouter : .ethernet
    }

    /// Le nom affiché par macOS est-il celui du Wi-Fi ?
    public static func isWifi(displayName: String) -> Bool {
        let name = displayName.lowercased()
        return name.contains("wi-fi") || name.contains("wifi") || name.contains("airport")
    }

    /// Lien dont le trafic compte sur un forfait.
    public var isMetered: Bool { self == .iphone || self == .mobileRouter }

    public var label: String {
        switch self {
        case .ethernet: return tr("Ethernet")
        case .wifi: return tr("Wi-Fi")
        case .iphone: return tr("iPhone")
        case .mobileRouter: return tr("Routeur mobile")
        case .other: return tr("Autres")
        }
    }
}

/// Quelles interfaces du système sont des CANDIDATES à montrer, et lesquelles sont du bruit.
public enum InterfaceVisibility {
    /// Interfaces internes de macOS : boucle locale, tunnels, liens Apple (AWDL, low-latency WLAN,
    /// NAN — Wi-Fi Aware —, `anpi`, `anri`, point d'accès), ponts, capture.
    public static let internalPrefixes = ["lo", "utun", "awdl", "llw", "nan", "anpi", "anri", "ap", "gif", "stf", "bridge", "ipsec", "pktap"]

    /// Faut-il masquer cette interface ?
    /// - préfixe interne suivi de chiffres (`nan0`, `anri0`, `utun8`) : toujours ;
    /// - interface INUTILISABLE que macOS ne connaît pas comme service réseau (`hasServiceName`
    ///   faux : SystemConfiguration ne lui donne pas de nom) : c'est un reliquat, comme l'`en7`
    ///   inactive vue en tête de liste le 30/11. Une interface sans nom mais utilisable reste
    ///   visible : mieux vaut un nom brut qu'un lien qui marche et qu'on ne voit pas.
    public static func isHidden(bsdName: String, hasServiceName: Bool, isUsable: Bool) -> Bool {
        let isInternal = internalPrefixes.contains { prefix in
            bsdName.hasPrefix(prefix) && !bsdName.dropFirst(prefix.count).isEmpty
                && bsdName.dropFirst(prefix.count).allSatisfy(\.isNumber)
        }
        if isInternal { return true }
        return !hasServiceName && !isUsable
    }
}

/// Ce que l'interface et la surveillance ont besoin de savoir d'une interface réseau.
public struct InterfaceInfo: Sendable, Equatable, Identifiable {
    public var name: String          // en0
    public var index: UInt32
    public var displayName: String   // Wi-Fi
    public var isUp: Bool
    public var hasIPv4: Bool
    public var kind: InterfaceKind

    public var id: UInt32 { index }
    /// Le Wi-Fi, classé « iPhone » parce qu'il est sur le partage de connexion d'un iPhone.
    public var isSharedWifi: Bool { kind == .iphone && InterfaceKind.isWifi(displayName: displayName) }
    /// Le même lien, nommé pour ce qu'il est (demande du 14/12) : « Wi-Fi iPhone » quand le Wi-Fi est
    /// le partage de connexion d'un iPhone. Reste reconnu comme Wi-Fi (`isWifi`).
    public var namedForWhatItIs: InterfaceInfo {
        guard isSharedWifi, !displayName.localizedCaseInsensitiveContains("iphone") else { return self }
        var named = self
        named.displayName = "\(displayName) iPhone"
        return named
    }

    /// Peut porter le tunnel : active, avec une adresse IPv4.
    public var isUsable: Bool { isUp && hasIPv4 }

    public init(name: String, index: UInt32, displayName: String, isUp: Bool, hasIPv4: Bool, kind: InterfaceKind? = nil) {
        self.name = name
        self.index = index
        self.displayName = displayName
        self.isUp = isUp
        self.hasIPv4 = hasIPv4
        self.kind = kind ?? InterfaceKind.classify(displayName: displayName, bsdName: name)
    }
}

public struct FallbackOrder: Sendable, Equatable {
    /// Familles dans l'ordre de préférence. Une famille absente de la liste passe après toutes.
    public var kinds: [InterfaceKind]

    /// Les liens au forfait en dernier ; l'iPhone avant le routeur mobile (cadrage du 06/12, T4).
    public static let standard = FallbackOrder(kinds: [.ethernet, .wifi, .iphone, .mobileRouter])

    public init(kinds: [InterfaceKind]) {
        self.kinds = kinds
    }

    /// Depuis les préférences (`["ethernet", "wifi", "iphone"]`) ; une valeur inconnue est ignorée,
    /// une liste vide ou absente rend l'ordre standard.
    public init(rawValues: [String]?) {
        let parsed = (rawValues ?? []).compactMap(InterfaceKind.init(rawValue:)).filter { $0 != .other }
        var seen = Set<InterfaceKind>()
        let unique = parsed.filter { seen.insert($0).inserted }
        self.kinds = unique.isEmpty ? Self.standard.kinds : unique
    }

    public var rawValues: [String] { kinds.map(\.rawValue) }

    /// Le même ordre, complété en fin de liste par les familles de l'ordre standard qui y manquent.
    /// Sert à faire entrer une famille nouvelle (routeur mobile, 06/12) dans un ordre déjà
    /// enregistré, sans toucher à ce que l'utilisateur a choisi.
    public var completed: FallbackOrder {
        FallbackOrder(kinds: kinds + Self.standard.kinds.filter { !kinds.contains($0) })
    }

    public func rank(_ kind: InterfaceKind) -> Int {
        kinds.firstIndex(of: kind) ?? (kind == .other ? kinds.count + 1 : kinds.count)
    }

    /// Toutes les interfaces, dans l'ordre de repli (à famille égale, par index). Entre le câble
    /// et le Wi-Fi partagé du même iPhone, le câble d'abord : plus stable, et il recharge (D3).
    public func sorted(_ interfaces: [InterfaceInfo]) -> [InterfaceInfo] {
        interfaces.sorted {
            (rank($0.kind), $0.isSharedWifi ? 1 : 0, $0.index) < (rank($1.kind), $1.isSharedWifi ? 1 : 0, $1.index)
        }
    }

    /// La mieux classée des interfaces utilisables qui passent avant la porteuse, si elle attend
    /// son portail captif : le menu dit quoi faire. `nil` sinon.
    public func waitingForPortal(_ interfaces: [InterfaceInfo], carrier: UInt32, blocked: [UInt32]) -> InterfaceInfo? {
        guard let current = interfaces.first(where: { $0.index == carrier }) else { return nil }
        let best = sorted(interfaces).first { $0.isUsable && rank($0.kind) < rank(current.kind) }
        return best.flatMap { blocked.contains($0.index) ? $0 : nil }
    }

    /// Interfaces de repli pour la surveillance : utilisables, sans `current`, dans l'ordre.
    public func candidates(_ interfaces: [InterfaceInfo], excluding current: UInt32) -> [UInt32] {
        sorted(interfaces).filter { $0.isUsable && $0.index != current }.map(\.index)
    }
}
