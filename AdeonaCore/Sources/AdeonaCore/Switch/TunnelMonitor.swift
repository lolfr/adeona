// SPDX-License-Identifier: AGPL-3.0-or-later
// Adeona — surveillance continue du tunnel (CDC §7.2, cadrage du 30/11, T1-T6) :
// un écho par le tunnel toutes les 2 s ; 3 échecs consécutifs = tunnel en panne ; réaction par
// paliers : relance sur un nouveau port local → bascule gardée (mode Suivi seulement, ordre
// Ethernet, Wi-Fi, iPhone) → état dégradé, la sonde s'espaçant jusqu'à 60 s.
// Depuis le 02/12 : si l'interface porteuse a disparu, la relance est sautée (T2) et la réaction
// peut partir sans attendre les échos, sur signal de l'app (`carrierLost`, T3). En mode Suivi, un
// tunnel sain retourne vers une interface mieux classée redevenue fiable (`ReturnPolicy`).
// Depuis le 08/12 (défaut D1) : l'état dégradé n'est plus une impasse. En mode Suivi, dès qu'une
// interface de repli apparaît ou change, la bascule gardée est retentée ; à liste inchangée, elle
// l'est au rythme lent de la sonde (60 s).
// Mode Avion coupé puis rallumé, iPhone en USB : l'interface porteuse disparue qui
// REVIENT, ou une interface de repli qui apparaît, réveille la sonde tout de suite, puis 2 s et 5 s
// après (une interface USB peut apparaître avant d'être utilisable). Avant, rien ne regardait le
// retour du porteur : le tunnel a attendu la sonde espacée, une minute après la fin du mode Avion.
// Portail captif : un pré-vol refusé vers une interface qui
// peut avoir un portail fait tester celui-ci PAR cette interface (`PortalChecking`). Portail
// constaté : l'interface sort du repli (plus de pré-vols à chaque tour, il y en avait eu 12 en une
// minute), il est retesté toutes les 3 s, et la bascule part dès qu'il est passé.
// Porteuse disparue et AUCUNE connexion
// ailleurs (pas d'autre interface utilisable, pas de portail en cours, porteuse pas revenue), ce
// n'est pas une panne du tunnel : « en attente » (`waitingForNetwork`), pas d'alerte. macOS ne
// distingue pas un Wi-Fi coupé à la main d'un réseau perdu (relevé : la radio reste
// allumée, seul le lien tombe) ; la règle ne regarde donc que le réseau disponible. Une connexion
// qui apparaît sans que le tunnel y passe en `networkGrace` s, ou un portail : retour au dégradé.
//
// Né du trou noir mesuré le 30/11 : 6 min sans rien recevoir sur le lien mobile, sans aucune
// erreur locale ; le hub n'envoie pas de keepalive, seule une sonde active le voit.

import Foundation

public enum MonitorMode: String, Sendable, CaseIterable {
    /// L'utilisateur choisit l'interface : relance sur place seulement, la panne est signalée.
    case manual
    /// Le tunnel suit la meilleure interface : relance, puis bascule gardée automatique.
    case follow
    /// Interface imposée : relance sur place seulement.
    case locked
}

public enum MonitorHealth: Sendable, Equatable {
    case healthy
    /// Des échos perdus, sous le seuil de panne.
    case suspect(misses: Int)
    /// Réaction en cours (relance, bascule).
    case recovering
    /// Ni la relance ni la bascule n'ont rendu le tunnel ; la sonde continue en s'espaçant.
    case degraded
}

