// SPDX-License-Identifier: AGPL-3.0-or-later
// Adeona — reconnaissance du réseau de la maison dans l'extension (CDC §7.4).
//
// Observe les chemins réseau (NWPathMonitor), lit les adresses IPv4 des interfaces physiques, fait
// la preuve TLS par l'interface candidate, et applique la décision de HomeDetector (AdeonaCore)
// selon le mode à trois états. Tourne dans l'extension : actif dès que le tunnel est monté, même
// app fermée. Tout passe par `queue` (aucun état partagé hors de cette file).

import Darwin
import Foundation
import AdeonaCore
import Network
import os

final class HomeWatcher {
    // Preuve (T3) : le broker de la maison (`[Home] Broker` du profil de site), joint EN DIRECT par
    // l'interface candidate, doit présenter un certificat valide pour `[Home] BrokerName` (le broker
    // n'exige pas de certificat client). On valide le nom et la chaîne, sans épingler de clé.
    static let proofTimeout: TimeInterval = 2

    /// Applique une décision (true = split annoncé ; `cover` = route de couverture à la place du split,
    /// mode automatique seulement) ; rappelle avec `true` si elle a été appliquée.
    typealias Apply = (_ splitOn: Bool, _ cover: Bool, _ reason: String, _ done: @escaping (Bool) -> Void) -> Void

    private let queue = DispatchQueue(label: AdeonaIDs.tunnel + ".home")
    private let log = Logger(subsystem: AdeonaIDs.tunnelLogSubsystem, category: "home")
    private let apply: Apply
    /// Rappelé à chaque décision du détecteur, QUEL QUE SOIT le mode : `true` = maison prouvée. Le mode
    /// Voyage s'y suspend (T2 du cadrage du 10/12). Posé avant `start()`, lu sur `queue`.
    var onRecognition: ((Bool) -> Void)?
    /// Rappelé UNE fois par montée, à la première décision « maison ou pas » (vrai = maison) : le
    /// mode Voyage demandé attend cette décision pour s'allumer. Sans maison
    /// reconnaissable dans le profil, la décision (« pas la maison ») tombe au démarrage.
    var onFirstDecision: ((Bool) -> Void)?
    private var firstDecisionReported = false

    /// La maison du profil de site ; `nil` : aucune, le split reste annoncé (passage par le hub).
    private var home: SiteProfile.Home?
    private var detector: HomeDetector?
    private var lastPath: NWPath?
    private var mode: RouteMode = .automatic
    private var monitor: NWPathMonitor?
    private var timer: DispatchSourceTimer?
    private var interfaces: [String: NWInterface] = [:]
    private var applied: (splitOn: Bool, cover: Bool, reason: String) = (true, false, "démarrage : passage par le hub")

    init(apply: @escaping Apply) {
        self.apply = apply
    }

    // MARK: - Cycle de vie

    func start() {
        queue.async { [self] in
            guard monitor == nil else { return }
            let monitor = NWPathMonitor()
            monitor.pathUpdateHandler = { [weak self] path in self?.pathChanged(path) }
            monitor.start(queue: queue)
            self.monitor = monitor
            let timer = DispatchSource.makeTimerSource(queue: queue)
            timer.schedule(deadline: .now() + 1, repeating: 1)
            timer.setEventHandler { [weak self] in self?.tick() }
            timer.resume()
            self.timer = timer
            reportFirstDecision()
            log.notice("NICE watcher started (mode \(self.mode.rawValue, privacy: .public))")
        }
    }

    func stop() {
        queue.sync {
            monitor?.cancel()
            monitor = nil
            timer?.cancel()
            timer = nil
        }
    }

    /// État courant, pour la réponse à `status`.
    var snapshot: (mode: RouteMode, splitOn: Bool, reason: String) {
        queue.sync { (mode, applied.splitOn, applied.reason) }
    }

