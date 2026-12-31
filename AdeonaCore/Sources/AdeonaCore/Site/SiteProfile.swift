// SPDX-License-Identifier: AGPL-3.0-or-later
// Adeona — profil de site : ce que l'app doit savoir de l'installation de son utilisateur
// (réseau de la maison, hub WireGuard, sondes). Avant publication, ces valeurs étaient écrites dans
// le code ; elles vivent désormais dans un fichier hors du dépôt, au format de wg-quick.
//
// Une section absente éteint les fonctions qui en dépendent ; une section incomplète ou illisible
// aussi, et l'analyseur dit pourquoi, ligne à l'appui. Sans fichier du tout, l'app fonctionne :
// connexions, bascules, débits Internet.

import Foundation

public struct SiteProfile: Sendable, Equatable, Codable {
    /// `hôte:port` (IPv4 ou nom).
    public struct Endpoint: Sendable, Equatable, Codable {
        public var host: String
        public var port: UInt16

        public init(host: String, port: UInt16) {
            self.host = host
            self.port = port
        }

        public var text: String { "\(host):\(port)" }
    }

    /// [Home] — reconnaître qu'on est chez soi, et joindre la maison par le tunnel.
    public struct Home: Sendable, Equatable, Codable {
        /// Réseau local de la maison (`192.0.2.0/24`).
        public var subnet: String
        /// Route de couverture annoncée par le tunnel quand la maison est reconnue (facultative).
        public var route: String?
        /// Serveur qui prouve qu'on est chez soi : joint en direct, il doit présenter un certificat
        /// valide pour `brokerName`.
        public var broker: Endpoint
        public var brokerName: String

        public init(subnet: String, route: String? = nil, broker: Endpoint, brokerName: String) {
            self.subnet = subnet
            self.route = route
            self.broker = broker
            self.brokerName = brokerName
        }
    }

    /// [Hub] — le serveur WireGuard au bout du tunnel.
    public struct Hub: Sendable, Equatable, Codable {
        /// Réseau WireGuard entre le Mac et le hub : ses préfixes ne sont jamais retirés du tunnel.
        public var network: String
        /// DNS du mode Voyage (vide : pas de mode Voyage).
        public var dns: [String]
        /// Serveur de débit joint par le tunnel (facultatif).
        public var speedtest: Endpoint?
        /// Débit maximal connu du hub, en Mbit/s (facultatif).
        public var speedtestCeilingMbps: Int?
        /// Sortie « Maison » du mode Voyage : l'adresse IPv4 que le Mac prend dans le
        /// tunnel pour que le hub fasse sortir son trafic par la maison. Absente : pas de sortie Maison.
        public var homeExitAddress: String?
        /// Résolveurs de la sortie Maison ; vide : ceux du mode Voyage (`dns`).
        public var homeExitDNS: [String] { homeExitResolvers ?? [] }
        /// Absent d'un profil enregistré avant l'apparition de la clé : il se relit sans elle.
        private var homeExitResolvers: [String]?

        public init(network: String, dns: [String] = [], speedtest: Endpoint? = nil, speedtestCeilingMbps: Int? = nil,
                    homeExitAddress: String? = nil, homeExitDNS: [String] = []) {
            self.network = network
            self.dns = dns
            self.speedtest = speedtest
            self.speedtestCeilingMbps = speedtestCeilingMbps
            self.homeExitAddress = homeExitAddress
            self.homeExitResolvers = homeExitDNS.isEmpty ? nil : homeExitDNS
        }

        /// La sortie Maison est possible : une adresse de sortie, et un résolveur pour elle.
        public var hasHomeExit: Bool { homeExitAddress != nil && !(homeExitDNS.isEmpty && dns.isEmpty) }

        /// Les résolveurs du mode Voyage pour une sortie donnée.
        public func voyageDNS(for exit: VoyageExit) -> [String] {
            exit == .home && !homeExitDNS.isEmpty ? homeExitDNS : dns
        }
    }