public enum MonitorEvent: Sendable, Equatable {
    /// Écho perdu ; `consecutive` = nombre d'échecs d'affilée.
    case miss(consecutive: Int)
    /// Seuil atteint : le tunnel est déclaré en panne.
    case down(misses: Int)
    /// Relance sur un nouveau port : réussie (délai de vérification) ou non (raison).
    case rebound(ok: Bool, verifyMs: Double?, reason: String)
    /// Bascule gardée tentée vers une interface de repli.
    case switched(to: UInt32, outcome: SwitchOutcome)
    case degraded(reason: String)
    /// Le tunnel répond de nouveau ; `by` dit comment (relance, bascule, sonde). `interface` :
    /// l'interface de repli quand c'est une bascule, pour que le texte montré à l'utilisateur soit
    /// fabriqué là où son nom est connu (défaut D5 du 08/12 : « bascule vers l'interface 16 »).
    case recovered(by: String, interface: UInt32? = nil)
    /// Écho perdu NON compté : une cause connue et passagère l'explique (routes du tunnel changées
    /// à l'instant, CDC §7.4).
    case excused(reason: String)
    /// L'interface qui porte le tunnel n'est plus utilisable (Wi-Fi coupé, câble retiré) : la
    /// relance sur un nouveau port est sautée, elle ne peut pas aboutir (essai de terrain du 02/12).
    case carrierLost(interface: UInt32)
    /// Retour automatique tenté vers une interface mieux classée redevenue fiable (mode Suivi).
    case returned(to: UInt32, outcome: SwitchOutcome)
    /// État dégradé : l'interface porteuse disparue est revenue (`appeared` faux), ou une interface
    /// de repli est apparue (`appeared` vrai). La sonde repart tout de suite, en rafale courte.
    case interfaceBack(interface: UInt32, appeared: Bool)
    /// Portail captif d'une interface de repli : constaté (`passed` faux, l'interface est écartée
    /// du repli) ou passé (`passed` vrai, la bascule est retentée tout de suite si le tunnel est en
    /// panne ; sinon le retour vers elle est à l'appelant).
    case portal(interface: UInt32, passed: Bool)
    /// En panne, mais faute de toute connexion (porteuse disparue, rien d'autre) : pas d'alerte.
    /// La sonde continue comme en état dégradé ; un `degraded` suit si une connexion apparaît sans
    /// que le tunnel y passe.
    case waiting(reason: String)
}

/// Portail captif d'une interface. Optionnel : sans lui, rien ne change.
@MainActor
public protocol PortalChecking: Sendable {
    /// L'interface peut-elle avoir un portail (un Wi-Fi) ?
    func mayHavePortal(_ interface: UInt32) async -> Bool
    /// Test du portail PAR cette interface, hors du tunnel (comme la fenêtre de macOS).
    func check(_ interface: UInt32) async -> PortalVerdict
}

@MainActor
public protocol TunnelReturning: Sendable {
    /// Interface vers laquelle ramener le tunnel maintenant, ou `nil` (voir `ReturnPolicy`).
    /// `blocked` : interfaces dont le portail captif est en test ou à passer, jamais choisies.
    func returnTarget(carrier: UInt32, blocked: Set<UInt32>) async -> UInt32?
    /// Une panne vient d'être constatée.
    func outageHappened()
    /// Un retour vient d'être tenté vers `target`.
    func returnAttempted(to target: UInt32, committed: Bool)
    /// Portail captif d'une interface : constaté (`passed` faux) ou passé.
    func portalSeen(_ interface: UInt32, passed: Bool)
}

@MainActor
public protocol MissExcusing: Sendable {
    /// Appelé à chaque écho perdu, avant de le compter. Rend la raison de l'ignorer, sinon `nil`.
    /// Né du banc du 30/11 : réappliquer les réglages réseau du tunnel (retrait ou annonce des
    /// routes du split) fait manquer un écho dans la seconde qui suit ; avec le mode automatique,
    /// trois de ces échos d'affilée déclencheraient une relance, voire une bascule, pour rien.
    /// L'excuse doit être bornée dans le temps par celui qui la donne : un tunnel réellement en
    /// panne ne doit pas rester excusé.
    func excuseForMiss() async -> String?
}

@MainActor
public protocol TunnelRebinding: Sendable {
    /// Recrée les sockets du tunnel sur un nouveau port local. `nil` = fait, sinon l'erreur.
    func rebind() async -> String?
}

@MainActor
public protocol TunnelSwitching: Sendable {
    /// Bascule gardée (SwitchGuard) de `previous` vers `target`.
    func switchTo(target: UInt32, from previous: UInt32) async -> SwitchOutcome
}