    /// Change le mode ; rappelle avec l'état obtenu.
    func setMode(_ new: RouteMode, completion: @escaping (_ ok: Bool, _ splitOn: Bool, _ reason: String) -> Void) {
        queue.async { [self] in
            mode = new
            let target: (Bool, String)
            switch new {
            case .alwaysHub: target = (true, "mode « toujours par le hub »")
            case .neverHub: target = (false, "mode « jamais par le hub »")
            case .automatic: target = (detector?.splitOn ?? true, "mode automatique : \(detector?.reason ?? Self.noHome)")
            }
            log.notice("NICE mode → \(new.rawValue, privacy: .public)")
            perform(target.0, target.1) { ok in completion(ok, self.applied.splitOn, self.applied.reason) }
        }
    }

    /// Le banc a imposé un état à la main (commande `splitRoutes`) : on le note sans rien réappliquer.
    func noteManual(splitOn: Bool) {
        queue.async { [self] in
            mode = splitOn ? .alwaysHub : .neverHub
            applied = (splitOn, false, "imposé par le banc (splitRoutes)")
        }
    }

    /// Pas de maison dans le profil : rien à reconnaître.
    static let noHome = "pas de maison dans le profil, passage par le hub"

    /// La maison du profil a changé (démarrage ou commande `profile`). Une autre maison repart de
    /// zéro : split annoncé, nouvelle preuve. Aucune maison : split annoncé, et il le reste.
    func setHome(_ new: SiteProfile.Home?) {
        queue.async { [self] in
            guard new != home else { return }
            home = new
            detector = new.map { HomeDetector(subnet: $0.subnet) }
            log.notice("NICE home → \(new.map { "\($0.subnet) · \($0.broker.text)" } ?? "aucune", privacy: .public)")
            onRecognition?(false)
            if mode == .automatic {
                perform(true, new == nil ? Self.noHome : "maison du profil changée : nouvelle preuve") { _ in }
            }
            if let lastPath { pathChanged(lastPath) }
            reportFirstDecision()
        }
    }

    /// Rapporte la première décision, une seule fois, après les actions qui l'ont produite
    /// (`onRecognition` passe donc avant).
    private func reportFirstDecision() {
        guard !firstDecisionReported, monitor != nil else { return }
        let decision: Bool
        if let detector {
            guard detector.decided else { return }
            decision = !detector.splitOn
        } else {
            decision = false
        }
        firstDecisionReported = true
        log.notice("NICE first decision: \(decision ? "home" : "away", privacy: .public)")
        onFirstDecision?(decision)
    }

    // MARK: - Observations

    /// Fait avancer le détecteur, s'il y a une maison.
    private func step(_ change: (inout HomeDetector) -> [HomeAction]) {
        guard var current = detector else { return }
        let actions = change(&current)
        detector = current
        run(actions)
        reportFirstDecision()
    }

    private func pathChanged(_ path: NWPath) {
        lastPath = path
        var candidates: [HomeCandidate] = []
        var seen: [String: NWInterface] = [:]
        for interface in path.availableInterfaces where Self.isPhysical(interface) {
            seen[interface.name] = interface
            for address in Self.ipv4Addresses(of: interface.name) {
                candidates.append(HomeCandidate(ifName: interface.name, ifIndex: UInt32(interface.index), ipv4: address))
            }
        }
        interfaces = seen
        log.info("NICE path: \(candidates.map { "\($0.ifName)=\($0.ipv4)" }.joined(separator: " "), privacy: .public)")
        step { $0.observe(candidates, now: Date()) }
    }

    private func tick() {
        step { $0.tick(now: Date()) }
    }

    private func run(_ actions: [HomeAction]) {
        for action in actions {
            switch action {
            case .prove(let candidate):
                prove(candidate)
            case .setSplit(let on, let reason):
                log.notice("NICE decision split=\(on) : \(reason, privacy: .public)")
                onRecognition?(!on)
                guard mode == .automatic else { continue }
                perform(on, reason) { [weak self] ok in
                    guard let self, !ok else { return }
                    self.detector?.applyFailed(now: Date())
                }
            }
        }
    }

