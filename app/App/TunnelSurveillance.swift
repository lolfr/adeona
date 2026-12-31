// SPDX-License-Identifier: AGPL-3.0-or-later
// Adeona — surveillance continue du tunnel dans le spike (CDC §7.2, cadrage du 30/11).
// La logique vit dans AdeonaCore (TunnelMonitor) ; ce fichier la relie à l'extension, au garde,
// à la liste des interfaces, au journal et à un CSV d'événements pour le banc.

import Foundation
import AdeonaCore
import Network

/// Relance sur un nouveau port local, par l'extension (patch 0008).
@MainActor
final class TunnelRebindAdapter: TunnelRebinding {
    private let tunnel: TunnelController

    init(tunnel: TunnelController) {
        self.tunnel = tunnel
    }

    func rebind() async -> String? {
        do {
            let result = try await tunnel.send(.rebind)
            return result.reply.ok ? nil : (result.reply.error ?? "refus sans message")
        } catch {
            return error.localizedDescription
        }
    }
}

/// Excuse un écho perdu quand les routes du tunnel viennent de changer (retrait ou annonce du split,
/// §7.4). Fenêtre de 3 s : le délai d'expiration de l'écho (1,5 s) plus la perturbation mesurée le
/// 30/11 (un écho manqué 1 s après un retrait). Le message à l'extension est local : il aboutit même
/// si le tunnel est en panne, et un tunnel réellement tombé n'est excusé que pendant ces 3 s.
@MainActor
final class RouteChangeExcuser: MissExcusing {
    static let windowMs: Double = 3000
    private let tunnel: TunnelController

    init(tunnel: TunnelController) {
        self.tunnel = tunnel
    }

    func excuseForMiss() async -> String? {
        guard let age = (try? await tunnel.send(.status))?.reply.routeChangeAgeMs, age <= Self.windowMs else { return nil }
        return String(format: "routes du tunnel changées il y a %.0f ms", age)
    }
}

/// Bascule gardée (SwitchGuard) vue par la surveillance.
@MainActor
final class GuardSwitchAdapter: TunnelSwitching {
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

/// Interface courante (statut de l'extension) et repli dans l'ordre fixe Ethernet, Wi-Fi, iPhone
/// (T3, en attendant le score de F1), parmi les interfaces actives qui ont une IPv4.
@MainActor
final class SpikeMonitorInterfaces: MonitorInterfaces {
    private let tunnel: TunnelController
    private let lister: InterfaceLister
    /// Ordre de repli courant (préférences) : relu à chaque panne, pas figé au démarrage.
    private let order: () -> FallbackOrder

    init(tunnel: TunnelController, lister: InterfaceLister, order: @escaping () -> FallbackOrder) {
        self.tunnel = tunnel
        self.lister = lister
        self.order = order
    }

    func currentInterface() async -> UInt32 {
        await tunnel.refreshStatus()?.boundIfIndex ?? 0
    }

    func fallbackCandidates(excluding current: UInt32) async -> [UInt32] {
        lister.refresh()
        // Classement et ordre : AdeonaCore (FallbackOrder), commun au menu et à l'icône.
        return order().candidates(lister.infos, excluding: current)
    }

    /// Active et pourvue d'une IPv4 : le même critère que pour une interface de repli. Une interface
    /// absente de la liste (retirée, ou masquée parce qu'inutilisable) ne peut plus rien porter.
    func isUsable(_ interface: UInt32) async -> Bool {
        lister.refresh()
        guard let info = lister.infos.first(where: { $0.index == interface }) else { return false }
        return info.isUp && info.hasIPv4
    }
}

/// Retour automatique vers l'interface préférée (cadrage du 02/12, lot 2a) : la règle vit dans
/// AdeonaCore (`ReturnPolicy`, testée) ; ici, les interfaces, l'ordre et les mesures du score.
@MainActor
final class ReturnAdapter: TunnelReturning {
    private var policy = ReturnPolicy()
    private let lister: InterfaceLister
    private let order: () -> FallbackOrder
    private let cleanRounds: (UInt32) -> Int
    private let nextRoundIn: () -> TimeInterval?
    private let journal: Journal