@MainActor
public protocol MonitorInterfaces: Sendable {
    /// Interface qui porte le tunnel (0 = non épinglé).
    func currentInterface() async -> UInt32
    /// Interfaces de repli, dans l'ordre de préférence, sans `current`.
    func fallbackCandidates(excluding current: UInt32) async -> [UInt32]
    /// L'interface existe, est active et porte une adresse : elle peut encore porter le tunnel.
    func isUsable(_ interface: UInt32) async -> Bool
}

public struct MonitorConfig: Sendable, Equatable {
    public var interval: Duration
    public var failureThreshold: Int
    public var probeTimeout: Duration
    public var verifyBudget: Duration
    /// Délais successifs entre deux sondes en état dégradé (le dernier se répète).
    public var degradedBackoff: [Duration]
    /// Rafale après le retour ou l'apparition d'une interface en état dégradé : écarts entre les
    /// sondes qui suivent la sonde immédiate (2 s puis 3 s : sondes à 0, 2 et 5 s).
    public var wakeBurst: [Duration]

    /// Valeurs tranchées le 30/11 (T1 : 2 s × 3 ; T5 : 2 s sur toutes les interfaces).
    public static let standard = MonitorConfig(
        interval: .seconds(2),
        failureThreshold: 3,
        probeTimeout: .milliseconds(1500),
        verifyBudget: .seconds(2),
        degradedBackoff: [.seconds(2), .seconds(4), .seconds(8), .seconds(16), .seconds(32), .seconds(60)],
        wakeBurst: [.seconds(2), .seconds(3)]
    )

    public init(interval: Duration, failureThreshold: Int, probeTimeout: Duration, verifyBudget: Duration, degradedBackoff: [Duration],
                wakeBurst: [Duration] = [.seconds(2), .seconds(3)]) {
        self.interval = interval
        self.failureThreshold = failureThreshold
        self.probeTimeout = probeTimeout
        self.verifyBudget = verifyBudget
        self.degradedBackoff = degradedBackoff
        self.wakeBurst = wakeBurst
    }
}

@MainActor
public final class TunnelMonitor {
    public private(set) var health: MonitorHealth = .healthy
    public private(set) var lastRttMs: Double?
    public private(set) var consecutiveMisses = 0
    public private(set) var isPaused = false
    public var mode: MonitorMode
    /// Appelé à chaque événement (journal, CSV, UI).
    public var onEvent: (MonitorEvent) -> Void = { _ in }
    /// Appelé à chaque écho envoyé par le tunnel : son RTT, ou `nil` s'il est perdu. Pour les
    /// statistiques (cadrage du 06/12) : la mesure brute, qu'elle soit ensuite excusée ou non.
    public var onEcho: (Double?) -> Void = { _ in }
    /// Optionnel : peut excuser un écho perdu (voir `MissExcusing`).
    public var excuser: MissExcusing?
    /// Optionnel : retour automatique vers l'interface préférée, en mode Suivi (voir `TunnelReturning`).
    public var returner: TunnelReturning?
    /// La question du retour est posée un tour sain sur `returnCheckEvery` (10 s) : elle coûte une
    /// lecture du statut de l'extension.
    static let returnCheckEvery = 5
    private var healthySteps = 0