    /// [Probes] — les sondes qui publient leurs mesures sur un broker MQTT, en TLS mutuel.
    public struct Probes: Sendable, Equatable, Codable {
        public var broker: Endpoint
        /// Nom que le certificat du broker doit porter (par défaut : son hôte).
        public var serverName: String
        /// Libellé, dans le trousseau, de l'identité client du Mac.
        public var identity: String
        /// Préfixe des sujets publiés par les sondes (`probes` → `probes/#`).
        public var topics: String
        /// Nom du site de la maison dans les sujets des sondes (`<préfixe>/<site>/…`) et dans les
        /// cibles de la sonde du hub (`<site>-tunnel`) : `[Probes] HomeSite`, `home` par défaut.
        public var homeSite: String { homeSiteName ?? ProbeTargets.defaultHomeSite }
        /// Absent d'un profil enregistré avant l'apparition de la clé : il se relit sans elle.
        private var homeSiteName: String?

        public init(broker: Endpoint, serverName: String? = nil, identity: String, topics: String,
                    homeSite: String? = nil) {
            self.broker = broker
            self.serverName = serverName ?? broker.host
            self.identity = identity
            self.topics = topics
            self.homeSiteName = homeSite
        }
    }

    public var home: Home?
    public var hub: Hub?
    public var probes: Probes?

    public init(home: Home? = nil, hub: Hub? = nil, probes: Probes? = nil) {
        self.home = home
        self.hub = hub
        self.probes = probes
    }

    public static let empty = SiteProfile()
    public var isEmpty: Bool { home == nil && hub == nil && probes == nil }

    /// Transport vers l'extension (configuration du tunnel).
    public var encoded: String {
        let data = (try? JSONEncoder.sorted.encode(self)) ?? Data("{}".utf8)
        return String(decoding: data, as: UTF8.self)
    }

    public init?(encoded: String) {
        guard let value = try? JSONDecoder().decode(SiteProfile.self, from: Data(encoded.utf8)) else { return nil }
        self = value
    }
}

private extension JSONEncoder {
    static var sorted: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return encoder
    }
}

/// Un défaut du fichier, à montrer tel quel dans Réglages et au journal.
public struct SiteProfileProblem: Sendable, Equatable, CustomStringConvertible {
    public var line: Int?
    public var message: String

    public init(line: Int?, message: String) {
        self.line = line
        self.message = message
    }

    public var description: String { line.map { tr("ligne \($0) : \(message)") } ?? message }
}

/// Lecture du fichier `profile.conf` (format wg-quick : sections, `Clé = valeur`, commentaires `#`).
/// Sections et clés sans égard à la casse, comme wg-quick.
public enum SiteProfileFile {
    public static let fileName = "profile.conf"

    public struct Result: Sendable, Equatable {
        public var profile: SiteProfile
        public var problems: [SiteProfileProblem]
    }

    private struct Value {
        var text: String
        var line: Int
    }

    private static let known: [String: Set<String>] = [
        "home": ["subnet", "route", "broker", "brokername"],
        "hub": ["network", "dns", "speedtest", "speedtestceiling", "homeexitaddress", "homeexitdns"],
        "probes": ["broker", "servername", "identity", "topics", "homesite"],
    ]