    init(lister: InterfaceLister, order: @escaping () -> FallbackOrder, cleanRounds: @escaping (UInt32) -> Int,
         nextRoundIn: @escaping () -> TimeInterval? = { nil }, journal: Journal) {
        self.lister = lister
        self.order = order
        self.cleanRounds = cleanRounds
        self.nextRoundIn = nextRoundIn
        self.journal = journal
    }

    func returnTarget(carrier: UInt32, blocked: Set<UInt32>) async -> UInt32? {
        policy.target(order: order(), interfaces: lister.infos, carrier: carrier, blocked: blocked, cleanRounds: cleanRounds, now: Date())
    }

    func outageHappened() {
        policy.noteOutage(now: Date())
    }

    /// Retour attendu et délai estimé, pour l'annoncer. `expressRounds` :
    /// tours que le retour express en cours mesure en rafale.
    func expectedReturn(carrier: UInt32, expressRounds: Int = 0) -> (target: UInt32, seconds: TimeInterval)? {
        policy.expectedReturn(order: order(), interfaces: lister.infos, carrier: carrier, cleanRounds: cleanRounds,
                              nextRoundIn: nextRoundIn(), expressRounds: expressRounds, now: Date())
    }

    /// Panne constatée par l'extension pendant un silence de l'app, à son heure réelle (D2 du 08/12).
    func outageHappened(at date: Date) {
        policy.noteOutage(now: date)
    }

    func returnAttempted(to target: UInt32, committed: Bool) {
        policy.noteReturn(to: target, committed: committed, now: Date())
        if !committed {
            journal.log("surveillance : retour raté, prochain essai après \(policy.requiredRounds) tours de mesure sans perte")
        }
    }

    func portalSeen(_ interface: UInt32, passed: Bool) {
        if passed {
            policy.notePortalPassed(interface, now: Date())
        } else if policy.notePortalFound(interface, now: Date()) {
            journal.log("surveillance : retour raté vers l'interface \(interface) dû à son portail, effacé · "
                        + "\(policy.requiredRounds) tours de mesure exigés")
        }
    }

    func manualChoice() {
        policy.noteManualChoice()
    }

    func modeChanged() {
        policy.noteModeChange()
    }
}

@Observable
@MainActor
final class TunnelSurveillance {
    /// Mode de bascule, mémorisé d'un lancement à l'autre (consigne du 30/11, §3).
    var mode: MonitorMode = MonitorMode(rawValue: UserDefaults.standard.string(forKey: "monitorMode") ?? "") ?? .manual {
        didSet {
            monitor?.mode = mode
            returner?.modeChanged()
            refusedReturn = nil
            backup = nil
            UserDefaults.standard.set(mode.rawValue, forKey: "monitorMode")
        }
    }
    /// Ordre de repli (préférences), tenu à jour par l'app.
    var fallbackOrder: FallbackOrder = .standard
    /// Santé vue par la surveillance ; `nil` quand elle ne tourne pas. L'interface lit cette
    /// énumération, pas le libellé.
    private(set) var health: MonitorHealth?
    /// Heure du dernier écho reçu par le tunnel (« muet depuis n s » dans le menu).
    private(set) var lastEchoAt: Date?
    private(set) var isRunning = false
    /// En panne faute de toute connexion (porteuse disparue, rien d'autre) : ce n'est pas le
    /// tunnel, pas d'alerte, le menu dit « Pas de connexion » d'un ton neutre.
    private(set) var waitingForNetwork = false
    private(set) var healthLabel = "arrêtée"
    private(set) var lastRttMs: Double?
    private(set) var misses = 0
    private(set) var lastEvent = ""
    /// Le même événement, traduit, pour le menu (lot 2bis) ; `lastEvent` reste le texte du journal.
    private(set) var lastEventShown = ""
    private(set) var logURL: URL?

    /// Dernier retour automatique refusé vers une interface mieux classée (D7 du 08/12) : l'Aperçu
    /// dit pourquoi elle est boudée. Effacé dès qu'un retour aboutit, qu'une panne survient, que le
    /// mode change ou que la surveillance s'arrête.
    private(set) var refusedReturn: RefusedReturn?