    private let echo: EchoProbing
    private let tunnelHost: String
    private let rebinder: TunnelRebinding
    private let verifier: TunnelVerifying
    private let switcher: TunnelSwitching
    private let interfaces: MonitorInterfaces
    private let config: MonitorConfig
    private var degradedStep = 0
    /// Interfaces de repli essayées sans succès lors de la dernière tentative ; `nil` hors mode
    /// Suivi. Sert à ne pas rejouer à chaque tour les mêmes bascules refusées.
    private var triedFallbacks: [UInt32]?
    /// Réveil : une sonde est demandée tout de suite, la boucle ne dort pas.
    private var wakeRequested = false
    /// Écarts restants de la rafale en cours, après la sonde immédiate ; vide hors rafale.
    private var burst: [Duration] = []
    /// Anti-tempête : une nouvelle rafale n'est permise qu'après une sonde ordinaire. Une interface
    /// qui clignote ne fait donc pas plus d'une rafale par pas de la sonde dégradée.
    private var burstArmed = true
    /// Le porteur a été vu inutilisable : son retour est un signal.
    private var carrierMissing = false
    /// Sommeil en cours de la boucle, que le réveil interrompt.
    private var sleeper: Task<Void, Never>?
    /// Optionnel : test du portail captif d'une interface de repli (voir `PortalChecking`).
    public var portalChecker: PortalChecking?
    /// Horloge des portails (remplacée dans les tests).
    public var now: () -> Date = { Date() }
    public private(set) var portals = CaptivePortalWatch()
    /// Test de portail lancé d'un tunnel sain, sans retenir la sonde.
    private(set) var portalTask: Task<Void, Never>?
    /// En panne faute de toute connexion : ce n'est pas le tunnel, pas d'alerte (v34).
    public private(set) var waitingForNetwork = false
    /// En attente, une connexion est là sans que le tunnel y passe : au-delà de ce délai, dégradé
    /// (regardé à chaque tour de la sonde dégradée : 2, 4, 8, 16 s… donc entre 20 et 30 s).
    public static let networkGrace: TimeInterval = 20
    private var networkSince: Date?

    public init(
        echo: EchoProbing,
        tunnelHost: String,
        rebinder: TunnelRebinding,
        verifier: TunnelVerifying,
        switcher: TunnelSwitching,
        interfaces: MonitorInterfaces,
        mode: MonitorMode = .manual,
        config: MonitorConfig = .standard
    ) {
        self.echo = echo
        self.tunnelHost = tunnelHost
        self.rebinder = rebinder
        self.verifier = verifier
        self.switcher = switcher
        self.interfaces = interfaces
        self.mode = mode
        self.config = config
    }

    /// Délai avant le prochain tour : l'intervalle normal, ou l'espacement en état dégradé.
    public var nextDelay: Duration {
        guard health == .degraded else { return config.interval }
        if wakeRequested { return .zero }
        if let gap = burst.first { return gap }
        let steps = config.degradedBackoff
        let delay = steps.isEmpty ? config.interval : steps[min(degradedStep, steps.count - 1)]
        // Portail à passer : il est retesté à son rythme, pas à celui de la sonde espacée.
        return portals.excluded.isEmpty ? delay : min(delay, .seconds(CaptivePortalWatch.recheck))
    }

    /// Boucle de surveillance, jusqu'à annulation de la tâche.
    public func run() async {
        while !Task.isCancelled {
            let started = ContinuousClock.now
            await step()
            await sleepUntilNextStep(startedAt: started)
        }
    }

    /// Attend le prochain tour en comptant l'intervalle d'un départ de sonde au suivant. Un écho
    /// perdu consomme son délai d'expiration (1,5 s) : dormir ensuite l'intervalle entier ferait
    /// des tours de 3,5 s et une détection en 11 s au lieu de 6 (mesuré au banc du 30/11).
    /// Un réveil (`interfaceBack`) interrompt ce sommeil.
    public func sleepUntilNextStep(startedAt started: ContinuousClock.Instant) async {
        let remaining = Self.remainingDelay(nextDelay, elapsed: ContinuousClock.now - started)
        guard remaining > .zero else { return }
        let nap = Task { _ = try? await Task.sleep(for: remaining) }
        sleeper = nap
        await withTaskCancellationHandler { await nap.value } onCancel: { nap.cancel() }
        sleeper = nil
    }

    static func remainingDelay(_ delay: Duration, elapsed: Duration) -> Duration {
        max(.zero, delay - elapsed)
    }

    /// Exécute `body` sonde en pause (bascule gardée en cours, protocole) ; les échecs comptés
    /// avant sont oubliés au retour, l'interface ayant pu changer.
    public func paused<T>(_ body: () async -> T) async -> T {
        isPaused = true
        let result = await body()
        isPaused = false
        consecutiveMisses = 0
        if case .suspect = health { health = .healthy }
        return result
    }

