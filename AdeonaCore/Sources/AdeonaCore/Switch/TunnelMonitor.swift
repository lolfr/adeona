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
}

@MainActor
public protocol TunnelReturning: Sendable {
    /// Interface vers laquelle ramener le tunnel maintenant, ou `nil` (voir `ReturnPolicy`).
    func returnTarget(carrier: UInt32) async -> UInt32?
    /// Une panne vient d'être constatée.
    func outageHappened()
    /// Un retour vient d'être tenté.
    func returnAttempted(committed: Bool)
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

    /// Valeurs tranchées le 30/11 (T1 : 2 s × 3 ; T5 : 2 s sur toutes les interfaces).
    public static let standard = MonitorConfig(
        interval: .seconds(2),
        failureThreshold: 3,
        probeTimeout: .milliseconds(1500),
        verifyBudget: .seconds(2),
        degradedBackoff: [.seconds(2), .seconds(4), .seconds(8), .seconds(16), .seconds(32), .seconds(60)]
    )

    public init(interval: Duration, failureThreshold: Int, probeTimeout: Duration, verifyBudget: Duration, degradedBackoff: [Duration]) {
        self.interval = interval
        self.failureThreshold = failureThreshold
        self.probeTimeout = probeTimeout
        self.verifyBudget = verifyBudget
        self.degradedBackoff = degradedBackoff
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
        let steps = config.degradedBackoff
        return steps.isEmpty ? config.interval : steps[min(degradedStep, steps.count - 1)]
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
    public func sleepUntilNextStep(startedAt started: ContinuousClock.Instant) async {
        let remaining = Self.remainingDelay(nextDelay, elapsed: ContinuousClock.now - started)
        if remaining > .zero { try? await Task.sleep(for: remaining) }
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
        let reply = await echo.echo(to: tunnelHost, interfaceIndex: nil, timeout: config.probeTimeout)
        onEcho(reply)
        // Une réaction a pu démarrer pendant l'attente de l'écho (`carrierLost`) : elle décide seule
        // de l'état, cet écho-là ne compte ni pour ni contre.
        guard health != .recovering else { return }
        if let rtt = reply {
            lastRttMs = rtt
            let wasDown = health == .degraded || consecutiveMisses > 0
            if health == .degraded { onEvent(.recovered(by: "sonde")) }
            if wasDown { consecutiveMisses = 0 }
            health = .healthy
            degradedStep = 0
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
            degradedStep = min(degradedStep + 1, max(config.degradedBackoff.count - 1, 0))
            await retryFallback()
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
        // Déjà dégradé : ce changement d'interfaces est peut-être le repli qui manquait.
        if health == .degraded {
            await retryFallback()
            return
        }
        guard canReactToCarrierLoss else { return }
        let current = await interfaces.currentInterface()
        guard current != 0, !(await interfaces.isUsable(current)) else { return }
        // L'état a pu changer pendant ces deux questions.
        guard canReactToCarrierLoss else { return }
        await react()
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
    @discardableResult
    private func considerReturn() async -> SwitchOutcome? {
        guard mode == .follow, let returner else { return nil }
        let current = await interfaces.currentInterface()
        guard current != 0, let target = await returner.returnTarget(carrier: current) else { return nil }
        // `recovering` le temps de la bascule : un signal de porteur disparu n'ouvre pas une
        // seconde réaction par-dessus.
        guard health == .healthy, !isPaused else { return nil }
        health = .recovering
        let outcome = await switcher.switchTo(target: target, from: current)
        returner.returnAttempted(committed: outcome == .committed)
        onEvent(.returned(to: target, outcome: outcome))
        // Quelle que soit l'issue, les échos suivants disent l'état réel du tunnel.
        health = .healthy
        consecutiveMisses = 0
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
            let candidates = await interfaces.fallbackCandidates(excluding: current)
            if await switchToFirstWorking(candidates, from: current) { return }
            triedFallbacks = candidates
        }

        // Palier 3 : état dégradé, la sonde continue en s'espaçant.
        health = .degraded
        degradedStep = 0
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
        }
        return false
    }

    /// État dégradé, mode Suivi : retente le repli (défaut D1 du 08/12). Au réveil du Mac au
    /// Starbucks, ni le Wi-Fi ni l'iPhone n'étaient prêts à l'instant de la panne ; l'iPhone l'est
    /// devenu quelques secondes après, et le tunnel est resté 28 s sans lien parce que plus rien ne
    /// regardait les interfaces. Liste de repli changée : tentative tout de suite, et la sonde
    /// repart du délai court. Liste inchangée (mêmes bascules déjà refusées) : seulement une fois
    /// la sonde arrivée à son rythme le plus lent.
    private func retryFallback() async {
        guard mode == .follow, health == .degraded, !isPaused else { return }
        let current = await interfaces.currentInterface()
        let candidates = await interfaces.fallbackCandidates(excluding: current)
        let changed = candidates != triedFallbacks
        let slowest = max(config.degradedBackoff.count - 1, 0)
        guard !candidates.isEmpty, changed || degradedStep >= slowest else {
            if changed { triedFallbacks = candidates }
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

    private func recover(by how: String, interface: UInt32? = nil) {
        consecutiveMisses = 0
        degradedStep = 0
        health = .healthy
        onEvent(.recovered(by: how, interface: interface))
    }
}
