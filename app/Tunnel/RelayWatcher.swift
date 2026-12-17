// SPDX-License-Identifier: AGPL-3.0-or-later
// Adeona — relais de la surveillance du tunnel quand l'app se tait (cadrage du 06/12,
// architecture B, X2 à X5).
//
// L'app surveille tant qu'elle vit et bat toutes les 10 s. Après 30 s sans battement, cette boucle
// prend la main avec LA MÊME logique que l'app (`TunnelMonitor`, `SwitchGuard`, AdeonaCore) :
// relance sur un nouveau port, puis repli si le dernier mode connu est Suivi. Pas de retour
// automatique (il a besoin du score de l'app), pas de statistiques (X5 : en trou). Au premier
// battement elle finit son tour en cours, puis se tait.
//
// Ce que l'essai du 08/12 a établi, et dont ce fichier dépend :
//   - un écho vers le hub NON lié n'entre pas dans le tunnel depuis l'extension (sans réponse),
//     le même écho LIÉ À utun répond : ici, tout écho « par le tunnel » est lié à utun ;
//   - un écho lié à une interface physique répond ;
//   - SystemConfiguration rend les noms des interfaces.
//
// Tout tourne sur l'acteur principal (la System Extension sert sa file principale, `main.swift`).

import Foundation
import AdeonaCore
import os

@MainActor
final class RelayWatcher {
    /// Ce que le fournisseur prête au relais. Les ordres vont droit à l'adaptateur WireGuard, sans
    /// repasser par les messages de l'app.
    struct Backend {
        var rebind: () async -> String?
        var pin: (UInt32) async -> String?
        var boundInterface: () async -> UInt32
        var utunName: () -> String?
        var routeChangeAgeMs: () -> Double?
        /// Vrai pendant une réaction : le fournisseur refuse alors les ordres de l'app.
        var setReacting: (Bool) -> Void
    }

    struct HeartbeatReport {
        var wasInCharge: Bool
        var events: [AppEvent]
        var dropped: Int
    }

    private let facts: WgQuickFacts
    private let backend: Backend
    private let log = Logger(subsystem: AdeonaIDs.tunnelLogSubsystem, category: "relay")

    private var policy = RelayPolicy(startedAt: ProcessInfo.processInfo.systemUptime)
    private var journal = RelayLog()
    /// Présent seulement quand l'extension a la main.
    private var monitor: TunnelMonitor?
    private var interfaces: RelayInterfaces?
    private var task: Task<Void, Never>?

    init(facts: WgQuickFacts, backend: Backend) {
        self.facts = facts
        self.backend = backend
    }

    func start() {
        guard task == nil else { return }
        // Éveillé maintenant : à la panne, la réponse de macOS doit déjà être là (D3 du 08/12).
        _ = WifiCost.shared
        log.notice("RELAY armed: takes over after \(Int(RelayPolicy.silence)) s without a heartbeat")
        task = Task { [weak self] in await self?.loop() }
    }

    func stop() {
        task?.cancel()
        task = nil
        monitor = nil
        backend.setReacting(false)
    }

    /// Battement de l'app. La main lui revient ; un tour en cours se termine d'abord (la boucle le
    /// constate à son prochain passage). Rend ce que l'extension a fait depuis le dernier relevé.
    func heartbeat(_ settings: RelaySettings?) -> HeartbeatReport {
        let wasInCharge = monitor != nil
        policy.heartbeat(settings, at: ProcessInfo.processInfo.systemUptime)
        if wasInCharge {
            // La main est rendue à l'instant ; un tour en cours garde sa référence et se termine.
            monitor = nil
            backend.setReacting(false)
            log.notice("RELAY hands back: the app beats again")
            note(AppEvent(date: Date(), kind: .tunnel, severity: .good, text: "L'app est revenue · elle reprend la surveillance du tunnel"))
        }
        let drained = journal.drain()
        return HeartbeatReport(wasInCharge: wasInCharge, events: drained.events, dropped: drained.dropped)
    }

    // MARK: - Boucle

    private func loop() async {
        while !Task.isCancelled {
            let started = ContinuousClock.now
            guard policy.extensionInCharge(at: ProcessInfo.processInfo.systemUptime) else {
                try? await Task.sleep(for: .seconds(2))
                continue
            }
            let monitor = self.monitor ?? takeOver()
            // Le mode peut avoir changé entre deux silences.
            monitor.mode = policy.mode
            interfaces?.update(order: policy.order, mobile: policy.mobile)
            await monitor.step()
            backend.setReacting(false)
            // Main rendue pendant le tour : pas d'attente longue (état dégradé), on repasse par la règle.
            guard self.monitor === monitor else { continue }
            await monitor.sleepUntilNextStep(startedAt: started)
        }
    }

    private func takeOver() -> TunnelMonitor {
        let echo = TunnelBoundEcho(utunName: backend.utunName)
        let verifier = TunnelEchoVerifier(echo: echo, tunnelHost: facts.tunnelHost, traffic: DarwinInterfaceCounters())
        let guardian = SwitchGuard(
            route: DarwinRouteProbe(), echo: echo, tunnel: RelayPinner(pin: backend.pin), verifier: verifier,
            log: { [log] line in log.notice("RELAY \(line, privacy: .public)") })
        let interfaces = RelayInterfaces(boundInterface: backend.boundInterface, order: policy.order, mobile: policy.mobile)
        let monitor = TunnelMonitor(
            echo: echo, tunnelHost: facts.tunnelHost,
            rebinder: RelayRebinder(rebind: backend.rebind),
            verifier: verifier,
            switcher: RelaySwitcher(guardian: guardian, endpoint: facts.endpoint),
            interfaces: interfaces,
            mode: policy.mode)
        monitor.excuser = RelayExcuser(ageMs: backend.routeChangeAgeMs)
        monitor.onEvent = { [weak self] event in self?.record(event) }
        self.monitor = monitor
        self.interfaces = interfaces
        let known = policy.settings == nil ? " · réglages de l'app inconnus : relance sur place seulement" : ""
        note(AppEvent(date: Date(), kind: .tunnel, severity: .warning,
                      text: "App muette depuis \(Int(RelayPolicy.silence)) s · l'extension surveille le tunnel (mode \(policy.mode.rawValue))\(known)"))
        return monitor
    }

