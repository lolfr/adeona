// SPDX-License-Identifier: AGPL-3.0-or-later
// Adeona — essai de faisabilité de la surveillance app fermée (cadrage
// du 06/12, X1).
//
// Trois questions, posées DE L'INTÉRIEUR de l'extension (autre compte, bac à sable) :
//   1. voit-elle les interfaces et leur nom lisible (SystemConfiguration) ?
//   2. peut-elle envoyer un écho par le tunnel vers le hub ?
//   3. peut-elle envoyer un écho lié à une interface physique ?
// Banc seulement : lecture et échos, aucun changement d'état. Rien ici ne décide.

import Foundation
import AdeonaCore
import SystemConfiguration

enum ExtensionProbe {
    /// Bloquant (au plus ~3 s : trois échos d'une seconde par cible, les cibles en parallèle).
    static func run(tunnelHost: String, publicHost: String, utunName: String?) -> ExtensionProbeReport {
        let names = displayNames()
        var interfaces = enumerate(names: names)
        let utunIndex = utunName.map { if_nametoindex($0) } ?? 0

        var tunnel = EchoDiagnosis(rttMs: nil, failure: "non lancé")
        var utun = EchoDiagnosis(rttMs: nil, failure: utunIndex == 0 ? "interface utun inconnue" : "non lancé")
        var bound = [EchoDiagnosis?](repeating: nil, count: interfaces.count)
        let lock = NSLock()
        let group = DispatchGroup()
        let queue = DispatchQueue.global(qos: .userInitiated)

        queue.async(group: group) {
            let result = best(host: tunnelHost, interfaceIndex: nil)
            lock.withLock { tunnel = result }
        }
        if utunIndex != 0 {
            queue.async(group: group) {
                let result = best(host: tunnelHost, interfaceIndex: utunIndex)
                lock.withLock { utun = result }
            }
        }
        for (position, interface) in interfaces.enumerated() where !interface.ipv4.isEmpty && interface.isUp {
            queue.async(group: group) {
                let result = best(host: publicHost, interfaceIndex: interface.index)
                lock.withLock { bound[position] = result }
            }
        }
        group.wait()

        for position in interfaces.indices {
            interfaces[position].echoMs = bound[position]?.rttMs
            interfaces[position].echoFailure = bound[position]?.failure
        }
        return ExtensionProbeReport(
            interfaces: interfaces, namedBySystemConfiguration: names.count, primaryInterface: primaryInterface(),
            tunnelEchoMs: tunnel.rttMs, tunnelEchoFailure: tunnel.failure,
            utunEchoMs: utun.rttMs, utunEchoFailure: utun.failure)
    }

    /// Jusqu'à trois échos d'une seconde ; le premier qui répond suffit, sinon le dernier échec.
    private static func best(host: String, interfaceIndex: UInt32?) -> EchoDiagnosis {
        var last = EchoDiagnosis(rttMs: nil, failure: "non lancé")
        for _ in 0..<3 {
            last = DarwinEchoProbe.diagnosedEcho(host: host, interfaceIndex: interfaceIndex, timeout: .seconds(1))
            if last.rttMs != nil { return last }
            // Refus de socket ou de liaison : inutile d'insister.
            if let failure = last.failure, failure != "sans réponse" { return last }
        }
        return last
    }

    /// Mêmes appels que l'app (`InterfaceLister`) : c'est leur disponibilité ici qu'on mesure.
    static func displayNames() -> [String: String] {
        guard let all = SCNetworkInterfaceCopyAll() as? [SCNetworkInterface] else { return [:] }
        var names: [String: String] = [:]
        for interface in all {
            guard let bsd = SCNetworkInterfaceGetBSDName(interface) as String? else { continue }
            names[bsd] = (SCNetworkInterfaceGetLocalizedDisplayName(interface) as String?) ?? bsd
        }
        return names
    }

    private static func primaryInterface() -> String? {
        let value = SCDynamicStoreCopyValue(nil, "State:/Network/Global/IPv4" as CFString) as? [String: Any]
        return value?["PrimaryInterface"] as? String
    }

    /// Interfaces qui ont une IPv4 ou un nom lisible (le reste — lo0, awdl, utun… — n'apprend rien).
    static func enumerate(names: [String: String]) -> [ExtensionProbeReport.Interface] {
        var byName: [String: ExtensionProbeReport.Interface] = [:]
        var first: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&first) == 0, let head = first else { return [] }
        defer { freeifaddrs(first) }
        for pointer in sequence(first: head, next: { $0.pointee.ifa_next }) {
            let entry = pointer.pointee
            let name = String(cString: entry.ifa_name)
            let flags = Int32(bitPattern: entry.ifa_flags)
            var interface = byName[name] ?? ExtensionProbeReport.Interface(
                name: name, index: if_nametoindex(name), displayName: names[name], ipv4: [], isUp: false)
            interface.isUp = interface.isUp || (flags & IFF_UP != 0 && flags & IFF_RUNNING != 0)
            if let address = entry.ifa_addr, Int32(address.pointee.sa_family) == AF_INET {
                var buffer = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                if getnameinfo(address, socklen_t(address.pointee.sa_len), &buffer, socklen_t(buffer.count), nil, 0, NI_NUMERICHOST) == 0 {
                    let text = String(cString: buffer)
                    if !text.hasPrefix("169.254."), !text.hasPrefix("127.") { interface.ipv4.append(text) }
                }
            }
            byName[name] = interface
        }
        return byName.values
            .filter { $0.displayName != nil || !$0.ipv4.isEmpty }
            .filter { !$0.name.hasPrefix("utun") && !$0.name.hasPrefix("lo") }
            .sorted { $0.index < $1.index }
    }
}