    /// Un tour : une sonde, et la réaction si le seuil de panne est atteint.
    public func step() async {
        guard !isPaused else { return }
        if portalChecker != nil, !portals.excluded.isEmpty {
            if health == .degraded {
                await checkPortals()
                if health == .healthy { return }
            } else if portalTask == nil {
                portalTask = Task { [weak self] in
                    await self?.checkPortals()
                    self?.portalTask = nil
                }
            }
        }
        // Sonde d'une rafale de réveil : elle ne fait pas avancer l'espacement de la sonde dégradée.
        let burstProbe: Bool
        if wakeRequested {
            wakeRequested = false
            burstProbe = true
        } else if health == .degraded, !burst.isEmpty {
            burst.removeFirst()
            burstProbe = true
        } else {
            burstProbe = false
        }
        let reply = await echo.echo(to: tunnelHost, interfaceIndex: nil, timeout: config.probeTimeout)
        onEcho(reply)
        // Une réaction a pu démarrer pendant l'attente de l'écho (`carrierLost`) : elle décide seule
        // de l'état, cet écho-là ne compte ni pour ni contre.
        guard health != .recovering else { return }
        if let rtt = reply {
            lastRttMs = rtt
            let wasDown = health == .degraded || consecutiveMisses > 0
            if health == .degraded { onEvent(.recovered(by: burstProbe ? "sonde après le retour de l'interface" : "sonde")) }
            if wasDown { consecutiveMisses = 0 }
            health = .healthy
            degradedStep = 0
            waitingForNetwork = false
            networkSince = nil
            endBurst()
            // Retour vers l'interface préférée : seulement d'un tunnel déjà sain au tour précédent.
            healthySteps = wasDown ? 0 : healthySteps + 1
            if healthySteps >= Self.returnCheckEvery {
                healthySteps = 0
                await considerReturn()
            }
            return
        }
        healthySteps = 0
        if let reason = await excuser?.excuseForMiss() {
            onEvent(.excused(reason: reason))
            return
        }
        consecutiveMisses += 1
        onEvent(.miss(consecutive: consecutiveMisses))
        if health == .degraded {
            if !burstProbe {
                degradedStep = min(degradedStep + 1, max(config.degradedBackoff.count - 1, 0))
                burstArmed = true
            }
            await retryFallback()
            await watchNetwork()
            return
        }
        guard consecutiveMisses >= config.failureThreshold else {
            health = .suspect(misses: consecutiveMisses)
            return
        }
        onEvent(.down(misses: consecutiveMisses))
        await react()
    }

    /// À appeler quand la liste des interfaces vient de changer (essai de terrain du 02/12, T3) :
    /// si celle qui porte le tunnel n'est plus utilisable, la réaction part tout de suite, sans
    /// attendre trois échos perdus (6 s). Sans effet si le porteur est toujours là, si le tunnel
    /// n'est pas épinglé, ou si une réaction est déjà en cours ou a déjà échoué.
    public func carrierLost() async {
        // Déjà dégradé : ce changement d'interfaces est peut-être le repli qui manquait, ou le
        // retour du porteur (réveil de la sonde).
        if health == .degraded {
            let known = triedFallbacks ?? []
            await retryFallback()
            await wakeIfInterfaceBack(known: known)
            return
        }
        guard canReactToCarrierLoss else { return }
        let current = await interfaces.currentInterface()
        guard current != 0, !(await interfaces.isUsable(current)) else { return }
        // L'état a pu changer pendant ces deux questions.
        guard canReactToCarrierLoss else { return }
        await react()
    }