    private func record(_ event: MonitorEvent) {
        // Seuil de panne atteint : une réaction commence (relance, puis repli). Levé par la boucle
        // au retour du tour.
        if case .down = event { backend.setReacting(true) }
        let names = interfaces?.names ?? [:]
        guard var typed = AppEvent.monitored(event, interfaceName: { names[$0] }, at: Date()) else { return }
        typed.text = "App fermée · " + typed.text
        note(typed)
    }

    private func note(_ event: AppEvent) {
        log.notice("RELAY event: \(event.text, privacy: .public)")
        journal.append(event)
    }
}

// MARK: - Adaptateurs

/// Écho « par le tunnel » depuis l'extension : lié à l'interface utun (essai du 08/12, voir en
/// tête). Un écho demandé par une interface précise (pré-vol d'une bascule) passe tel quel.
@MainActor
private final class TunnelBoundEcho: EchoProbing {
    private let utunName: () -> String?
    private let probe = DarwinEchoProbe()

    init(utunName: @escaping () -> String?) { self.utunName = utunName }

    func echo(to host: String, interfaceIndex: UInt32?, timeout: Duration) async -> Double? {
        if let interfaceIndex { return await probe.echo(to: host, interfaceIndex: interfaceIndex, timeout: timeout) }
        // utun inconnue : le tunnel n'est pas monté, rien ne peut répondre.
        guard let name = utunName() else { return nil }
        let index = if_nametoindex(name)
        guard index != 0 else { return nil }
        return await probe.echo(to: host, interfaceIndex: index, timeout: timeout)
    }
}

@MainActor
private final class RelayRebinder: TunnelRebinding {
    private let action: () async -> String?
    init(rebind: @escaping () async -> String?) { action = rebind }
    func rebind() async -> String? { await action() }
}

@MainActor
private final class RelayPinner: TunnelPinning {
    private let action: (UInt32) async -> String?
    init(pin: @escaping (UInt32) async -> String?) { action = pin }
    func pin(interfaceIndex: UInt32) async -> String? { await action(interfaceIndex) }
}

@MainActor
private final class RelaySwitcher: TunnelSwitching {
    private let guardian: SwitchGuard
    private let endpoint: Endpoint

    init(guardian: SwitchGuard, endpoint: Endpoint) {
        self.guardian = guardian
        self.endpoint = endpoint
    }

    func switchTo(target: UInt32, from previous: UInt32) async -> SwitchOutcome {
        await guardian.switchTo(target: target, from: previous, endpoint: endpoint).outcome
    }
}

/// Même excuse que dans l'app (`RouteChangeExcuser`) : un écho perdu dans les 3 s qui suivent un
/// changement des routes du tunnel n'est pas compté. Ici la mesure est lue sur place.
@MainActor
private final class RelayExcuser: MissExcusing {
    static let windowMs: Double = 3000
    private let ageMs: () -> Double?
    init(ageMs: @escaping () -> Double?) { self.ageMs = ageMs }

    func excuseForMiss() async -> String? {
        guard let age = ageMs(), age <= Self.windowMs else { return nil }
        return String(format: "routes du tunnel changées il y a %.0f ms", age)
    }
}

/// Interfaces vues de l'extension, classées comme dans l'app (`InterfaceKind`, `InterfaceVisibility`,
/// `FallbackOrder` de AdeonaCore), avec les réglages reçus par le battement.
@MainActor
private final class RelayInterfaces: MonitorInterfaces {
    private let boundInterface: () async -> UInt32
    private var order: FallbackOrder
    private var mobile: MobileSubnets
    /// Noms affichés par index, de la dernière lecture : pour le texte des événements.
    private(set) var names: [UInt32: String] = [:]

    init(boundInterface: @escaping () async -> UInt32, order: FallbackOrder, mobile: MobileSubnets) {
        self.boundInterface = boundInterface
        self.order = order
        self.mobile = mobile
    }

    func update(order: FallbackOrder, mobile: MobileSubnets) {
        self.order = order
        self.mobile = mobile
    }

    func currentInterface() async -> UInt32 {
        await boundInterface()
    }

    func fallbackCandidates(excluding current: UInt32) async -> [UInt32] {
        order.candidates(list(), excluding: current)
    }

    func isUsable(_ interface: UInt32) async -> Bool {
        list().first { $0.index == interface }?.isUsable ?? false
    }

    private func list() -> [InterfaceInfo] {
        let found = ExtensionProbe.enumerate(names: ExtensionProbe.displayNames())
            .filter { !InterfaceVisibility.isHidden(bsdName: $0.name, hasServiceName: $0.displayName != nil,
                                                    isUsable: $0.isUp && !$0.ipv4.isEmpty) }
            .map { found -> InterfaceInfo in
                let shown = found.displayName ?? found.name
                return InterfaceInfo(name: found.name, index: found.index, displayName: shown, isUp: found.isUp, hasIPv4: !found.ipv4.isEmpty,
                                     kind: InterfaceKind.classify(displayName: shown, bsdName: found.name, ipv4: found.ipv4,
                                                                  mobile: mobile, wifiIsExpensive: WifiCost.shared.isExpensive))
            }
        for info in found { names[info.index] = info.displayName }
        return found
    }
}