    /// Le tunnel s'est replié seul sur une connexion de secours et n'en est pas encore revenu :
    /// l'Aperçu et le menu disent que le retour se fera seul en une à deux minutes, ou à la main
    /// (demande du 12/12). Effacé au retour réussi vers une connexion qui n'est pas au forfait, au
    /// choix manuel, au changement de mode et à l'arrêt. Limite : un repli fait par l'extension app fermée (relais) ne le pose pas.
    private(set) var backup: Backup?

    struct Backup: Equatable {
        /// Interface de secours qui porte le tunnel depuis le repli.
        var carrier: UInt32
        var since: Date
    }

    struct RefusedReturn: Equatable {
        var target: UInt32
        var at: Date
    }

    private var monitor: TunnelMonitor?
    private var task: Task<Void, Never>?
    /// Prévient quand les interfaces du système changent (T3 du 02/12) : si celle qui porte le
    /// tunnel a disparu, la surveillance replie sans attendre trois échos perdus.
    private var pathWatcher: NWPathMonitor?
    private var returner: ReturnAdapter?
    /// Nom de la porteuse du tunnel sain (journal de sa disparition, v34).
    @ObservationIgnored private var carrierName: (index: UInt32, name: String)?
    /// Interfaces, pour dire à la disparition de la porteuse vers quoi le repli peut aller.
    @ObservationIgnored private var lister: InterfaceLister?
    /// Heure du dernier retour (ou apparition) d'interface en état dégradé : le journal dit, au
    /// rétablissement, combien de temps la reprise a pris depuis.
    private var interfaceBackAt: Date?
    /// Dernier battement envoyé à l'extension (relais app fermée, cadrage du 06/12). Horloge qui
    /// compte la veille : au réveil du Mac, le premier tic bat tout de suite.
    private var lastBeat: ContinuousClock.Instant?
    /// Panne récente rapportée par le relais avant que la surveillance ait démarré (au lancement de
    /// l'app, le premier battement précède le démarrage) : remise à la règle de retour dès qu'elle existe.
    private var pendingRelayOutage: Date?
    /// Au-delà, une panne vue par l'extension ne dit plus rien du lien d'aujourd'hui.
    static let relayOutageMemory: TimeInterval = 600
    /// Appelé pour chaque événement que l'extension a produit pendant un silence de l'app.
    @ObservationIgnored var onRelayEvent: ((AppEvent) -> Void)?
    /// Mesures du score (tours sans perte par interface), fournies par l'app avant le démarrage.
    @ObservationIgnored var cleanRounds: (UInt32) -> Int = { _ in 0 }
    /// Délai avant le prochain tour de mesure du score, pour estimer le retour.
    @ObservationIgnored var nextRoundIn: () -> TimeInterval? = { nil }
    /// L'interface est-elle au forfait ? Un retour vers une connexion au forfait (mieux classée dans
    /// l'ordre, essai du 15/12 : routeur → partage de l'iPhone) laisse le tunnel EN SECOURS.
    @ObservationIgnored var isMetered: (UInt32) -> Bool = { _ in false }

    /// L'utilisateur vient de choisir lui-même l'interface du tunnel : le retour automatique est
    /// suspendu jusqu'à la prochaine panne ou au changement de mode (cadrage du 02/12, T3).
    func noteManualChoice() {
        returner?.manualChoice()
        backup = nil
    }

    /// Retour express (cadrage du 12/12) : la question du retour, posée tout de suite. Rend l'issue
    /// de la bascule, ou `nil` si aucun retour n'a été tenté.
    func considerReturnNow() async -> SwitchOutcome? {
        await monitor?.considerReturnNow()
    }