    public static func parse(_ text: String) -> Result {
        var problems: [SiteProfileProblem] = []
        var sections: [String: [String: Value]] = [:]
        var sectionLines: [String: Int] = [:]
        var current: String?

        for (offset, raw) in text.components(separatedBy: .newlines).enumerated() {
            let number = offset + 1
            let line = stripComment(raw).trimmingCharacters(in: .whitespaces)
            if line.isEmpty { continue }
            if line.hasPrefix("[") {
                guard line.hasSuffix("]") else {
                    problems.append(.init(line: number, message: tr("section mal fermée : « \(line) »")))
                    current = nil
                    continue
                }
                let name = String(line.dropFirst().dropLast()).trimmingCharacters(in: .whitespaces)
                let key = name.lowercased()
                guard known[key] != nil else {
                    problems.append(.init(line: number, message: tr("section inconnue [\(name)] (attendu : [Home], [Hub], [Probes])")))
                    current = nil
                    continue
                }
                if sectionLines[key] != nil {
                    problems.append(.init(line: number, message: tr("section [\(name)] en double : la première compte")))
                    current = nil
                    continue
                }
                sectionLines[key] = number
                sections[key] = [:]
                current = key
                continue
            }
            guard let equals = line.firstIndex(of: "=") else {
                problems.append(.init(line: number, message: tr("ligne illisible : « Clé = valeur » attendu")))
                continue
            }
            guard let section = current else {
                problems.append(.init(line: number, message: tr("valeur hors section")))
                continue
            }
            let name = line[..<equals].trimmingCharacters(in: .whitespaces)
            let value = line[line.index(after: equals)...].trimmingCharacters(in: .whitespaces)
            let key = name.lowercased()
            guard known[section]?.contains(key) == true else {
                problems.append(.init(line: number, message: tr("clé inconnue « \(name) » dans [\(display(section))]")))
                continue
            }
            if sections[section]?[key] != nil {
                problems.append(.init(line: number, message: tr("« \(name) » en double : la première compte")))
                continue
            }
            sections[section]?[key] = Value(text: value, line: number)
        }

        var profile = SiteProfile()
        if let values = sections["home"] {
            profile.home = home(values, line: sectionLines["home"], problems: &problems)
        }
        if let values = sections["hub"] {
            profile.hub = hub(values, line: sectionLines["hub"], problems: &problems)
        }
        if let values = sections["probes"] {
            profile.probes = probes(values, line: sectionLines["probes"], problems: &problems)
        }
        return Result(profile: profile, problems: problems)
    }

    // MARK: - Sections

    private static func home(_ v: [String: Value], line: Int?, problems: inout [SiteProfileProblem]) -> SiteProfile.Home? {
        var ok = true
        let subnet = prefix(v["subnet"], key: "Subnet", section: "Home", sectionLine: line, problems: &problems, ok: &ok)
        let route = v["route"].flatMap { value -> String? in
            guard IPPrefix(value.text) != nil else {
                problems.append(.init(line: value.line, message: tr("Route : préfixe illisible « \(value.text) »")))
                ok = false
                return nil
            }
            return value.text
        }
        let broker = endpoint(v["broker"], key: "Broker", section: "Home", sectionLine: line, problems: &problems, ok: &ok)
        let name = word(v["brokername"], key: "BrokerName", section: "Home", sectionLine: line, problems: &problems, ok: &ok)
        guard ok, let subnet, let broker, let name else {
            problems.append(.init(line: line, message: tr("[Home] ignorée : la maison ne sera pas reconnue")))
            return nil
        }
        return SiteProfile.Home(subnet: subnet, route: route, broker: broker, brokerName: name)
    }