    /// État dégradé : si le porteur disparu est revenu, ou si une interface de repli est apparue
    /// (mode Suivi ; `known` = la liste d'avant ce changement), sonde tout de suite puis à 2 et 5 s,
    /// et l'espacement de la sonde dégradée repart du début. Pas de nouvelle rafale tant que la
    /// précédente n'est pas finie et qu'aucune sonde ordinaire n'a eu lieu depuis.
    private func wakeIfInterfaceBack(known: [UInt32]) async {
        guard health == .degraded, !isPaused else { return }
        let current = await interfaces.currentInterface()
        var signal: (interface: UInt32, appeared: Bool)?
        if current != 0 {
            let usable = await interfaces.isUsable(current)
            if !usable {
                carrierMissing = true
            } else if carrierMissing {
                signal = (current, false)
            }
        }
        if signal == nil, mode == .follow,
           let new = await fallbacks(excluding: current).first(where: { !known.contains($0) }) {
            signal = (new, true)
        }
        // L'état a pu changer pendant ces questions.
        guard let signal, health == .degraded, !isPaused, burstArmed, burst.isEmpty, !wakeRequested else { return }
        if !signal.appeared { carrierMissing = false }
        burstArmed = false
        degradedStep = 0
        burst = config.wakeBurst
        wakeRequested = true
        onEvent(.interfaceBack(interface: signal.interface, appeared: signal.appeared))
        sleeper?.cancel()
    }

    private func endBurst() {
        wakeRequested = false
        burst = []
        burstArmed = true
        carrierMissing = false
    }

    private var canReactToCarrierLoss: Bool {
        !isPaused && health != .recovering && health != .degraded
    }

    /// Retour express (cadrage du 12/12) : poser la question du retour tout de suite, sans attendre
    /// le prochain tour sur cinq. Mêmes règles que le retour ordinaire. Rend l'issue de la bascule,
    /// ou `nil` si aucun retour n'a été tenté (pas de cible fiable, tunnel pas sain, autre mode).
    @discardableResult
    public func considerReturnNow() async -> SwitchOutcome? {
        guard health == .healthy, !isPaused else { return nil }
        return await considerReturn()
    }

    /// Mode Suivi, tunnel sain : si une interface mieux classée est redevenue fiable, le tunnel y
    /// retourne par une bascule gardée. Ratée, elle revient seule sur l'interface de départ.
    /// Jamais vers une interface dont le portail n'est pas passé :
    /// ce portail laissait sortir le ping, donc le score et le pré-vol étaient bons, mais pas le
    /// tunnel ; le retour ordinaire, qui ne regardait pas le portail, a coupé 3 s de trafic.
    @discardableResult
    private func considerReturn() async -> SwitchOutcome? {
        guard mode == .follow, let returner else { return nil }
        let current = await interfaces.currentInterface()
        guard current != 0,
              let target = await returner.returnTarget(carrier: current, blocked: portals.excluded) else { return nil }
        // `recovering` le temps de la bascule : un signal de porteur disparu n'ouvre pas une
        // seconde réaction par-dessus. Un test de portail a pu commencer pendant la question.
        guard health == .healthy, !isPaused, !portals.excluded.contains(target) else { return nil }
        health = .recovering
        let outcome = await switcher.switchTo(target: target, from: current)
        returner.returnAttempted(to: target, committed: outcome == .committed)
        onEvent(.returned(to: target, outcome: outcome))
        // Quelle que soit l'issue, les échos suivants disent l'état réel du tunnel.
        health = .healthy
        consecutiveMisses = 0
        // Raté : un portail encore inconnu, peut-être. Testé à part, sans retenir la sonde.
        if outcome != .committed, portalChecker != nil, portalTask == nil {
            portalTask = Task { [weak self] in
                _ = await self?.suspectPortal(target)
                self?.portalTask = nil
            }
        }
        return outcome
    }