    /// Interface vers laquelle le retour automatique ramènera le tunnel, et dans combien de temps
    /// environ ; `nil` hors mode Automatique, suspendu, ou rien de mieux classé n'est là. `express` :
    /// un retour express est en cours, ses tours sont mesurés en rafale et la question posée après
    /// chacun (essai : « 3 min » annoncées, retour en 1 min 30).
    func expectedReturn(carrier: UInt32, express: Bool = false) -> (target: UInt32, seconds: TimeInterval)? {
        guard mode == .follow else { return nil }
        if express { return returner?.expectedReturn(carrier: carrier, expressRounds: ExpressReturn.rounds) }
        // + la question n'est posée qu'un tour sain sur cinq (toutes les 10 s) : 5 s en moyenne.
        return returner?.expectedReturn(carrier: carrier).map { ($0.target, $0.seconds + 5) }
    }

    /// Interfaces dont le portail captif est à passer. Suivi par le menu.
    private(set) var portalBlocked: [UInt32] = []

    /// Wi-Fi apparu pendant que le tunnel est au forfait : son portail est-il à passer ? Testé par
    /// l'interface ; s'il l'est, la surveillance le reteste toutes les 3 s et dit quand il est passé.
    func portalBlocks(_ interface: UInt32) async -> Bool {
        await monitor?.suspectPortal(interface) ?? false
    }

    static let csvHeader = "ts_utc,epoch_ms,event,consecutive,if_index,verify_ms,outcome,detail"

    func start(tunnel: TunnelController, lister: InterfaceLister, journal: Journal) {
        guard !isRunning else { return }
        guard let (guardian, facts) = GuardedSwitch.makeGuard(tunnel: tunnel, journal: journal) else {
            journal.log("surveillance : configuration illisible, non démarrée")
            return
        }
        let echo = DarwinEchoProbe()
        let monitor = TunnelMonitor(
            echo: echo,
            tunnelHost: facts.tunnelHost,
            rebinder: TunnelRebindAdapter(tunnel: tunnel),
            verifier: TunnelEchoVerifier(echo: echo, tunnelHost: facts.tunnelHost, traffic: DarwinInterfaceCounters()),
            switcher: GuardSwitchAdapter(guardian: guardian, endpoint: facts.endpoint),
            interfaces: SpikeMonitorInterfaces(tunnel: tunnel, lister: lister,
                                               order: { [weak self] in self?.fallbackOrder ?? .standard }),
            mode: mode
        )
        monitor.onEvent = { [weak self] event in self?.record(event, journal: journal) }
        monitor.onEcho = { [weak self] rtt in self?.onEcho?(rtt) }
        monitor.excuser = RouteChangeExcuser(tunnel: tunnel)
        monitor.portalChecker = BoundPortalProbe(lister: lister, journal: journal)
        let returner = ReturnAdapter(lister: lister, order: { [weak self] in self?.fallbackOrder ?? .standard },
                                     cleanRounds: { [weak self] in self?.cleanRounds($0) ?? 0 },
                                     nextRoundIn: { [weak self] in self?.nextRoundIn() }, journal: journal)
        self.lister = lister
        monitor.returner = returner
        self.returner = returner
        if let outage = pendingRelayOutage, Date().timeIntervalSince(outage) <= Self.relayOutageMemory {
            returner.outageHappened(at: outage)
        }
        pendingRelayOutage = nil
        self.monitor = monitor

        let stamp = ISO8601DateFormatter.fileStamp.string(from: Date())
        let url = SwitchProtocolRunner.outputDirectory.appendingPathComponent("monitor-\(stamp).csv")
        try? (Self.csvHeader + "\n").write(to: url, atomically: true, encoding: .utf8)
        logURL = url

        isRunning = true
        lastEchoAt = Date()
        health = .healthy
        healthLabel = "saine"
        journal.log("surveillance : démarrée · sonde \(facts.tunnelHost) toutes les 2 s · mode \(mode.rawValue) · \(url.lastPathComponent)")
        append(event: "start", detail: "mode=\(mode.rawValue) host=\(facts.tunnelHost)")

        task = Task { [weak self] in
            while !Task.isCancelled {
                let started = ContinuousClock.now
                // Nom de la porteuse d'un tunnel sain : à la panne, elle n'est plus dans la liste.
                if monitor.health == .healthy, let carrier = tunnel.lastStatus?.boundIfIndex,
                   let info = lister.infos.first(where: { $0.index == carrier }) {
                    self?.carrierName = (carrier, info.displayName)
                }
                await monitor.step()
                self?.refresh(from: monitor)
                // Intervalle compté d'un départ de sonde au suivant (sinon 3,5 s par écho perdu).
                await monitor.sleepUntilNextStep(startedAt: started)
            }
        }

        let watcher = NWPathMonitor()
        watcher.pathUpdateHandler = { [weak self] _ in
            Task { @MainActor [weak self] in await self?.interfacesChanged() }
        }
        watcher.start(queue: .global(qos: .utility))
        pathWatcher = watcher
    }

