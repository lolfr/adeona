// SPDX-License-Identifier: AGPL-3.0-or-later
// Adeona — bascule gardée du trafic direct, côté app (cadrage du 01/12, lot 2).
// La séquence vit dans AdeonaCore (`DirectSwitchGuard`, testée) ; ce fichier fournit les vraies
// sondes : connexion TCP par une interface donnée, ordre des services de macOS, ordre précédent
// noté sur disque, et bascule du tunnel par le chemin habituel.

import Foundation
import AdeonaCore
import Network
import SystemConfiguration

/// Résolution + connexion TCP vers une cible publique, par une interface donnée ou par la route
/// ordinaire. Rien n'est envoyé ni téléchargé : la connexion est fermée dès qu'elle est établie.
@MainActor
final class NWReachProbe: ReachabilityProbing {
    private let monitor = NWPathMonitor()
    private let queue = DispatchQueue(label: AdeonaIDs.app + ".reach")
    private var interfaces: [String: NWInterface] = [:]

    init() {
        monitor.pathUpdateHandler = { [weak self] path in
            let found = Dictionary(path.availableInterfaces.map { ($0.name, $0) }, uniquingKeysWith: { first, _ in first })
            Task { @MainActor in self?.interfaces = found }
        }
        monitor.start(queue: queue)
    }

    deinit { monitor.cancel() }

    func reach(_ target: PublicTarget, through interfaceName: String?, timeout: Duration) async -> Double? {
        let parameters = NWParameters.tcp
        parameters.preferNoProxies = true
        if let interfaceName {
            // Interface inconnue du système à cet instant : elle ne peut pas répondre.
            guard let interface = interfaces[interfaceName] else { return nil }
            parameters.requiredInterface = interface
        }
        guard let port = NWEndpoint.Port(rawValue: target.port) else { return nil }
        let connection = NWConnection(host: NWEndpoint.Host(target.host), port: port, using: parameters)
        let started = Date()
        let seconds = Double(timeout.components.seconds) + Double(timeout.components.attoseconds) / 1e18
        let once = Once()
        return await withCheckedContinuation { (continuation: CheckedContinuation<Double?, Never>) in
            let finish: @Sendable (Double?) -> Void = { result in
                guard once.claim() else { return }
                connection.cancel()
                continuation.resume(returning: result)
            }
            connection.stateUpdateHandler = { state in
                switch state {
                case .ready: finish(Date().timeIntervalSince(started) * 1000)
                case .failed, .waiting: finish(nil)   // pas de route, résolution impossible, refus
                default: break
                }
            }
            connection.start(queue: queue)
            queue.asyncAfter(deadline: .now() + seconds) { finish(nil) }
        }
    }
}

/// Garantit qu'une continuation n'est reprise qu'une fois (état, échec et délai peuvent se croiser).
private final class Once: @unchecked Sendable {
    private let lock = NSLock()
    private var claimed = false
    func claim() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if claimed { return false }
        claimed = true
        return true
    }
}

/// Ordre des services de macOS, écrit hors du fil principal (l'écriture a pris jusqu'à 6 s au spike).
@MainActor
final class MacServiceOrdering: ServiceOrdering {
    func currentOrder() async -> [String] {
        ServiceOrder.current().map(\.id)
    }

    func primaryInterface() async -> String? {
        let value = SCDynamicStoreCopyValue(nil, "State:/Network/Global/IPv4" as CFString) as? [String: Any]
        return value?["PrimaryInterface"] as? String
    }

    func apply(_ order: [String]) async -> String? {
        do {
            _ = try await ServiceOrder.applyInBackground(order)
            return nil
        } catch {
            return error.localizedDescription
        }
    }
}

/// Ordre précédent noté le temps d'une bascule directe (T4), restauré au lancement s'il est resté.
@MainActor
final class DefaultsPendingOrder: PendingOrderStoring {
    private let key = "directPendingOrder"
    func save(_ order: [String]) { UserDefaults.standard.set(order, forKey: key) }
    func load() -> [String]? { UserDefaults.standard.stringArray(forKey: key) }
    func clear() { UserDefaults.standard.removeObject(forKey: key) }
}

/// Bascule du tunnel dans la même opération : la bascule gardée habituelle, avec ses étapes
/// affichées et la surveillance mise en pause.
@MainActor
final class DirectTunnelSwitcher: TunnelSwitching {
    private let tunnel: TunnelController
    private let lister: InterfaceLister
    private let journal: Journal
    private let surveillance: TunnelSurveillance?

    init(tunnel: TunnelController, lister: InterfaceLister, journal: Journal, surveillance: TunnelSurveillance?) {
        self.tunnel = tunnel
        self.lister = lister
        self.journal = journal
        self.surveillance = surveillance
    }

    func switchTo(target: UInt32, from previous: UInt32) async -> SwitchOutcome {
        guard let interface = lister.interfaces.first(where: { $0.index == target }) else { return .refused }
        return await GuardedSwitch.run(to: interface, tunnel: tunnel, journal: journal, surveillance: surveillance)?.outcome ?? .refused
    }
}

enum DirectSwitching {
    /// Le garde tel que l'app l'emploie. `tunnel` à `nil` : on ne touche pas au tunnel.
    @MainActor
    static func makeGuard(reach: NWReachProbe, tunnel: DirectTunnelSwitcher?, journal: Journal) -> DirectSwitchGuard {
        DirectSwitchGuard(reach: reach, services: MacServiceOrdering(), pending: DefaultsPendingOrder(),
                          tunnel: tunnel, log: { journal.log($0) })
    }
}
