// SPDX-License-Identifier: AGPL-3.0-or-later
// Adeona — spike zéro. Énumération des interfaces candidates (préfigure F1, sans score).

import Foundation
import AdeonaCore
import SystemConfiguration

struct NetInterface: Identifiable, Hashable {
    var name: String          // en0, en5…
    var index: UInt32         // if_nametoindex
    var displayName: String   // « Wi-Fi », « iPhone USB », « Thunderbolt Ethernet »…
    var ipv4: [String]
    var ipv6: [String]        // sans les link-local
    var isUp: Bool
    /// macOS connaît cette interface comme un service réseau (SystemConfiguration lui donne un nom).
    var hasServiceName = true

    var id: UInt32 { index }

    var hasRoutableAddress: Bool { !ipv4.isEmpty || !ipv6.isEmpty }

    var summary: String {
        var parts: [String] = []
        if !ipv4.isEmpty { parts.append("v4 " + ipv4.joined(separator: ", ")) }
        if !ipv6.isEmpty { parts.append("v6 " + ipv6.joined(separator: ", ")) }
        if parts.isEmpty { parts.append(isUp ? "alimentée, sans adresse routable" : "inactive") }
        return parts.joined(separator: " · ")
    }
}

@Observable
@MainActor
final class InterfaceLister {
    private(set) var interfaces: [NetInterface] = []
    /// Nom BSD de l'interface principale du système (celle du trafic direct), si connue.
    private(set) var primaryInterfaceName: String?
    var showAll = false
    /// Réseaux déclarés mobiles (réglage) : une interface filaire qui y a une adresse est classée
    /// « routeur mobile » et non « Ethernet ». Tenu à jour par `AppModel` depuis les préférences.
    var mobileSubnets = MobileSubnets.standard
    /// macOS dit le Wi-Fi courant « coûteux » : c'est le partage d'un iPhone (D3 du 08/12). Relu à
    /// chaque rafraîchissement, et observé : l'icône et le menu suivent le changement.
    private(set) var wifiIsExpensive = false

    /// Les mêmes interfaces, vues par AdeonaCore (ordre de repli, état de l'interface).
    var infos: [InterfaceInfo] {
        interfaces.map {
            InterfaceInfo(name: $0.name, index: $0.index, displayName: $0.displayName, isUp: $0.isUp, hasIPv4: !$0.ipv4.isEmpty,
                          kind: InterfaceKind.classify(displayName: $0.displayName, bsdName: $0.name, ipv4: $0.ipv4,
                                                       mobile: mobileSubnets, wifiIsExpensive: wifiIsExpensive))
            .namedForWhatItIs
        }
    }

    // Interfaces masquées par défaut : règle dans AdeonaCore (`InterfaceVisibility`, testée) —
    // interfaces internes de macOS, et reliquats inutilisables sans service réseau.

    func refresh() {
        let found = Self.enumerate().filter { iface in
            showAll || !InterfaceVisibility.isHidden(bsdName: iface.name, hasServiceName: iface.hasServiceName,
                                                      isUsable: iface.isUp && !iface.ipv4.isEmpty)
        }
        .sorted { $0.index < $1.index }
        // N'écrire que ce qui change : l'app rafraîchit toutes les 2 s, et chaque écriture
        // redessinerait l'icône et le menu.
        if found != interfaces { interfaces = found }
        let expensive = WifiCost.shared.isExpensive
        if expensive != wifiIsExpensive { wifiIsExpensive = expensive }
        let primary = Self.primaryInterface()
        if primary != primaryInterfaceName { primaryInterfaceName = primary }
    }

    /// Interface principale du système : State:/Network/Global/IPv4, clé PrimaryInterface.
    private static func primaryInterface() -> String? {
        let value = SCDynamicStoreCopyValue(nil, "State:/Network/Global/IPv4" as CFString) as? [String: Any]
        return value?["PrimaryInterface"] as? String
    }

    func interface(named name: String) -> NetInterface? {
        interfaces.first { $0.name == name }
    }

    private static func enumerate() -> [NetInterface] {
        let displayNames = displayNamesByBSDName()
        var byName: [String: NetInterface] = [:]

        var first: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&first) == 0, let head = first else { return [] }
        defer { freeifaddrs(first) }

        for ptr in sequence(first: head, next: { $0.pointee.ifa_next }) {
            let ifa = ptr.pointee
            let name = String(cString: ifa.ifa_name)
            let flags = Int32(bitPattern: ifa.ifa_flags)
            var entry = byName[name] ?? NetInterface(
                name: name,
                index: if_nametoindex(name),
                displayName: displayNames[name] ?? name,
                ipv4: [],
                ipv6: [],
                isUp: false,
                hasServiceName: displayNames[name] != nil
            )
            entry.isUp = entry.isUp || (flags & IFF_UP != 0 && flags & IFF_RUNNING != 0)

            if let addr = ifa.ifa_addr {
                switch Int32(addr.pointee.sa_family) {
                case AF_INET:
                    if let text = numericHost(addr), !text.hasPrefix("169.254.") { entry.ipv4.append(text) }
                case AF_INET6:
                    if let text = numericHost(addr), !text.lowercased().hasPrefix("fe80:") {
                        entry.ipv6.append(text.split(separator: "%").first.map(String.init) ?? text)
                    }
                default:
                    break
                }
            }
            byName[name] = entry
        }
        return Array(byName.values)
    }

    private static func numericHost(_ addr: UnsafeMutablePointer<sockaddr>) -> String? {
        var buffer = [CChar](repeating: 0, count: Int(NI_MAXHOST))
        let rc = getnameinfo(addr, socklen_t(addr.pointee.sa_len), &buffer, socklen_t(buffer.count), nil, 0, NI_NUMERICHOST)
        return rc == 0 ? String(cString: buffer) : nil
    }

    /// Noms lisibles via SystemConfiguration (CDC F1 : `SCNetworkInterfaceCopyAll`).
    private static func displayNamesByBSDName() -> [String: String] {
        guard let all = SCNetworkInterfaceCopyAll() as? [SCNetworkInterface] else { return [:] }
        var names: [String: String] = [:]
        for interface in all {
            guard let bsd = SCNetworkInterfaceGetBSDName(interface) as String? else { continue }
            names[bsd] = (SCNetworkInterfaceGetLocalizedDisplayName(interface) as String?) ?? bsd
        }
        return names
    }
}