    /// Les interfaces viennent de changer. Deux contrôles : tout de suite, puis 700 ms plus tard,
    /// l'adresse d'une interface coupée pouvant survivre un instant à l'annonce du changement.
    /// Sans effet tant que le porteur du tunnel est utilisable (voir `TunnelMonitor.carrierLost`).
    private func interfacesChanged() async {
        for delay in [Duration.zero, .milliseconds(700)] {
            if delay > .zero { try? await Task.sleep(for: delay) }
            guard let monitor else { return }
            await monitor.carrierLost()
            refresh(from: monitor)
        }
    }

    /// Un battement toutes les 10 s, appelé par le tic de l'app tant que le tunnel est en service :
    /// les réglages dont l'extension aurait besoin, et en retour ce qu'elle a fait pendant le dernier
    /// silence. Il dit « l'app vit », pas « la surveillance tourne » : surveillance coupée à la main
    /// (banc), l'extension ne doit pas agir à la place de quelqu'un qui a choisi de ne pas agir.
    /// Une extension plus ancienne ne connaît pas la commande : ignoré.
    func beat(tunnel: TunnelController, lister: InterfaceLister, journal: Journal) async {
        let now = ContinuousClock.now
        if let lastBeat, now - lastBeat < RelayPolicy.heartbeatEvery { return }
        lastBeat = now
        let settings = RelaySettings(mode: mode, order: fallbackOrder, mobile: lister.mobileSubnets)
        guard let reply = (try? await tunnel.send(.heartbeat(settings)))?.reply, reply.ok else { return }
        let past = reply.relayEvents ?? []
        if reply.relayInCharge == true {
            journal.log("relais : l'extension surveillait le tunnel pendant le silence de l'app ; l'app reprend la main")
        }
        if let dropped = reply.relayDropped, dropped > 0 {
            journal.log("relais : \(dropped) événement(s) plus ancien(s) perdu(s), mémoire de l'extension pleine")
        }
        let clock = DateFormatter()
        clock.dateFormat = "dd/MM HH:mm:ss"
        for event in past {
            journal.log("relais (\(clock.string(from: event.date))) : \(event.text)")
            onRelayEvent?(event)
        }
        // D2 du 08/12 : l'app relancée ne savait pas qu'une panne venait d'avoir lieu. La plus
        // récente, si elle a moins de 10 minutes, est signalée à la règle de retour comme si l'app
        // l'avait vue.
        if let outage = past.filter({ $0.nature == .outage }).map(\.date).max(),
           Date().timeIntervalSince(outage) <= Self.relayOutageMemory {
            journal.log("relais : panne de \(clock.string(from: outage)) signalée à la règle de retour")
            if let returner { returner.outageHappened(at: outage) } else { pendingRelayOutage = outage }
        }
    }

    func stop(journal: Journal? = nil) {
        guard isRunning else { return }
        task?.cancel()
        task = nil
        pathWatcher?.cancel()
        pathWatcher = nil
        returner = nil
        monitor = nil
        waitingForNetwork = false
        portalBlocked = []
        refusedReturn = nil
        backup = nil
        isRunning = false
        lastEchoAt = nil
        health = nil
        healthLabel = "arrêtée"
        append(event: "stop", detail: "")
        journal?.log("surveillance : arrêtée")
    }

    /// Exécute `body` sonde en pause (bascule gardée en cours).
    func whilePaused<T>(_ body: () async -> T) async -> T {
        guard let monitor else { return await body() }
        return await monitor.paused(body)
    }

    // MARK: - Privé