    private static func hub(_ v: [String: Value], line: Int?, problems: inout [SiteProfileProblem]) -> SiteProfile.Hub? {
        var ok = true
        let network = prefix(v["network"], key: "Network", section: "Hub", sectionLine: line, problems: &problems, ok: &ok)
        var dns: [String] = []
        if let value = v["dns"] {
            dns = value.text.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
            if dns.isEmpty || !dns.allSatisfy(isIPv4Address) {
                problems.append(.init(line: value.line, message: tr("DNS : adresses IPv4 séparées par des virgules attendues")))
                ok = false
            }
        }
        var speedtest: SiteProfile.Endpoint?
        if v["speedtest"] != nil {
            speedtest = endpoint(v["speedtest"], key: "Speedtest", section: "Hub", sectionLine: line, problems: &problems, ok: &ok)
        }
        var ceiling: Int?
        if let value = v["speedtestceiling"] {
            if let mbps = Int(value.text), mbps > 0 {
                ceiling = mbps
            } else {
                problems.append(.init(line: value.line, message: tr("SpeedtestCeiling : un nombre entier de Mbit/s attendu")))
                ok = false
            }
        }
        var homeExit: String?
        if let value = v["homeexitaddress"] {
            // « 10.0.0.11 » ou « 10.0.0.11/32 » : une seule adresse, pas un réseau.
            let address = value.text.hasSuffix("/32") ? String(value.text.dropLast(3)) : value.text
            if isIPv4Address(address) {
                homeExit = address
            } else {
                problems.append(.init(line: value.line, message: tr("HomeExitAddress : une adresse IPv4 attendue, pas « \(value.text) »")))
                ok = false
            }
        }
        var homeExitDNS: [String] = []
        if let value = v["homeexitdns"] {
            homeExitDNS = value.text.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
            if homeExitDNS.isEmpty || !homeExitDNS.allSatisfy(isIPv4Address) {
                problems.append(.init(line: value.line, message: tr("HomeExitDNS : adresses IPv4 séparées par des virgules attendues")))
                ok = false
            } else if v["homeexitaddress"] == nil {
                problems.append(.init(line: value.line, message: tr("HomeExitDNS sans HomeExitAddress : ignoré, pas de sortie Maison")))
            }
        }
        guard ok, let network else {
            problems.append(.init(line: line, message: tr("[Hub] ignorée : ni maison reconnue, ni mode Voyage, ni débit par le tunnel")))
            return nil
        }
        return SiteProfile.Hub(network: network, dns: dns, speedtest: speedtest, speedtestCeilingMbps: ceiling,
                               homeExitAddress: homeExit, homeExitDNS: homeExit == nil ? [] : homeExitDNS)
    }

    private static func probes(_ v: [String: Value], line: Int?, problems: inout [SiteProfileProblem]) -> SiteProfile.Probes? {
        var ok = true
        let broker = endpoint(v["broker"], key: "Broker", section: "Probes", sectionLine: line, problems: &problems, ok: &ok)
        var serverName: String?
        if v["servername"] != nil {
            serverName = word(v["servername"], key: "ServerName", section: "Probes", sectionLine: line, problems: &problems, ok: &ok)
        }
        let identity = word(v["identity"], key: "Identity", section: "Probes", sectionLine: line, problems: &problems, ok: &ok)
        var topics = word(v["topics"], key: "Topics", section: "Probes", sectionLine: line, problems: &problems, ok: &ok)
        if let value = topics {
            let trimmed = value.hasSuffix("/") ? String(value.dropLast()) : value
            if trimmed.isEmpty || trimmed.contains("#") || trimmed.contains("+") {
                problems.append(.init(line: v["topics"]?.line, message: tr("Topics : un préfixe sans « # » ni « + » attendu (exemple : probes)")))
                ok = false
            }
            topics = trimmed
        }
        var homeSite: String?
        if v["homesite"] != nil {
            homeSite = word(v["homesite"], key: "HomeSite", section: "Probes", sectionLine: line, problems: &problems, ok: &ok)
            if let value = homeSite, value.contains(where: { "/#+".contains($0) }) {
                problems.append(.init(line: v["homesite"]?.line, message: tr("HomeSite : un nom sans « / », « # » ni « + » attendu (exemple : home)")))
                ok = false
            }
        }
        guard ok, let broker, let identity, let topics else {
            problems.append(.init(line: line, message: tr("[Probes] ignorée : pas de verdict des sondes")))
            return nil
        }
        return SiteProfile.Probes(broker: broker, serverName: serverName, identity: identity, topics: topics, homeSite: homeSite)
    }

    // MARK: - Valeurs

    private static func prefix(_ value: Value?, key: String, section: String, sectionLine: Int?,
                               problems: inout [SiteProfileProblem], ok: inout Bool) -> String? {
        guard let value else {
            problems.append(.init(line: sectionLine, message: tr("[\(section)] : « \(key) » manquant")))
            ok = false
            return nil
        }
        guard let parsed = IPPrefix(value.text), !parsed.isIPv6, value.text.contains("/") else {
            problems.append(.init(line: value.line, message: tr("\(key) : préfixe IPv4 illisible « \(value.text) » (exemple : 192.0.2.0/24)")))
            ok = false
            return nil
        }
        return value.text
    }