    private func react() async {
        health = .recovering
        healthySteps = 0
        returner?.outageHappened()
        let current = await interfaces.currentInterface()

        // Porteur disparu (T2) : la relance rouvrirait une socket sur une interface qui n'existe
        // plus, puis attendrait 2 s un trafic qui ne peut pas revenir. On passe au repli.
        var carrierGone = false
        if current != 0 { carrierGone = !(await interfaces.isUsable(current)) }
        if carrierGone {
            carrierMissing = true
            onEvent(.carrierLost(interface: current))
        } else if let error = await rebinder.rebind() {
            // Palier 1 : relance sur un nouveau port local, même interface (tous les modes).
            onEvent(.rebound(ok: false, verifyMs: nil, reason: "relance refusée : \(error)"))
        } else {
            let verdict = await verifier.verify(budget: config.verifyBudget, through: current)
            if case .ok(let ms) = verdict {
                onEvent(.rebound(ok: true, verifyMs: ms, reason: "trafic revenu après relance"))
                recover(by: "relance sur un nouveau port")
                return
            }
            onEvent(.rebound(ok: false, verifyMs: nil, reason: SwitchGuard.describe(verdict, target: current, budget: config.verifyBudget)))
        }

        // Palier 2 : bascule gardée vers une interface de repli (mode Suivi seulement).
        triedFallbacks = nil
        if mode == .follow {
            let candidates = await fallbacks(excluding: current)
            if await switchToFirstWorking(candidates, from: current) { return }
            triedFallbacks = candidates
        }

        // Palier 3 : état dégradé, la sonde continue en s'espaçant.
        health = .degraded
        degradedStep = 0
        // Porteuse disparue et aucune connexion ailleurs : pas une panne du tunnel (v34).
        if carrierGone, await noNetwork(carrier: current), health == .degraded {
            enterWaiting()
            return
        }
        let tried = carrierGone ? "interface porteuse disparue" : "relance sans effet"
        let why = mode == .follow
            ? (carrierGone ? "interface porteuse disparue, bascules sans effet" : "relance et bascules sans effet")
            : "\(tried) (mode \(mode.rawValue) : pas de bascule automatique)"
        onEvent(.degraded(reason: why))
    }

    /// Essaie les interfaces dans l'ordre ; `true` dès qu'une bascule gardée tient.
    private func switchToFirstWorking(_ candidates: [UInt32], from current: UInt32) async -> Bool {
        for candidate in candidates {
            let outcome = await switcher.switchTo(target: candidate, from: current)
            onEvent(.switched(to: candidate, outcome: outcome))
            if outcome == .committed {
                recover(by: "bascule vers l'interface \(candidate)", interface: candidate)
                return true
            }
            // Refusée : un portail à passer, peut-être.
            _ = await suspectPortal(candidate)
        }
        return false
    }

    /// Interfaces de repli, sans celles dont le portail n'est pas passé.
    private func fallbacks(excluding current: UInt32) async -> [UInt32] {
        let excluded = portals.excluded
        return await interfaces.fallbackCandidates(excluding: current).filter { !excluded.contains($0) }
    }

    /// Interfaces dont le portail est à passer.
    public var portalBlocked: [UInt32] { portals.excluded.filter { portals.isBlocked($0) }.sorted() }

    /// Pré-vol refusé vers cette interface, ou Wi-Fi apparu (retour express) : teste son portail
    /// s'il n'est pas déjà connu. Rend vrai si un portail bloque l'interface.
    @discardableResult
    public func suspectPortal(_ interface: UInt32) async -> Bool {
        guard let portalChecker else { return false }
        guard await portalChecker.mayHavePortal(interface), portals.suspect(interface) else {
            return portals.isBlocked(interface)
        }
        await portalVerdict(interface, await portalChecker.check(interface))
        return portals.isBlocked(interface)
    }

    /// Reteste les portails constatés dont c'est l'heure (toutes les 3 s). Portail passé, tunnel en
    /// panne : la bascule vers cette interface part tout de suite.
    public func checkPortals() async {
        guard let portalChecker else { return }
        for interface in portals.due(now: now()) {
            guard await interfaces.isUsable(interface) else {
                portals.forget(interface)
                continue
            }
            await portalVerdict(interface, await portalChecker.check(interface))
        }
    }

    private func portalVerdict(_ interface: UInt32, _ verdict: PortalVerdict) async {
        switch portals.result(interface, verdict, now: now()) {
        case .blocked:
            returner?.portalSeen(interface, passed: false)
            onEvent(.portal(interface: interface, passed: false))
        case .passed:
            returner?.portalSeen(interface, passed: true)
            onEvent(.portal(interface: interface, passed: true))
            guard mode == .follow, health == .degraded, !isPaused else { return }
            let current = await interfaces.currentInterface()
            guard health == .degraded, !isPaused else { return }
            health = .recovering
            if await switchToFirstWorking([interface], from: current) { return }
            health = .degraded
        case .clear, .none:
            break
        }
    }