    private func refresh(from monitor: TunnelMonitor) {
        lastRttMs = monitor.lastRttMs
        misses = monitor.consecutiveMisses
        if monitor.consecutiveMisses == 0, monitor.health == .healthy { lastEchoAt = Date() }
        health = monitor.health
        notePortals()
        if waitingForNetwork != monitor.waitingForNetwork { waitingForNetwork = monitor.waitingForNetwork }
        switch monitor.health {
        case .healthy: healthLabel = "saine"
        case .suspect(let n): healthLabel = "suspecte (\(n) échec\(n > 1 ? "s" : ""))"
        case .recovering: healthLabel = "réaction en cours"
        case .degraded: healthLabel = monitor.waitingForNetwork ? "en attente (aucune connexion)" : "TUNNEL DÉGRADÉ"
        }
    }

    private func notePortals() {
        let blocked = monitor?.portalBlocked ?? []
        if portalBlocked != blocked { portalBlocked = blocked }
    }

    /// Appelé à chaque événement de la surveillance, pour le journal des événements typés (étape 4).
    @ObservationIgnored var onMonitorEvent: ((MonitorEvent) -> Void)?
    /// Appelé à chaque écho par le tunnel (RTT, ou `nil` s'il est perdu), pour les statistiques.
    @ObservationIgnored var onEcho: ((Double?) -> Void)?

    private func record(_ event: MonitorEvent, journal: Journal) {
        notePortals()
        onMonitorEvent?(event)
        // Deux textes : `text` pour le journal, en français (I4), et `shown`, traduit, que le menu
        // affiche tant que le tunnel est dégradé (lot 2bis). Les raisons et résultats techniques
        // (`reason`, `outcome`) viennent de l'extension et restent tels quels.
        let text: String
        let shown: String
        switch event {
        case .miss(let n):
            append(event: "miss", consecutive: n, detail: "")
            return   // pas de ligne de journal par écho perdu
        case .down(let n):
            refusedReturn = nil
            interfaceBackAt = nil
            text = "PANNE détectée après \(n) échos perdus"
            shown = String(localized: "PANNE détectée après \(n) échos perdus")
            append(event: "down", consecutive: n, detail: "")
        case .rebound(let ok, let ms, let reason):
            text = ok ? "relance sur un nouveau port : trafic revenu en \(String(format: "%.0f", ms ?? 0)) ms" : "relance sur un nouveau port sans effet : \(reason)"
            shown = ok ? String(localized: "relance sur un nouveau port : trafic revenu en \(Int((ms ?? 0).rounded())) ms")
                : String(localized: "relance sur un nouveau port sans effet : \(reason)")
            append(event: ok ? "rebind_ok" : "rebind_failed", verifyMs: ms, detail: reason)
        case .switched(let target, let outcome):
            if outcome == .committed { backup = Backup(carrier: target, since: Date()) }
            text = "bascule de repli vers l'interface \(target) : \(outcome.rawValue)"
            shown = String(localized: "bascule de repli vers l'interface \(target) : \(outcome.rawValue)")
            append(event: "switch", ifIndex: target, outcome: outcome.rawValue, detail: "")
        case .degraded(let reason):
            text = "TUNNEL DÉGRADÉ : \(reason)"
            // Seule interface de repli derrière un portail : ce qu'il y a à faire.
            shown = portalBlocked.isEmpty ? String(localized: "TUNNEL DÉGRADÉ : \(reason)") : Self.portalHint
            append(event: "degraded", detail: reason)
        case .recovered(let how, _):
            let since = interfaceBackAt.map { String(format: " · %.1f s après le retour de l'interface", Date().timeIntervalSince($0)) } ?? ""
            interfaceBackAt = nil
            text = "tunnel rétabli (\(how))\(since)"
            shown = String(localized: "tunnel rétabli (\(how))")
            append(event: "recovered", detail: how)
        case .excused(let reason):
            text = "écho perdu non compté : \(reason)"
            shown = String(localized: "écho perdu non compté : \(reason)")
            append(event: "excused", detail: reason)
        case .carrierLost(let interface):
            refusedReturn = nil
            // « Wi-Fi perdu (interface 5) · aucune autre connexion » ou « · repli vers « iPhone » ».
            let name = carrierName.flatMap { $0.index == interface ? $0.name : nil } ?? "interface"
            let others = (lister?.infos).map { infos in
                fallbackOrder.candidates(infos, excluding: interface).compactMap { index in
                    infos.first { $0.index == index }?.displayName
                }
            } ?? []
            if others.isEmpty {
                text = "\(name) perdu (interface \(interface)) · aucune autre connexion"
                shown = String(localized: "\(name) perdu (interface \(interface)) · aucune autre connexion")
            } else {
                let list = others.map { "« \($0) »" }.joined(separator: ", ")
                text = "\(name) perdu (interface \(interface)) · repli vers \(list)"
                shown = String(localized: "\(name) perdu (interface \(interface)) · repli vers \(list)")
            }
            append(event: "carrier_lost", ifIndex: interface, detail: "")
        case .interfaceBack(let interface, let appeared):
            interfaceBackAt = Date()
            text = "interface \(interface) \(appeared ? "apparue" : "revenue") · sonde immédiate"
            shown = appeared ? String(localized: "interface \(interface) apparue · sonde immédiate")
                : String(localized: "interface \(interface) revenue · sonde immédiate")
            append(event: "interface_back", ifIndex: interface, detail: appeared ? "appeared" : "back")
        case .waiting(let reason):
            text = "en attente · \(reason)"
            shown = Self.noNetworkHint
            append(event: "waiting", detail: reason)
        case .portal(let interface, let passed):
            // Le portail explique le retour refusé : le menu parle du portail, puis plus de rien.
            if refusedReturn?.target == interface { refusedReturn = nil }
            text = passed ? "portail de l'interface \(interface) passé"
                : "portail à passer sur l'interface \(interface) (la fenêtre de macOS s'ouvre d'elle-même) · "
                    + "plus de pré-vol vers elle, test toutes les \(Int(CaptivePortalWatch.recheck)) s"
            shown = passed ? String(localized: "portail de l'interface \(interface) passé") : Self.portalHint
            append(event: passed ? "portal_passed" : "portal", ifIndex: interface, detail: "")
        case .returned(let target, let outcome):
            refusedReturn = outcome == .committed ? nil : RefusedReturn(target: target, at: Date())
            if outcome == .committed {
                backup = isMetered(target) ? Backup(carrier: target, since: backup?.since ?? Date()) : nil
            }
            text = "retour automatique vers l'interface \(target) : \(outcome.rawValue)"
            shown = String(localized: "retour automatique vers l'interface \(target) : \(outcome.rawValue)")
            append(event: "return", ifIndex: target, outcome: outcome.rawValue, detail: "")
        }
        lastEvent = text
        lastEventShown = shown
        journal.log("surveillance : \(text)")
    }