    private static func endpoint(_ value: Value?, key: String, section: String, sectionLine: Int?,
                                 problems: inout [SiteProfileProblem], ok: inout Bool) -> SiteProfile.Endpoint? {
        guard let value else {
            problems.append(.init(line: sectionLine, message: tr("[\(section)] : « \(key) » manquant")))
            ok = false
            return nil
        }
        guard let colon = value.text.lastIndex(of: ":"),
              case let host = String(value.text[..<colon]), !host.isEmpty, !host.contains(" "),
              let port = UInt16(value.text[value.text.index(after: colon)...]), port != 0 else {
            problems.append(.init(line: value.line, message: tr("\(key) : « hôte:port » attendu, pas « \(value.text) »")))
            ok = false
            return nil
        }
        return SiteProfile.Endpoint(host: host, port: port)
    }

    private static func word(_ value: Value?, key: String, section: String, sectionLine: Int?,
                             problems: inout [SiteProfileProblem], ok: inout Bool) -> String? {
        guard let value else {
            problems.append(.init(line: sectionLine, message: tr("[\(section)] : « \(key) » manquant")))
            ok = false
            return nil
        }
        guard !value.text.isEmpty, !value.text.contains(" ") else {
            problems.append(.init(line: value.line, message: tr("\(key) : un mot sans espace attendu")))
            ok = false
            return nil
        }
        return value.text
    }

    // MARK: - Outils

    /// `# commentaire` en début de ligne ou après une valeur (précédé d'une espace).
    private static func stripComment(_ line: String) -> String {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        if trimmed.hasPrefix("#") || trimmed.hasPrefix(";") { return "" }
        if let range = line.range(of: " #") ?? line.range(of: "\t#") { return String(line[..<range.lowerBound]) }
        return line
    }

    static func isIPv4Address(_ text: String) -> Bool {
        let parts = text.split(separator: ".", omittingEmptySubsequences: false)
        return parts.count == 4 && parts.allSatisfy { part in
            guard let n = Int(part), (0...255).contains(n) else { return false }
            return String(n) == part
        }
    }

    private static func display(_ key: String) -> String {
        switch key {
        case "home": return "Home"
        case "hub": return "Hub"
        default: return "Probes"
        }
    }

    /// Le profil d'exemple publié avec le dépôt : adresses de documentation (RFC 5737), aucune
    /// installation réelle. Il doit se lire sans aucun défaut (test).
    public static let example = """
    # Adeona site profile: what the app needs to know about your installation.
    # Copy it to ~/Library/Application Support/Adeona/profile.conf and adapt it.
    # A missing section turns off the features that depend on it; the app says which.

    [Home]
    # Local network of your home: used to recognise that the Mac is at home.
    Subnet = 192.0.2.0/24
    # Route announced in the tunnel to reach home from elsewhere (optional).
    Route = 192.0.2.0/23
    # Server that proves you are at home: reached directly, it must present a certificate
    # valid for BrokerName.
    Broker = 192.0.2.10:8883
    BrokerName = broker.example.org

    [Hub]
    # WireGuard network between the Mac and the hub.
    Network = 198.51.100.0/24
    # DNS of the Voyage mode (optional).
    DNS = 198.51.100.1
    # Speed test server reached through the tunnel, and the hub's known ceiling (optional).
    Speedtest = 198.51.100.1:5201
    SpeedtestCeiling = 500
    # Home exit of the Voyage mode (optional): the Mac's tunnel address when it chooses to leave
    # the Internet through home (the hub must route it there), and the resolver used then.
    HomeExitAddress = 198.51.100.11
    HomeExitDNS = 192.0.2.10

    [Probes]
    # MQTT broker where the probes publish, with mutual TLS (optional section).
    Broker = 192.0.2.10:8884
    # Name the broker's certificate must carry (defaults to the Broker host).
    ServerName = 192.0.2.10
    # Label of the Mac's client identity in the keychain.
    Identity = adeona-mac
    # Prefix of the probes' topics.
    Topics = probes
    # Name of the home site in the probes' topics and in the hub probe's targets
    # (<site>-tunnel); defaults to home.
    HomeSite = home

    """
}