    /// Applique si nécessaire, puis rappelle sur `queue`.
    private func perform(_ on: Bool, _ reason: String, completion: @escaping (Bool) -> Void) {
        // La couverture n'existe qu'en automatique : en « jamais par le hub » (chez un tiers), elle
        // ramènerait .210 dans le tunnel, l'inverse de ce qui est demandé.
        let cover = !on && mode == .automatic
        if on == applied.splitOn && cover == applied.cover {
            applied.reason = reason
            completion(true)
            return
        }
        apply(on, cover, reason) { [weak self] ok in
            guard let self else { return }
            self.queue.async {
                if ok { self.applied = (on, cover, reason) }
                completion(ok)
            }
        }
    }

    // MARK: - Preuve TLS

    private func prove(_ candidate: HomeCandidate) {
        guard let home, let port = NWEndpoint.Port(rawValue: home.broker.port) else { return }
        guard let interface = interfaces[candidate.ifName] else {
            step { $0.proofResult(false, for: candidate, detail: "interface \(candidate.ifName) absente", now: Date()) }
            return
        }
        let tls = NWProtocolTLS.Options()
        sec_protocol_options_set_tls_server_name(tls.securityProtocolOptions, home.brokerName)
        let parameters = NWParameters(tls: tls, tcp: NWProtocolTCP.Options())
        parameters.requiredInterface = interface   // en direct, même si une route passe par le tunnel
        parameters.preferNoProxies = true
        let connection = NWConnection(
            host: NWEndpoint.Host(home.broker.host),
            port: port,
            using: parameters
        )
        let started = Date()
        var finished = false
        // `inconclusive` : délai dépassé, sans erreur. Le détecteur retente une fois ce cas-là avant
        // de rétablir le hub (décision du 02/12) ; les échecs francs restent sanctionnés aussitôt.
        let finish: (Bool, String, Bool) -> Void = { [weak self] ok, detail, inconclusive in
            guard let self, !finished else { return }
            finished = true
            connection.cancel()
            let ms = Date().timeIntervalSince(started) * 1000
            self.log.notice("NICE proof \(ok ? "OK" : "FAILED", privacy: .public) via \(candidate.ifName, privacy: .public) in \(ms, format: .fixed(precision: 0)) ms : \(detail, privacy: .public)")
            self.step { $0.proofResult(ok, for: candidate, detail: detail, inconclusive: inconclusive, now: Date()) }
        }
        connection.stateUpdateHandler = { state in
            switch state {
            case .ready: finish(true, "certificat valide pour \(home.brokerName)", false)
            case .failed(let error): finish(false, "\(error)", false)
            case .waiting(let error): finish(false, "en attente : \(error)", false)
            default: break
            }
        }
        connection.start(queue: queue)
        queue.asyncAfter(deadline: .now() + Self.proofTimeout) {
            finish(false, "délai de \(Int(Self.proofTimeout)) s dépassé", true)
        }
    }

    // MARK: - Interfaces

    private static func isPhysical(_ interface: NWInterface) -> Bool {
        guard interface.type != .loopback else { return false }
        let excluded = ["utun", "ipsec", "awdl", "llw", "bridge", "gif", "stf", "anpi", "ap"]
        return !excluded.contains { interface.name.hasPrefix($0) }
    }

    /// Adresses IPv4 d'une interface (getifaddrs).
    static func ipv4Addresses(of name: String) -> [String] {
        var head: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&head) == 0, let first = head else { return [] }
        defer { freeifaddrs(head) }
        var result: [String] = []
        for entry in sequence(first: first, next: { $0.pointee.ifa_next }) {
            guard String(cString: entry.pointee.ifa_name) == name,
                  let addr = entry.pointee.ifa_addr, addr.pointee.sa_family == UInt8(AF_INET) else { continue }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            if getnameinfo(addr, socklen_t(addr.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 {
                result.append(String(cString: host))
            }
        }
        return result
    }
}