    static var noNetworkHint: String { String(localized: "Pas de connexion") }

    static var portalHint: String { String(localized: "Passe le portail de ce réseau (la fenêtre de macOS s'ouvre d'elle-même)") }

    private func append(event: String, consecutive: Int? = nil, ifIndex: UInt32? = nil,
                        verifyMs: Double? = nil, outcome: String = "", detail: String) {
        guard let url = logURL else { return }
        let now = Date()
        var escaped = detail
        if detail.contains(",") || detail.contains("\"") {
            let doubled = detail.replacingOccurrences(of: "\"", with: "\"\"")
            escaped = "\"" + doubled + "\""
        }
        let consecutiveField: String = consecutive.map { String($0) } ?? ""
        let ifIndexField: String = ifIndex.map { String($0) } ?? ""
        let verifyField: String = verifyMs.map { String(format: "%.1f", $0) } ?? ""
        let fields: [String] = [
            ISO8601DateFormatter.journal.string(from: now),
            String(Int64(now.timeIntervalSince1970 * 1000)),
            event,
            consecutiveField,
            ifIndexField,
            verifyField,
            outcome,
            escaped,
        ]
        if let handle = try? FileHandle(forWritingTo: url) {
            defer { try? handle.close() }
            _ = try? handle.seekToEnd()
            try? handle.write(contentsOf: Data((fields.joined(separator: ",") + "\n").utf8))
        }
    }
}