    /// État dégradé, mode Suivi : retente le repli (défaut D1 du 08/12). Au réveil du Mac au
    /// Starbucks, ni le Wi-Fi ni l'iPhone n'étaient prêts à l'instant de la panne ; l'iPhone l'est
    /// devenu quelques secondes après, et le tunnel est resté 28 s sans lien parce que plus rien ne
    /// regardait les interfaces. Liste de repli changée : tentative tout de suite, et la sonde
    /// repart du délai court.
    ///
    /// Liste inchangée : nouvelle tentative à chaque tour de la sonde, qui s'espace seule (2, 4, 8,
    /// 16, 32 s, puis toutes les 60 s). Essai : Wi-Fi coupé, l'iPhone branché en USB était
    /// là mais pas encore prêt (pré-vol refusé en 1,6 s) ; n'y revenir qu'au rythme le plus lent,
    /// c'était plus d'une minute sans tunnel alors que l'iPhone répondait quelques secondes après.
    /// Un pré-vol refusé ne coûte que trois échos, sur un tunnel déjà en panne.
    private func retryFallback() async {
        guard mode == .follow, health == .degraded, !isPaused else { return }
        let current = await interfaces.currentInterface()
        let candidates = await fallbacks(excluding: current)
        let changed = candidates != triedFallbacks
        guard !candidates.isEmpty else {
            triedFallbacks = candidates
            return
        }
        // L'état a pu changer pendant ces deux questions.
        guard health == .degraded, !isPaused else { return }
        health = .recovering
        if await switchToFirstWorking(candidates, from: current) { return }
        triedFallbacks = candidates
        health = .degraded
        if changed { degradedStep = 0 }
    }

    /// Aucune connexion : pas d'autre interface utilisable, pas de portail en cours, porteuse absente.
    private func noNetwork(carrier: UInt32) async -> Bool {
        guard portals.excluded.isEmpty, await interfaces.fallbackCandidates(excluding: carrier).isEmpty else { return false }
        if carrier == 0 { return true }
        return !(await interfaces.isUsable(carrier))
    }

    private func enterWaiting() {
        waitingForNetwork = true
        networkSince = nil
        onEvent(.waiting(reason: "aucune connexion disponible"))
    }

    private func endWaiting(reason: String) {
        guard waitingForNetwork else { return }
        waitingForNetwork = false
        networkSince = nil
        onEvent(.degraded(reason: reason))
    }

    /// État dégradé, à chaque tour : en attente, une connexion apparue sans que le tunnel y passe
    /// au-delà de `networkGrace` (ou un portail) → dégradé et alerte ; dégradé après la perte de
    /// la porteuse, plus aucune connexion nulle part → en attente (l'alerte est retirée).
    private func watchNetwork() async {
        guard health == .degraded, !isPaused else { return }
        let current = await interfaces.currentInterface()
        let none = await noNetwork(carrier: current)
        guard health == .degraded, !isPaused else { return }
        if waitingForNetwork {
            if !portals.excluded.isEmpty {
                endWaiting(reason: "portail à passer")
                return
            }
            if none {
                networkSince = nil
                return
            }
            let since = networkSince ?? now()
            networkSince = since
            guard now().timeIntervalSince(since) >= Self.networkGrace else { return }
            endWaiting(reason: "connexion disponible, tunnel non rétabli en \(Int(Self.networkGrace)) s")
        } else if carrierMissing, none {
            enterWaiting()
        }
    }

    private func recover(by how: String, interface: UInt32? = nil) {
        waitingForNetwork = false
        networkSince = nil
        consecutiveMisses = 0
        degradedStep = 0
        health = .healthy
        endBurst()
        onEvent(.recovered(by: how, interface: interface))
    }
}
